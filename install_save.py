#!/usr/bin/env python3
"""Install a save archive into another account's slot on a running console.

    python3 install_save.py <host> --list
    python3 install_save.py <host> <archive.zip> --slot "Sample 2"

The launcher runs as one account. This writes a build into a DIFFERENT
account's save for the same title, so the account currently running stays
exactly as it is: if the new build does not boot, the old one still does.
That slot is not selectable - it is filtered out of the candidate list, and
the console side refuses it again before opening anything.

Nothing is ever deleted. Files the archive carries are created or
overwritten in place; files already in the save that the archive does not
carry are left untouched. The console side can only issue filesystem
commands on an allowlist that contains no delete, rename or clean command.

THE CONSOLE SIDE TRAVELS WITH THIS SCRIPT. Launchers already in the field
have no installer in them - that is the whole problem this solves - so the
script stages the modules it needs into the running VM over RPC every time,
from the same source tree that built the archive. There is one code path for
every launcher build, old or new, and no version detection anywhere.

Compatibility is checked before a byte is written: the archive's JKSV
metadata declares an application id, and the running title reports its own.
A mismatch is refused, naming both, so an archive built for another game
cannot be written into this one's save.
"""
from __future__ import annotations

import argparse
import base64
import sys
import zipfile
import zlib
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "build"))
sys.path.insert(0, str(Path(__file__).resolve().parent / "clients" / "python"))
import games as game_registry
import jksv_meta
from loverce_rpc import LauncherClient, RpcError

HERE = Path(__file__).resolve().parent
META = ".nx_save_meta.bin"

# Console-side modules, in dependency order. The installer needs the read
# stack as well: it opens saves and surveys accounts the same way.
STAGED = ["bytes", "offsets", "savedata", "filesystem", "service", "accounts",
          "save_install"]

# Raw bytes per eval. Base64 inflates by a third, and the chunk also carries
# the driver, so this stays well inside what a request can hold.
BATCH_BYTES = 16 * 1024


@dataclass(frozen=True)
class Archive:
    """A JKSV save archive, validated and indexed."""
    path: Path
    app_id: int
    identity: str
    files: dict[str, bytes]     # save-relative path -> contents

    @property
    def total(self) -> int:
        return sum(len(data) for data in self.files.values())

    @property
    def game(self) -> str:
        for game in game_registry.GAMES.values():
            if game.app_id == self.app_id:
                return game.display_name
        return f"unknown title {self.app_id:016x}"


@dataclass(frozen=True)
class Job:
    """One slice of one file."""
    path: str
    offset: int
    total: int
    data: bytes


def read_archive(path: Path) -> Archive:
    """Validate an archive and index it, or raise SystemExit."""
    with zipfile.ZipFile(path) as src:
        names = src.namelist()
        if META not in names:
            raise SystemExit(f"{path}: no {META}; this is not a JKSV save archive")
        meta = jksv_meta.decode(src.read(META))
        app_id = int(meta["application_id"], 16)

        payload = [n for n in names if n != META]
        if not payload:
            raise SystemExit(f"{path}: carries metadata but no files")
        roots = {n.split("/", 1)[0] for n in payload}
        if len(roots) != 1:
            raise SystemExit(f"{path}: expected one save-identity directory, found {sorted(roots)}")
        identity = roots.pop()
        if any(n == identity or n.endswith("/") for n in payload):
            raise SystemExit(f"{path}: contains directory entries; expected files only")

        files: dict[str, bytes] = {}
        for name in payload:
            if ".." in name.split("/"):
                raise SystemExit(f"{path}: refusing a path that escapes the save: {name}")
            files["/" + name] = src.read(name)
    return Archive(path=path, app_id=app_id, identity=identity, files=files)


def plan_batches(files: dict[str, bytes], chunk: int, limit: int = BATCH_BYTES
                 ) -> list[list[Job]]:
    """Split files into slices of at most `chunk`, grouped into eval batches."""
    jobs: list[Job] = []
    for path in sorted(files):
        data = files[path]
        if not data:
            jobs.append(Job(path=path, offset=0, total=0, data=b""))
            continue
        for offset in range(0, len(data), chunk):
            jobs.append(Job(path=path, offset=offset, total=len(data),
                            data=data[offset:offset + chunk]))

    batches: list[list[Job]] = []
    current: list[Job] = []
    size = 0
    for job in jobs:
        if current and size + len(job.data) > limit:
            batches.append(current)
            current, size = [], 0
        current.append(job)
        size += len(job.data)
    if current:
        batches.append(current)
    return batches


def choose_slot(records: list[dict], wanted: str) -> dict:
    """Pick a target account, refusing the running one and any ambiguity."""
    running = [r for r in records if r.get("running")]
    candidates = [r for r in records if not r.get("running")]

    for record in running:
        if wanted and wanted.lower() in (str(record.get("nickname", "")).lower(),
                                         str(record.get("uid", "")).lower()):
            raise SystemExit(
                f"{record.get('nickname')!r} is the account this title is running as.\n"
                "That slot is the way back in if the new build does not boot, so it "
                "cannot be written. Pick another, or relaunch under a different "
                "account to install into this one.")

    candidates = [r for r in candidates if r.get("state", "read") == "read"]
    matches = [r for r in candidates
               if wanted.lower() == str(r.get("nickname", "")).lower()
               or str(r.get("uid", "")).lower().startswith(wanted.lower())]
    if not matches:
        names = ", ".join(repr(str(r.get("nickname"))) for r in candidates)
        raise SystemExit(f"no selectable slot matches {wanted!r}; candidates are {names}")
    if len(matches) > 1:
        names = ", ".join(repr(str(r.get("nickname"))) for r in matches)
        raise SystemExit(f"{wanted!r} matches more than one slot: {names}")
    return matches[0]


def argument_problem(*, archive: Path | None, slot: str | None,
                     listing: bool) -> str | None:
    """Why this invocation cannot proceed, or None."""
    if listing:
        return None
    if archive is None:
        return "an archive is required unless --list is given"
    if not slot:
        return "--slot is required unless --list is given"
    return None


def lua_string(data: bytes) -> str:
    """Base64 in a Lua long-bracket literal, which needs no escaping."""
    return "[==[" + base64.b64encode(data).decode("ascii") + "]==]"


def stage(client: LauncherClient, verbose: bool = True) -> None:
    """Push the console side into the running VM."""
    for name in STAGED:
        source = (HERE / "src" / "lua" / "launcher" / f"{name}.lua").read_text()
        client.stage_module(f"launcher.{name}", source, timeout=20)
        if verbose:
            print(f"  staged launcher.{name} ({len(source)} bytes)")


# The console-side driver, shared by every call. `info` is rebuilt from the
# staged registry so the installer uses the same offsets as the build it came
# from, not whatever the resident launcher happens to know.
PRELUDE = """
local offsets = require("launcher.offsets")
local bl = rawget(_G, "__BL") or rawget(_G, "__LAUNCHER")
local info, ffi = bl.info, love.ffi.raw
local profile
for _, candidate in ipairs(offsets.profiles) do
  for _, version in ipairs(candidate.versions or {}) do
    if version == info.version then profile = profile or candidate end
  end
end
if not profile then return "no staged profile for image " .. tostring(info.version) end
local image = { version = info.version, sdk_base = info.sdk_base, off = profile.sdk,
                app_id = profile.app_id, identity = profile.identity,
                game = profile.game }
local service = require("launcher.service")
local accounts = require("launcher.accounts")
local install = require("launcher.save_install")
"""

SURVEY = PRELUDE + """
local filesystem = require("launcher.filesystem")
local wanted = filesystem.BATCH * filesystem.ENTRY_SIZE + 0x1000
local window = wanted + (0x1000 - wanted % 0x1000) % 0x1000
local session, why = service.open(ffi, bl.call, image, window)
if not session then return "ERR service.open: " .. tostring(why) end
local records, survey_why = accounts.survey(ffi, bl.call, image, session, false)
local released = session.close_all()
if not records then return "ERR survey: " .. tostring(survey_why) end
local out = {("TITLE\\t%016x\\t%s\\t%s"):format(image.app_id, tostring(image.identity),
                                                tostring(image.game))}
for _, r in ipairs(records) do
  local save = r.save or {}
  -- A save held by a live mount is this title's own, so that account is the
  -- one the launcher is running as: its slot is the way back in.
  out[#out+1] = ("USER\\t%s\\t%s\\t%s\\t%s\\t%s"):format(tostring(r.uid),
    tostring(r.nickname), tostring(save.state),
    tostring(save.total or ""), tostring(save.free or ""))
end
out[#out+1] = ("HANDLES\\t%d\\t%d"):format(#released.closed, #released.failed)
return table.concat(out, "\\n")
"""


def survey(client: LauncherClient) -> tuple[dict, list[dict]]:
    """Ask the console for its title identity and its accounts."""
    reply = client.eval(SURVEY, target="main", timeout=20)
    if not isinstance(reply, str) or reply.startswith("ERR"):
        raise SystemExit(f"console survey failed: {reply}")
    title: dict = {}
    records: list[dict] = []
    for line in reply.splitlines():
        parts = line.split("\t")
        if parts[0] == "TITLE":
            title = dict(app_id=int(parts[1], 16), identity=parts[2], game=parts[3])
        elif parts[0] == "USER":
            # "locked" means a live mount holds it, which is the account the
            # launcher is running as. "read" is a save we could open.
            records.append(dict(uid=parts[1], nickname=parts[2],
                                state=parts[3],
                                running=parts[3] == "locked",
                                total=int(parts[4]) if parts[4] else None,
                                free=int(parts[5]) if parts[5] else None))
        elif parts[0] == "HANDLES" and parts[2] != "0":
            print(f"  warning: {parts[2]} console handle(s) could not be closed")
    if not title or not records:
        raise SystemExit(f"console survey returned nothing usable:\n{reply}")
    return title, records


def write_batch(client: LauncherClient, uid: str, running_uid: str, archive: Archive,
                batch: list[Job]) -> list[str]:
    """Write one batch of slices and commit it."""
    pieces = [
        PRELUDE,
        f'local ok, why = install.compatible(image, {{app_id = {archive.app_id}, '
        f'identity = "{archive.identity}"}})',
        'if not ok then return "ERR incompatible: " .. tostring(why) end',
        "local session, swhy = service.open(ffi, bl.call, image, 0x4000)",
        'if not session then return "ERR service.open: " .. tostring(swhy) end',
        f'local writer, wwhy = install.open(session, image, install.decode_base64("{base64.b64encode(bytes.fromhex(uid)).decode()}"), install.decode_base64("{base64.b64encode(bytes.fromhex(running_uid)).decode()}"))',
        'if not writer then session.close_all(); return "ERR open_save: " .. tostring(wwhy) end',
        "local out = {}",
    ]
    for job in batch:
        pieces.append(
            f'do local written, why = writer.put("{job.path}", '
            f'install.decode_base64({lua_string(job.data)}), {job.offset}, {job.total})\n'
            f'  out[#out+1] = written and ("OK\\t{job.path}\\t{job.offset}\\t" .. written)'
            f' or ("ERR\\t{job.path}\\t{job.offset}\\t" .. tostring(why)) end')
    pieces += [
        "local committed, commit_why = writer.commit()",
        'out[#out+1] = committed and "COMMIT\\tok" or ("ERR\\tcommit\\t" .. tostring(commit_why))',
        "writer.close()",
        "local released = session.close_all()",
        'out[#out+1] = ("HANDLES\\t%d\\t%d"):format(#released.closed, #released.failed)',
        'return table.concat(out, "\\n")',
    ]
    reply = client.eval("\n".join(pieces), target="main", timeout=20)
    if not isinstance(reply, str):
        raise SystemExit(f"unexpected console reply: {reply!r}")
    if reply.startswith("ERR"):
        raise SystemExit(f"console refused the batch: {reply}")
    return reply.splitlines()


def verify(client: LauncherClient, uid: str, running_uid: str, archive: Archive,
           paths: list[str]) -> list[str]:
    """Read back each file and compare its CRC-32 with the host's."""
    pieces = [
        PRELUDE,
        "local session, swhy = service.open(ffi, bl.call, image, 0x4000)",
        'if not session then return "ERR service.open: " .. tostring(swhy) end',
        f'local writer, wwhy = install.open(session, image, install.decode_base64("{base64.b64encode(bytes.fromhex(uid)).decode()}"), install.decode_base64("{base64.b64encode(bytes.fromhex(running_uid)).decode()}"))',
        'if not writer then session.close_all(); return "ERR open_save: " .. tostring(wwhy) end',
        "local out = {}",
    ]
    for path in paths:
        pieces.append(
            f'do local crc, size = writer.checksum("{path}")\n'
            f'  out[#out+1] = crc and ("CRC\\t{path}\\t" .. crc .. "\\t" .. tostring(size))'
            f' or ("ERR\\t{path}\\t" .. tostring(size)) end')
    pieces += [
        "writer.close()",
        "session.close_all()",
        'return table.concat(out, "\\n")',
    ]
    reply = client.eval("\n".join(pieces), target="main", timeout=20)
    if not isinstance(reply, str) or reply.startswith("ERR"):
        raise SystemExit(f"verification failed: {reply}")

    problems = []
    seen = set()
    for line in reply.splitlines():
        parts = line.split("\t")
        if parts[0] != "CRC":
            problems.append(f"  {line}")
            continue
        path, crc, size = parts[1], int(parts[2]), int(parts[3])
        want_data = archive.files[path]
        want_crc = zlib.crc32(want_data) & 0xffffffff
        seen.add(path)
        if crc != want_crc or size != len(want_data):
            problems.append(f"  {path}: console crc={crc:#010x} size={size}, "
                            f"archive crc={want_crc:#010x} size={len(want_data)}")
    for path in paths:
        if path not in seen:
            problems.append(f"  {path}: console returned no checksum")
    return problems


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("host")
    ap.add_argument("archive", type=Path, nargs="?",
                    help="the save archive to install; not needed for --list")
    ap.add_argument("-p", "--port", type=int, default=9026)
    ap.add_argument("--slot", help="target account nickname, or a uid prefix")
    ap.add_argument("--list", action="store_true",
                    help="show the title and its selectable slots, then exit")
    ap.add_argument("--dry-run", action="store_true",
                    help="check compatibility, slot and space, then stop")
    args = ap.parse_args()

    problem = argument_problem(archive=args.archive, slot=args.slot, listing=args.list)
    if problem:
        ap.error(problem)

    # Listing asks the console what it is and who is on it; that needs no
    # archive. An install does, and it is read before the console is touched.
    archive = read_archive(args.archive) if args.archive else None
    if archive:
        print(f"archive {archive.path.name}: {archive.game}, identity {archive.identity!r}, "
              f"{len(archive.files)} file(s), {archive.total} bytes")

    with LauncherClient(args.host, args.port, 20) as client:
        build = client.attest().get("build", "?")
        print(f"console build {build}")
        print("staging the console side:")
        stage(client)

        title, records = survey(client)
        print(f"title {title['game']} ({title['app_id']:016x}), "
              f"identity {title['identity']!r}")

        # Compatibility, before anything is selected or written.
        if archive and archive.app_id != title["app_id"]:
            raise SystemExit(
                f"REFUSED: archive is for application {archive.app_id:016x} "
                f"({archive.game}) but the console is running {title['app_id']:016x} "
                f"({title['game']}).")
        if archive and archive.identity != title["identity"]:
            raise SystemExit(
                f"REFUSED: archive save identity {archive.identity!r} does not match "
                f"the running title's {title['identity']!r}.")
        if archive:
            print("compatible: application id and save identity both match")

        running = next((r for r in records if r["running"]), None)
        if not running:
            raise SystemExit("no account reported as running; refusing to guess "
                             "which slot is the way back in")
        print(f"running as {running['nickname']!r} - not selectable")
        for record in records:
            if record["running"]:
                continue
            if record["state"] != "read":
                print(f"  unusable:   {record['nickname']!r} ({record['state']})")
                continue
            used = (record["total"] - record["free"]
                    if record["total"] and record["free"] is not None else None)
            print(f"  selectable: {record['nickname']!r} uid={record['uid']} "
                  + (f"used={used} free={record['free']}" if used is not None else ""))
        if args.list:
            return 0

        target = choose_slot(records, args.slot)
        print(f"target {target['nickname']!r} uid={target['uid']}")
        if target["free"] is not None and archive.total > target["free"]:
            raise SystemExit(f"REFUSED: archive needs {archive.total} bytes but that "
                             f"slot has {target['free']} free")

        batches = plan_batches(archive.files, chunk=BATCH_BYTES)
        print(f"{len(batches)} batch(es), {archive.total} bytes total")
        if args.dry_run:
            print("dry run: nothing written")
            return 0

        written = 0
        for index, batch in enumerate(batches, 1):
            for line in write_batch(client, target["uid"], running["uid"],
                                    archive, batch):
                parts = line.split("\t")
                if parts[0] == "ERR":
                    raise SystemExit(f"write failed: {line}")
                if parts[0] == "OK":
                    written += int(parts[3])
            print(f"  batch {index}/{len(batches)}: {written}/{archive.total} bytes")

        print("verifying what landed, by reading it back:")
        problems = verify(client, target["uid"], running["uid"], archive,
                          sorted(archive.files))
        if problems:
            print("MISMATCH:")
            for line in problems:
                print(line)
            return 1
        print(f"all {len(archive.files)} file(s) verified by CRC-32 and size")
        print(f"\ninstalled into {target['nickname']!r}. Launch the title as that "
              f"account to test it; {running['nickname']!r} is untouched.")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except RpcError as e:
        print(f"rpc error: {e}", file=sys.stderr)
        sys.exit(2)
