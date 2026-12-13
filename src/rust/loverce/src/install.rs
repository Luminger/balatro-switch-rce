//! `loverce install`: write a save archive into ANOTHER account's save.
//!
//! The launcher runs as one account. This writes a build into a different
//! account's save for the same title, so the account that is running stays
//! exactly as it is: if the new build does not boot, the old one still
//! does. The running account's slot is never a candidate, and the console
//! side refuses it again before opening anything.
//!
//! Nothing is ever deleted. Files the archive carries are created or
//! overwritten; files already in the save that it does not carry are left
//! alone. The console side can only issue filesystem commands from an
//! allowlist with no delete, rename or clean in it.
//!
//! The console side travels with the archive: launchers already in the
//! field may have no installer in them, so the modules it needs are staged
//! into the running state from the archive being installed. There is one
//! code path for every launcher build and no version detection.

use std::path::PathBuf;

use clap::Args;
use loverce_proto::{Client, Error, EvalOptions, Target};
use serde_json::Value;

use crate::archive::{self, Archive};
use crate::encoding::{base64, crc32, unhex};
use crate::{Connection, Failure, Outcome};

#[derive(Args)]
pub struct InstallArgs {
    #[command(flatten)]
    connection: Connection,
    /// The save archive to install; optional with --list
    archive: Option<PathBuf>,
    /// Target account: its nickname, or the start of its uid
    #[arg(long)]
    slot: Option<String>,
    /// Show the title and its selectable slots, then stop
    #[arg(long)]
    list: bool,
    /// Check compatibility, slot and space, then stop
    #[arg(long)]
    dry_run: bool,
}

/// Console-side modules, in dependency order. The installer needs the read
/// stack as well: it opens saves and surveys accounts the same way.
const STAGED: [&str; 7] = [
    "bytes",
    "offsets",
    "savedata",
    "filesystem",
    "service",
    "accounts",
    "save_install",
];

/// Raw bytes per request. Base64 inflates by a third and the chunk carries
/// the driver too, so this stays well inside what a request can hold.
const BATCH_BYTES: usize = 16 * 1024;

/// The console-side driver every request starts with. `image` is rebuilt
/// from the staged registry, so the installer uses the offsets of the build
/// it came from rather than whatever the resident launcher knows.
const PRELUDE: &str = r#"
local offsets = require("launcher.offsets")
local launcher = rawget(_G, "__BL") or rawget(_G, "__LAUNCHER")
local info, ffi = launcher.info, love.ffi.raw
-- The running launcher names the profile it resolved. One from before
-- profiles had names is matched by its version string instead.
local profile = info.profile and offsets.by_id(info.profile)
if not profile then
  for _, candidate in ipairs(offsets.profiles) do
    for _, version in ipairs(candidate.versions or {}) do
      if version == info.version then profile = profile or candidate end
    end
  end
end
if not profile then
  return "ERR no staged profile for image " .. tostring(info.profile or info.version)
end
local image = { version = info.version, sdk_base = info.sdk_base, off = profile.sdk,
                app_id = profile.app_id, identity = profile.identity,
                game = profile.game }
local service = require("launcher.service")
local accounts = require("launcher.accounts")
local install = require("launcher.save_install")
"#;

const SURVEY: &str = r#"
local filesystem = require("launcher.filesystem")
local wanted = filesystem.BATCH * filesystem.ENTRY_SIZE + 0x1000
local window = wanted + (0x1000 - wanted % 0x1000) % 0x1000
local session, why = service.open(ffi, launcher.call, image, window)
if not session then return "ERR service.open: " .. tostring(why) end
local records, survey_why = accounts.survey(ffi, launcher.call, image, session, false)
local released = session.close_all()
if not records then return "ERR survey: " .. tostring(survey_why) end
local out = {("TITLE\t%016x\t%s\t%s"):format(image.app_id, tostring(image.identity),
                                             tostring(image.game))}
for _, r in ipairs(records) do
  local save = r.save or {}
  out[#out+1] = ("USER\t%s\t%s\t%s\t%s\t%s"):format(tostring(r.uid),
    tostring(r.nickname), tostring(save.state),
    tostring(save.total or ""), tostring(save.free or ""))
end
out[#out+1] = ("HANDLES\t%d\t%d"):format(#released.closed, #released.failed)
return table.concat(out, "\n")
"#;

/// What the console says it is running.
#[derive(Debug, PartialEq)]
pub struct Title {
    pub app_id: u64,
    pub identity: String,
    pub game: String,
}

/// One account on the console, and this title's save for it.
#[derive(Debug, Clone, PartialEq)]
pub struct Slot {
    pub uid: String,
    pub nickname: String,
    /// `read` is a save that could be opened. `locked` is held by a live
    /// mount: the account the launcher is running as.
    pub state: String,
    pub total: Option<u64>,
    pub free: Option<u64>,
}

impl Slot {
    pub fn running(&self) -> bool {
        self.state == "locked"
    }
}

/// One slice of one file.
#[derive(Debug, PartialEq)]
pub struct Job<'a> {
    pub path: &'a str,
    pub offset: usize,
    pub total: usize,
    pub data: &'a [u8],
}

/// Split files into slices of at most `chunk` bytes, grouped into requests
/// of at most `limit`. An empty file still gets a job, so it is created.
pub fn plan_batches<'a>(
    files: impl IntoIterator<Item = (&'a String, &'a Vec<u8>)>,
    chunk: usize,
    limit: usize,
) -> Vec<Vec<Job<'a>>> {
    let mut jobs = Vec::new();
    for (path, data) in files {
        if data.is_empty() {
            jobs.push(Job {
                path,
                offset: 0,
                total: 0,
                data,
            });
        }
        for (index, slice) in data.chunks(chunk).enumerate() {
            jobs.push(Job {
                path,
                offset: index * chunk,
                total: data.len(),
                data: slice,
            });
        }
    }
    let mut batches: Vec<Vec<Job>> = Vec::new();
    let mut size = 0;
    for job in jobs {
        if batches.is_empty() || size + job.data.len() > limit && size > 0 {
            batches.push(Vec::new());
            size = 0;
        }
        size += job.data.len();
        batches.last_mut().expect("just pushed").push(job);
    }
    batches
}

/// Pick the target account, refusing the running one and any ambiguity.
pub fn choose_slot<'a>(slots: &'a [Slot], wanted: &str) -> Result<&'a Slot, String> {
    let wanted = wanted.to_lowercase();
    for slot in slots.iter().filter(|slot| slot.running()) {
        if wanted == slot.nickname.to_lowercase() || wanted == slot.uid.to_lowercase() {
            return Err(format!(
                "{:?} is the account this title is running as.\n\
                 That slot is the way back in if the new build does not boot, so it \
                 cannot be written. Pick another, or relaunch under a different \
                 account to install into this one.",
                slot.nickname
            ));
        }
    }
    let candidates: Vec<&Slot> = slots.iter().filter(|slot| slot.state == "read").collect();
    let names = |slots: &[&Slot]| {
        slots
            .iter()
            .map(|slot| format!("{:?}", slot.nickname))
            .collect::<Vec<_>>()
            .join(", ")
    };
    let matches: Vec<&Slot> = candidates
        .iter()
        .copied()
        .filter(|slot| {
            wanted == slot.nickname.to_lowercase() || slot.uid.to_lowercase().starts_with(&wanted)
        })
        .collect();
    match matches.as_slice() {
        [] => Err(format!(
            "no selectable slot matches {wanted:?}; candidates are {}",
            names(&candidates)
        )),
        [slot] => Ok(slot),
        several => Err(format!(
            "{wanted:?} matches more than one slot: {}",
            names(several)
        )),
    }
}

/// The survey's reply: the title, its accounts, and handles left open.
pub fn parse_survey(reply: &str) -> Result<(Title, Vec<Slot>, u64), String> {
    let mut title = None;
    let mut slots = Vec::new();
    let mut leaked = 0;
    for line in reply.lines() {
        let parts: Vec<&str> = line.split('\t').collect();
        match parts.as_slice() {
            ["TITLE", app_id, identity, game] => {
                title = Some(Title {
                    app_id: u64::from_str_radix(app_id, 16)
                        .map_err(|_| format!("console reported a bad application id: {app_id}"))?,
                    identity: identity.to_string(),
                    game: game.to_string(),
                });
            }
            ["USER", uid, nickname, state, total, free] => slots.push(Slot {
                uid: uid.to_string(),
                nickname: nickname.to_string(),
                state: state.to_string(),
                total: total.parse().ok(),
                free: free.parse().ok(),
            }),
            ["HANDLES", _closed, failed] => leaked = failed.parse().unwrap_or(0),
            _ => {}
        }
    }
    match title {
        Some(title) if !slots.is_empty() => Ok((title, slots, leaked)),
        _ => Err(format!("console survey returned nothing usable:\n{reply}")),
    }
}

/// Whether a runtime error is the console failing to find an installer module.
fn no_installer(message: &str) -> bool {
    message.contains("module 'launcher.") && message.contains("not found")
}

/// A Lua long-bracket literal of base64, which needs no escaping.
fn lua_data(data: &[u8]) -> String {
    format!("[==[{}]==]", base64(data))
}

/// The Lua that opens `target`'s save for writing, refusing `running`'s.
fn open_writer(target: &Slot, running: &Slot) -> Result<String, String> {
    let raw = |slot: &Slot| {
        unhex(&slot.uid).map(|bytes| base64(&bytes)).ok_or(format!(
            "console reported a uid that is not hex: {}",
            slot.uid
        ))
    };
    Ok(format!(
        "local session, swhy = service.open(ffi, launcher.call, image, 0x4000)\n\
         if not session then return \"ERR service.open: \" .. tostring(swhy) end\n\
         local writer, wwhy = install.open(session, image, \
         install.decode_base64(\"{}\"), install.decode_base64(\"{}\"))\n\
         if not writer then session.close_all(); return \"ERR open_save: \" .. tostring(wwhy) end\n\
         local out = {{}}\n",
        raw(target)?,
        raw(running)?
    ))
}

/// Run a driver chunk in the launcher's state; it answers with lines of text.
fn drive(client: &mut Client, chunk: &str, what: &str) -> Result<String, Failure> {
    let options = EvalOptions::target(Target::Main).with_timeout(20.0);
    match client.eval(chunk, &options)? {
        Value::String(reply) if !reply.starts_with("ERR") => Ok(reply),
        Value::String(reply) => Err(Failure::Refused(format!("{what}: {reply}"))),
        other => Err(Failure::Refused(format!(
            "{what}: unexpected console reply: {other}"
        ))),
    }
}

/// The chunk that writes one batch of slices and commits it.
pub fn write_chunk(
    archive: &Archive,
    target: &Slot,
    running: &Slot,
    batch: &[Job],
) -> Result<String, String> {
    let mut chunk = String::from(PRELUDE);
    chunk.push_str(&format!(
        "local ok, why = install.compatible(image, {{app_id = {}, identity = \"{}\"}})\n\
         if not ok then return \"ERR incompatible: \" .. tostring(why) end\n",
        archive.app_id, archive.identity
    ));
    chunk.push_str(&open_writer(target, running)?);
    for job in batch {
        chunk.push_str(&format!(
            "do local written, why = writer.put(\"{path}\", install.decode_base64({data}), \
             {offset}, {total})\n  \
             out[#out+1] = written and (\"OK\\t{path}\\t{offset}\\t\" .. written) \
             or (\"ERR\\t{path}\\t{offset}\\t\" .. tostring(why)) end\n",
            path = job.path,
            data = lua_data(job.data),
            offset = job.offset,
            total = job.total
        ));
    }
    chunk.push_str(
        "local committed, commit_why = writer.commit()\n\
         out[#out+1] = committed and \"COMMIT\\tok\" or (\"ERR\\tcommit\\t\" .. tostring(commit_why))\n\
         writer.close()\n\
         local released = session.close_all()\n\
         out[#out+1] = (\"HANDLES\\t%d\\t%d\"):format(#released.closed, #released.failed)\n\
         return table.concat(out, \"\\n\")\n",
    );
    Ok(chunk)
}

/// The chunk that reads every file back and reports its CRC-32 and size.
fn verify_chunk(archive: &Archive, target: &Slot, running: &Slot) -> Result<String, String> {
    let mut chunk = String::from(PRELUDE);
    chunk.push_str(&open_writer(target, running)?);
    for path in archive.files.keys() {
        chunk.push_str(&format!(
            "do local crc, size = writer.checksum(\"{path}\")\n  \
             out[#out+1] = crc and (\"CRC\\t{path}\\t\" .. crc .. \"\\t\" .. tostring(size)) \
             or (\"ERR\\t{path}\\t\" .. tostring(size)) end\n"
        ));
    }
    chunk.push_str("writer.close()\nsession.close_all()\nreturn table.concat(out, \"\\n\")\n");
    Ok(chunk)
}

/// What the console read back, against the archive. Empty when it all matches.
pub fn mismatches(archive: &Archive, reply: &str) -> Vec<String> {
    let mut problems = Vec::new();
    let mut seen = Vec::new();
    for line in reply.lines() {
        let parts: Vec<&str> = line.split('\t').collect();
        let (path, crc, size) = match parts.as_slice() {
            ["CRC", path, crc, size] => match (crc.parse::<u32>(), size.parse::<usize>()) {
                (Ok(crc), Ok(size)) => (*path, crc, size),
                _ => {
                    problems.push(format!("  {line}"));
                    continue;
                }
            },
            _ => {
                problems.push(format!("  {line}"));
                continue;
            }
        };
        seen.push(path);
        match archive.files.get(path) {
            Some(data) if crc32(data) == crc && data.len() == size => {}
            Some(data) => problems.push(format!(
                "  {path}: console crc={crc:#010x} size={size}, archive crc={:#010x} size={}",
                crc32(data),
                data.len()
            )),
            None => problems.push(format!("  {path}: not in the archive")),
        }
    }
    for path in archive.files.keys() {
        if !seen.contains(&path.as_str()) {
            problems.push(format!("  {path}: console returned no checksum"));
        }
    }
    problems
}

pub fn install(args: InstallArgs) -> Outcome {
    if !args.list {
        if args.archive.is_none() {
            return Err("an archive is required unless --list is given".into());
        }
        if args.slot.as_deref().unwrap_or("").is_empty() {
            return Err("--slot is required unless --list is given".into());
        }
    }
    // The archive is read before the console is touched.
    let archive = args.archive.as_deref().map(archive::open).transpose()?;
    if let Some(archive) = &archive {
        println!(
            "archive {}: application {:016x}, identity {:?}, {} file(s), {} bytes",
            archive.name,
            archive.app_id,
            archive.identity,
            archive.files.len(),
            archive.total()
        );
    }

    let mut client = args.connection.client_with(30.0);
    let build = client.attest()?;
    println!(
        "console build {}",
        build.get("build").and_then(Value::as_str).unwrap_or("?")
    );
    if let Some(archive) = &archive {
        println!("staging the console side:");
        for name in STAGED {
            let source = archive.module(name).ok_or(format!(
                "{} carries no launcher/{name}.lua, so it cannot install itself",
                archive.name
            ))?;
            client.stage_module(&format!("launcher.{name}"), source, Target::Main)?;
            println!("  staged launcher.{name} ({} bytes)", source.len());
        }
    }

    let survey = drive(
        &mut client,
        &format!("{PRELUDE}{SURVEY}"),
        "console survey failed",
    );
    let reply = match survey {
        // Without an archive nothing was staged, and an older launcher has
        // no installer in its own save to answer with.
        Err(Failure::Protocol(Error::Rpc {
            code: 101, message, ..
        })) if no_installer(&message) => {
            return Err(
                "this launcher carries no installer of its own. Give the archive you \
                        mean to install: the installer travels in it."
                    .into(),
            );
        }
        other => other?,
    };
    let (title, slots, leaked) = parse_survey(&reply)?;
    if leaked > 0 {
        println!("  warning: {leaked} console handle(s) could not be closed");
    }
    println!(
        "title {} ({:016x}), identity {:?}",
        title.game, title.app_id, title.identity
    );

    // Compatibility, before anything is selected or written.
    if let Some(archive) = &archive {
        if archive.app_id != title.app_id {
            return Err(format!(
                "REFUSED: archive is for application {:016x} but the console is running \
                 {:016x} ({}).",
                archive.app_id, title.app_id, title.game
            )
            .into());
        }
        if archive.identity != title.identity {
            return Err(format!(
                "REFUSED: archive save identity {:?} does not match the running title's {:?}.",
                archive.identity, title.identity
            )
            .into());
        }
        println!("compatible: application id and save identity both match");
    }

    let running = slots
        .iter()
        .find(|slot| slot.running())
        .ok_or("no account reported as running; refusing to guess which slot is the way back in")?;
    println!("running as {:?} - not selectable", running.nickname);
    for slot in slots.iter().filter(|slot| !slot.running()) {
        if slot.state != "read" {
            println!("  unusable:   {:?} ({})", slot.nickname, slot.state);
            continue;
        }
        match (slot.total, slot.free) {
            (Some(total), Some(free)) => println!(
                "  selectable: {:?} uid={} used={} free={free}",
                slot.nickname,
                slot.uid,
                total.saturating_sub(free)
            ),
            _ => println!("  selectable: {:?} uid={}", slot.nickname, slot.uid),
        }
    }
    let (Some(archive), false) = (&archive, args.list) else {
        return Ok(());
    };

    let target = choose_slot(&slots, args.slot.as_deref().unwrap_or(""))?;
    println!("target {:?} uid={}", target.nickname, target.uid);
    if let Some(free) = target.free {
        if archive.total() as u64 > free {
            return Err(format!(
                "REFUSED: archive needs {} bytes but that slot has {free} free",
                archive.total()
            )
            .into());
        }
    }
    let batches = plan_batches(&archive.files, BATCH_BYTES, BATCH_BYTES);
    println!(
        "{} batch(es), {} bytes total",
        batches.len(),
        archive.total()
    );
    if args.dry_run {
        println!("dry run: nothing written");
        return Ok(());
    }

    let mut written = 0u64;
    for (index, batch) in batches.iter().enumerate() {
        let chunk = write_chunk(archive, target, running, batch)?;
        let reply = drive(&mut client, &chunk, "console refused the batch")?;
        for line in reply.lines() {
            let parts: Vec<&str> = line.split('\t').collect();
            match parts.as_slice() {
                ["ERR", ..] => return Err(format!("write failed: {line}").into()),
                ["OK", _path, _offset, count] => written += count.parse::<u64>().unwrap_or(0),
                _ => {}
            }
        }
        println!(
            "  batch {}/{}: {written}/{} bytes",
            index + 1,
            batches.len(),
            archive.total()
        );
    }

    println!("verifying what landed, by reading it back:");
    let reply = drive(
        &mut client,
        &verify_chunk(archive, target, running)?,
        "verification failed",
    )?;
    let problems = mismatches(archive, &reply);
    if !problems.is_empty() {
        return Err(format!("MISMATCH:\n{}", problems.join("\n")).into());
    }
    println!(
        "all {} file(s) verified by CRC-32 and size",
        archive.files.len()
    );
    println!(
        "\ninstalled into {:?}. Launch the title as that account to test it; {:?} is untouched.",
        target.nickname, running.nickname
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::archive::tests::{meta, zipped};
    use std::collections::BTreeMap;

    fn slot(nickname: &str, uid: &str, state: &str) -> Slot {
        Slot {
            uid: uid.into(),
            nickname: nickname.into(),
            state: state.into(),
            total: Some(100),
            free: Some(40),
        }
    }

    fn slots() -> Vec<Slot> {
        vec![
            slot("Main", "aa11", "locked"),
            slot("Sample 2", "bb22", "read"),
            slot("Sample 3", "bb33", "read"),
            slot("Empty", "cc44", "absent"),
        ]
    }

    #[test]
    fn a_launcher_without_an_installer_is_recognised_from_its_error() {
        // What a launcher from before the installer shipped answered on hardware.
        assert!(no_installer(
            "main-eval:2: module 'launcher.offsets' not found:\n\tno field package.preload['launcher.offsets']"
        ));
        assert!(!no_installer("main-eval:9: attempt to index a nil value"));
    }

    #[test]
    fn a_slot_is_chosen_by_exact_nickname_or_uid_prefix() {
        let all = slots();
        assert_eq!(choose_slot(&all, "sample 2").unwrap().uid, "bb22");
        assert_eq!(choose_slot(&all, "BB33").unwrap().nickname, "Sample 3");
        assert!(choose_slot(&all, "Sample")
            .unwrap_err()
            .starts_with("no selectable slot"));
    }

    #[test]
    fn the_running_account_can_never_be_written() {
        let all = slots();
        for wanted in ["Main", "main", "AA11"] {
            assert!(choose_slot(&all, wanted)
                .unwrap_err()
                .contains("is the account this title is running as"));
        }
        // Not by a uid prefix either: it is simply not a candidate.
        let refused = choose_slot(&all, "aa").unwrap_err();
        assert!(
            refused.contains("no selectable slot") && !refused.contains("\"Main\""),
            "{refused}"
        );
    }

    #[test]
    fn ambiguity_and_unusable_saves_are_refused_by_name() {
        let all = slots();
        let ambiguous = choose_slot(&all, "bb").unwrap_err();
        assert!(ambiguous.contains("more than one slot") && ambiguous.contains("\"Sample 3\""));
        let unusable = choose_slot(&all, "Empty").unwrap_err();
        assert!(
            unusable.contains("candidates are \"Sample 2\", \"Sample 3\""),
            "{unusable}"
        );
    }

    #[test]
    fn every_byte_is_planned_exactly_once_within_the_limits() {
        let mut files = BTreeMap::new();
        files.insert(
            "/s/big.lua".to_string(),
            (0..=255u8).cycle().take(2500).collect::<Vec<u8>>(),
        );
        files.insert("/s/empty.txt".to_string(), Vec::new());
        files.insert("/s/small.lua".to_string(), b"return 1".to_vec());
        let batches = plan_batches(&files, 1000, 1500);

        let mut rebuilt: BTreeMap<&str, Vec<u8>> = BTreeMap::new();
        for batch in &batches {
            assert!(batch.iter().map(|job| job.data.len()).sum::<usize>() <= 1500);
            for job in batch {
                let file = rebuilt.entry(job.path).or_default();
                assert_eq!(job.offset, file.len(), "slices arrive in order");
                assert_eq!(job.total, files[job.path].len());
                file.extend_from_slice(job.data);
            }
        }
        assert_eq!(rebuilt.len(), 3, "an empty file still gets a job");
        for (path, data) in &files {
            assert_eq!(&rebuilt[path.as_str()], data);
        }
        assert_eq!(batches.len(), 3);
    }

    #[test]
    fn the_survey_reply_names_the_title_the_accounts_and_leaked_handles() {
        let reply = "TITLE\t0100cd801ce5e000\t.lovegame\tbalatro\n\
                     USER\taa11\tMain\tlocked\t\t\n\
                     USER\tbb22\tSample 2\tread\t16777216\t16000000\n\
                     HANDLES\t3\t1";
        let (title, slots, leaked) = parse_survey(reply).unwrap();
        assert_eq!(
            title,
            Title {
                app_id: 0x0100_CD80_1CE5_E000,
                identity: ".lovegame".into(),
                game: "balatro".into()
            }
        );
        assert!(slots[0].running() && slots[0].free.is_none());
        assert_eq!(
            (slots[1].total, slots[1].free),
            (Some(16777216), Some(16000000))
        );
        assert_eq!(leaked, 1);
        assert!(parse_survey("HANDLES\t0\t0")
            .unwrap_err()
            .contains("nothing usable"));
    }

    fn sample_archive() -> Archive {
        let record = meta(0x0100_CD80_1CE5_E000);
        archive::read(
            zipped(&[
                (archive::META, &record),
                (".lovegame/main.lua", b"return 1"),
                (".lovegame/launcher/a.lua", b"return {}"),
            ]),
            "a.zip",
        )
        .unwrap()
    }

    #[test]
    fn a_write_chunk_checks_compatibility_then_writes_then_commits() {
        let archive = sample_archive();
        let all = slots();
        let batches = plan_batches(&archive.files, BATCH_BYTES, BATCH_BYTES);
        let chunk = write_chunk(&archive, &all[1], &all[0], &batches[0]).unwrap();
        let order = [
            "install.compatible(image, {app_id = 72283544162263040, identity = \".lovegame\"})",
            // The target's uid, then the running account's, as raw bytes.
            "install.decode_base64(\"uyI=\"), install.decode_base64(\"qhE=\")",
            "writer.put(\"/.lovegame/launcher/a.lua\", install.decode_base64([==[cmV0dXJuIHt9]==]), 0, 9)",
            "writer.put(\"/.lovegame/main.lua\", install.decode_base64([==[cmV0dXJuIDE=]==]), 0, 8)",
            "writer.commit()",
            "session.close_all()",
        ];
        let mut from = 0;
        for piece in order {
            let at = chunk[from..]
                .find(piece)
                .unwrap_or_else(|| panic!("missing or out of order: {piece}"));
            from += at + piece.len();
        }
        assert!(
            !chunk.contains("remove") && !chunk.contains("delete"),
            "nothing is ever deleted"
        );
        let bad = Slot {
            uid: "not hex".into(),
            ..all[1].clone()
        };
        assert!(write_chunk(&archive, &bad, &all[0], &batches[0])
            .unwrap_err()
            .contains("not hex"));
    }

    /// The exact Lua sent to the console for a known archive. These two
    /// files were compared against what the Python installer generated for the
    /// same inputs before that script was retired: they differed from it
    /// only in a blank line, a comment and the name of one local. That
    /// script is the implementation that was exercised on hardware, so a
    /// change here is a change to console-side behaviour and has to be
    /// deliberate. One has been made since: the profile is found by the id
    /// the running launcher reports, because only Balatro reports a version.
    #[test]
    fn the_console_side_chunks_are_exactly_the_reviewed_ones() {
        let record = meta(0x0100_CD80_1CE5_E000);
        let archive = archive::read(
            zipped(&[
                (archive::META, &record),
                (".lovegame/main.lua", b"return 1"),
                (".lovegame/launcher/a.lua", b"return {}"),
                (".lovegame/launcher/empty.txt", b""),
            ]),
            "a.zip",
        )
        .unwrap();
        let account = |uid: &str, state: &str| Slot {
            uid: format!("{uid}{}", "00".repeat(14)),
            nickname: "n".into(),
            state: state.into(),
            total: None,
            free: None,
        };
        let (target, running) = (account("bb22", "read"), account("aa11", "locked"));
        let batches = plan_batches(&archive.files, BATCH_BYTES, BATCH_BYTES);
        assert_eq!(batches.len(), 1);
        assert_eq!(
            write_chunk(&archive, &target, &running, &batches[0]).unwrap(),
            include_str!("../golden/install_write.lua")
        );
        assert_eq!(
            verify_chunk(&archive, &target, &running).unwrap(),
            include_str!("../golden/install_verify.lua")
        );
    }

    #[test]
    fn verification_compares_crc_and_size_and_notices_what_is_missing() {
        let archive = sample_archive();
        let good = format!(
            "CRC\t/.lovegame/launcher/a.lua\t{}\t9\nCRC\t/.lovegame/main.lua\t{}\t8",
            crc32(b"return {}"),
            crc32(b"return 1")
        );
        assert!(mismatches(&archive, &good).is_empty());

        let wrong = format!(
            "CRC\t/.lovegame/launcher/a.lua\t{}\t9\nCRC\t/.lovegame/main.lua\t7\t8",
            crc32(b"return {}")
        );
        let problems = mismatches(&archive, &wrong);
        assert_eq!(problems.len(), 1);
        assert!(problems[0].contains("/.lovegame/main.lua: console crc=0x00000007"));

        let partial = format!(
            "CRC\t/.lovegame/main.lua\t{}\t8\nERR\t/x\twhy",
            crc32(b"return 1")
        );
        let problems = mismatches(&archive, &partial);
        assert!(problems.iter().any(|p| p.contains("ERR\t/x\twhy")));
        assert!(problems
            .iter()
            .any(|p| p.contains("a.lua: console returned no checksum")));
    }
}
