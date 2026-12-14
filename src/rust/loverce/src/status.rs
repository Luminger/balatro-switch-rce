//! `loverce status`: what is running on the console.

use clap::Args;
use loverce_proto::Session;
use serde_json::{json, Map, Value};

use crate::{Connection, Outcome};

/// What a release from before JSON-RPC can say about itself: it has no
/// `ping` or `attest`, but it evaluates this.
const LEGACY_STATUS: &str = r#"
local launcher = rawget(_G, "__BL") or {}
local found, stamp = pcall(require, "bl.stamp")
local build = "?"
if found then
  local computed, id = pcall(stamp.compute)
  if computed then build = tostring(id) end
end
return table.concat({tostring(launcher.state), build,
                     tostring(launcher.info and launcher.info.version)}, "\t")
"#;

/// What to do about a launcher that speaks the earlier protocol.
const LEGACY_ADVICE: &str = "this is a launcher from release v1.0.0 or v1.1.0; \
                             update it with `loverce slots` and `loverce install`";

#[derive(Args)]
pub struct StatusArgs {
    #[command(flatten)]
    connection: Connection,
    /// Print the raw replies as JSON
    #[arg(long)]
    json: bool,
    /// Also list the server's journal of recent requests
    #[arg(long)]
    journal: bool,
}

/// The fields worth a line each, in reading order.
const FIELDS: [&str; 11] = [
    "state", "build", "host", "forwards", "sdk", "port", "protocol", "uptime", "clients",
    "handled", "seq",
];

fn show(key: &str, value: &Value) -> String {
    match (key, value) {
        ("sdk", Value::Number(n)) if n.is_u64() => format!("0x{:x}", n.as_u64().unwrap()),
        ("uptime", Value::Number(n)) => format!("{:.1} s", n.as_f64().unwrap_or(0.0)),
        (_, Value::String(text)) => text.clone(),
        (_, other) => other.to_string(),
    }
}

/// One aligned `key  value` line per field: the known ones first, in
/// order, then anything a newer launcher reports that this client has not
/// heard of.
pub fn lines(attest: &Value, ping: &Value) -> Vec<String> {
    let mut merged = Map::new();
    for source in [ping, attest] {
        if let Value::Object(map) = source {
            for (key, value) in map {
                merged.insert(key.clone(), value.clone());
            }
        }
    }
    let mut keys: Vec<String> = FIELDS
        .iter()
        .filter(|key| merged.contains_key(**key))
        .map(|key| key.to_string())
        .collect();
    for key in merged.keys() {
        if !FIELDS.contains(&key.as_str()) {
            keys.push(key.clone());
        }
    }
    keys.iter()
        .map(|key| format!("{key:<9} {}", show(key, &merged[key])))
        .collect()
}

pub fn status(args: StatusArgs) -> Outcome {
    // Status is how one finds out what is running, so it is the one
    // everyday command that also recognises a launcher from before the
    // current protocol.
    let mut session = args.connection.session(0.0)?;
    let Session::JsonRpc(client) = &mut session else {
        if args.journal {
            return Err(format!("the journal needs the current protocol: {LEGACY_ADVICE}").into());
        }
        let reply = session.eval_main(LEGACY_STATUS)?;
        let mut fields = reply.split('\t');
        let mut next = || fields.next().unwrap_or("?").to_string();
        let (state, build, image) = (next(), next(), next());
        let protocol = "text, as in releases v1.0.0 and v1.1.0";
        if args.json {
            println!(
                "{}",
                json!({"state": state, "build": build, "image": image, "protocol": protocol})
            );
        } else {
            println!(
                "state     {state}\nbuild     {build}\nimage     {image}\nprotocol  {protocol}"
            );
            eprintln!("{LEGACY_ADVICE}");
        }
        return Ok(());
    };
    let attest = client.attest()?;
    let ping = client.ping()?;
    if args.json {
        println!("{}", json!({"attest": attest, "ping": ping}));
    } else {
        for line in lines(&attest, &ping) {
            println!("{line}");
        }
    }
    if args.journal {
        for entry in client.journal(0)? {
            println!("{entry}");
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::lines;
    use serde_json::json;

    #[test]
    fn known_fields_come_first_in_order_and_unknown_ones_are_kept() {
        let attest = json!({"state": "serving", "build": "016eb74c", "sdk": 4797235200u64,
                            "host": "worker", "forwards": true, "port": 9026});
        let ping = json!({"protocol": "JSONRPC/1", "uptime": 12.345, "clients": 1,
                          "handled": 7, "seq": 9, "host": "worker", "novel": "x"});
        assert_eq!(
            lines(&attest, &ping),
            vec![
                "state     serving",
                "build     016eb74c",
                "host      worker",
                "forwards  true",
                "sdk       0x11df00000",
                "port      9026",
                "protocol  JSONRPC/1",
                "uptime    12.3 s",
                "clients   1",
                "handled   7",
                "seq       9",
                "novel     x",
            ]
        );
    }
}
