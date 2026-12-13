//! `loverce run`: evaluate Lua on the console.

use std::path::PathBuf;

use clap::Args;
use loverce_proto::{eval_params, payload_chunk, EvalOptions, Target, PAYLOAD_TARGET};
use serde_json::Value;

use crate::{Connection, Failure, Outcome, State};

#[derive(Args)]
pub struct RunArgs {
    #[command(flatten)]
    connection: Connection,
    /// A Lua chunk; with --payload, the payload's arguments instead
    words: Vec<String>,
    /// Read the chunk from a file
    #[arg(long, conflicts_with = "payload")]
    file: Option<PathBuf>,
    /// Push and run a payload file (see payloads/); always on the main state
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

fn read(path: &PathBuf) -> Result<String, Failure> {
    std::fs::read_to_string(path).map_err(|e| Failure::Refused(format!("{}: {e}", path.display())))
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
    let chunk = if let Some(path) = &args.payload {
        options.target = Some(PAYLOAD_TARGET);
        payload_chunk(&read(path)?, &args.words)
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
    let mut client = args.connection.client_with(args.wait.unwrap_or(0.0) + 5.0);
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
    use super::render;
    use serde_json::json;

    #[test]
    fn a_string_result_is_printed_as_text_and_anything_else_as_json() {
        assert_eq!(render(&json!("two\nlines\n")), "two\nlines");
        assert_eq!(render(&json!(42)), "42");
        assert_eq!(render(&json!({"a": [1, "ö"]})), r#"{"a":[1,"ö"]}"#);
        assert_eq!(render(&json!(null)), "null");
    }
}
