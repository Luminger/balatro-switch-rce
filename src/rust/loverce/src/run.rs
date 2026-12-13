//! `loverce run`: evaluate Lua on the console.

use std::path::{Path, PathBuf};

use clap::Args;
use loverce_proto::{eval_params, payload_chunk, EvalOptions, Session, Target, PAYLOAD_TARGET};
use serde_json::Value;

use crate::stage::{self, Module};
use crate::{legacy_only_runs_chunks, Connection, Failure, Outcome, State};

#[derive(Args)]
pub struct RunArgs {
    #[command(flatten)]
    connection: Connection,
    /// A Lua chunk; with --payload, the payload's arguments instead
    words: Vec<String>,
    /// Read the chunk from a file
    #[arg(long, conflicts_with = "payload")]
    file: Option<PathBuf>,
    /// Push and run a payload: a Lua file, or a directory with a main.lua.
    /// Always on the main state
    #[arg(long)]
    payload: Option<PathBuf>,
    /// Which Lua state runs the chunk [default: the one serving the connection]
    #[arg(long, value_enum, conflicts_with = "payload")]
    on: Option<State>,
    /// Instruction-count quota; 0 disables it
    #[arg(long)]
    quota: Option<u64>,
    /// Seconds a main-state request may wait for the main thread
    #[arg(long)]
    wait: Option<f64>,
    /// Also report what the request cost on the console, by its own clock
    #[arg(long)]
    time: bool,
}

fn read(path: &Path) -> Result<String, Failure> {
    std::fs::read_to_string(path).map_err(|e| Failure::Refused(format!("{}: {e}", path.display())))
}

/// A payload on disk: what runs, and the modules it brings with it.
#[derive(Debug, PartialEq)]
pub struct Payload {
    /// The file that returns the payload's spec.
    pub main: PathBuf,
    /// Modules to stage into the main state before it runs.
    pub modules: Vec<Module>,
}

/// Read a payload's shape from disk.
///
/// A file is a payload on its own. A directory is one when it has a
/// `main.lua`: that is what runs, and every other Lua file in it is a
/// module under the directory's name, so `lib/util.lua` in `survey/` is
/// `survey.lib.util`. A directory without a `main.lua` is a module tree for
/// `loverce stage`, not a payload, and is refused rather than guessed at.
pub fn payload(path: &Path) -> Result<Payload, String> {
    if !path.is_dir() {
        return Ok(Payload {
            main: path.to_path_buf(),
            modules: Vec::new(),
        });
    }
    let main = path.join("main.lua");
    if !main.is_file() {
        return Err(format!(
            "{}: not a payload: a payload directory has a main.lua \
             (to load a module tree, use `loverce stage`)",
            path.display()
        ));
    }
    // A payload's modules live under its own name. The launcher's own
    // namespace is not a payload's to replace.
    if stage::directory_name(path)? == "launcher" {
        return Err(format!(
            "{}: a payload cannot be named \"launcher\"; its modules would replace the launcher's",
            path.display()
        ));
    }
    let files: Vec<String> = stage::files_in(path)?
        .into_iter()
        .filter(|file| file != "main.lua")
        .collect();
    Ok(Payload {
        main,
        modules: stage::modules_of(path, &files, "")?,
    })
}

/// A result as the console means it: a string is text, anything else JSON.
pub fn render(result: &Value) -> String {
    match result {
        Value::String(text) => text.trim_end_matches('\n').to_string(),
        other => other.to_string(),
    }
}

pub fn run(args: RunArgs) -> Outcome {
    let mut options = EvalOptions {
        quota: args.quota,
        timeout: args.wait,
        target: None,
    };
    let mut modules = Vec::new();
    let chunk = if let Some(path) = &args.payload {
        options.target = Some(PAYLOAD_TARGET);
        let found = payload(path)?;
        modules = found.modules;
        payload_chunk(&read(&found.main)?, &args.words)
    } else {
        options.target = args.on.map(Target::from);
        match &args.file {
            Some(path) if args.words.is_empty() => read(path)?,
            Some(_) => return Err("give a chunk or --file, not both".into()),
            None if args.words.is_empty() => {
                return Err("nothing to run: give a Lua chunk, --file or --payload".into())
            }
            None => args.words.join(" "),
        }
    };

    // A main-state request may legitimately wait for the main thread.
    let mut session = args.connection.session(args.wait.unwrap_or(0.0) + 5.0)?;
    if matches!(session, Session::Legacy { .. }) {
        // A release from before JSON-RPC: one chunk, in its main state.
        let unsupported = [
            (args.payload.is_some(), "a payload"),
            (matches!(args.on, Some(State::Worker)), "--on worker"),
            (args.time, "--time"),
            (args.quota.is_some(), "--quota"),
        ];
        if let Some((_, what)) = unsupported.iter().find(|(asked, _)| *asked) {
            return Err(legacy_only_runs_chunks(what));
        }
        let reply = session.eval_main_reply(&chunk)?;
        if !reply.output.is_empty() {
            println!("{}", reply.output);
        }
        println!("{}", reply.result);
        return Ok(());
    }
    // A payload's modules go in first. Progress goes to stderr: stdout is
    // the payload's own answer.
    stage::send(&mut session, &modules, PAYLOAD_TARGET, |module, bytes| {
        eprintln!("staged {} ({bytes} bytes)", module.name);
    })?;
    let Session::JsonRpc(client) = &mut session else {
        unreachable!("a legacy session returned above");
    };
    let params = eval_params(&chunk, &options);
    if args.time {
        let (result, duration) = client.timed("eval", Some(params))?;
        println!("{}", render(&result));
        match duration {
            Some(seconds) => eprintln!("console: {:.3} ms", seconds * 1000.0),
            None => eprintln!("console: the journal no longer holds this request"),
        }
    } else {
        println!("{}", render(&client.call("eval", Some(params))?));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::{payload, render};
    use crate::stage::tests::Scratch;
    use serde_json::json;

    #[test]
    fn a_directory_with_a_main_is_a_payload_and_brings_its_modules() {
        let scratch = Scratch::new("payload");
        scratch.file("survey/main.lua", "return {}");
        scratch.file("survey/lib/util.lua", "return {}");
        scratch.file("survey/steps/init.lua", "return {}");
        scratch.file("survey/data/table.json", "{}");
        let found = payload(&scratch.0.join("survey")).unwrap();
        assert_eq!(found.main, scratch.0.join("survey").join("main.lua"));
        let names: Vec<&str> = found
            .modules
            .iter()
            .map(|module| module.name.as_str())
            .collect();
        // main.lua is what runs; it is not also a module.
        assert_eq!(names, ["survey.lib.util", "survey.steps"]);
    }

    #[test]
    fn a_file_is_a_payload_on_its_own() {
        let scratch = Scratch::new("payload-file");
        let file = scratch.file("mounts.lua", "return {}");
        let found = payload(&file).unwrap();
        assert_eq!((found.main, found.modules.len()), (file, 0));
    }

    #[test]
    fn a_directory_that_is_not_a_payload_is_refused() {
        let scratch = Scratch::new("payload-refused");
        scratch.file("tree/stats.lua", "return {}");
        assert!(payload(&scratch.0.join("tree"))
            .unwrap_err()
            .contains("not a payload"));
        scratch.file("launcher/main.lua", "return {}");
        scratch.file("launcher/log.lua", "return {}");
        assert!(payload(&scratch.0.join("launcher"))
            .unwrap_err()
            .contains("cannot be named"));
    }

    #[test]
    fn a_string_result_is_printed_as_text_and_anything_else_as_json() {
        assert_eq!(render(&json!("two\nlines\n")), "two\nlines");
        assert_eq!(render(&json!(42)), "42");
        assert_eq!(render(&json!({"a": [1, "ö"]})), r#"{"a":[1,"ö"]}"#);
        assert_eq!(render(&json!(null)), "null");
    }
}
