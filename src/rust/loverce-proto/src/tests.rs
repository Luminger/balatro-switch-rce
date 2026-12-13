//! The shared protocol vectors, and the client against a scripted server.

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::thread;
use std::time::Duration;

use serde_json::{json, Value};

use super::*;

/// The vectors the Python client is held to as well.
fn vectors() -> Value {
    serde_json::from_str(include_str!("../../../../test/protocol_vectors.json")).unwrap()
}

fn unhex(text: &str) -> Vec<u8> {
    (0..text.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&text[i..i + 2], 16).unwrap())
        .collect()
}

fn strings(value: &Value) -> Vec<String> {
    value
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v.as_str().unwrap().to_string())
        .collect()
}

#[test]
fn constants_match_the_shared_vectors() {
    let v = vectors();
    assert_eq!(unhex(v["opener_hex"].as_str().unwrap()), OPENER);
    assert_eq!(v["default_port"].as_u64().unwrap(), u64::from(DEFAULT_PORT));
    assert_eq!(
        v["payload_target"].as_str().unwrap(),
        PAYLOAD_TARGET.as_str()
    );
    for (code, name) in v["app_error_names"].as_object().unwrap() {
        assert_eq!(app_error_name(code.parse().unwrap()), name.as_str());
    }
    assert_eq!(app_error_name(-32601), None);
}

#[test]
fn digest_matches_the_console_for_every_vector() {
    let v = vectors();
    let cases = v["fnv32a"].as_array().unwrap();
    assert!(cases.len() >= 8);
    for case in cases {
        let mut input = Vec::new();
        for part in case["parts"].as_array().unwrap() {
            let bytes = unhex(part["hex"].as_str().unwrap());
            for _ in 0..part["times"].as_u64().unwrap() {
                input.extend_from_slice(&bytes);
            }
        }
        assert_eq!(
            fnv32a(&input),
            case["digest"].as_str().unwrap(),
            "{} bytes",
            input.len()
        );
    }
    // Not the textbook FNV-1a: the console multiplies in doubles.
    assert_ne!(fnv32a(b"a"), "e40c292c");
}

#[test]
fn framing_and_lua_rendering_match_the_shared_vectors() {
    let v = vectors();
    for case in v["frame"].as_array().unwrap() {
        assert_eq!(
            frame(&unhex(case["payload_hex"].as_str().unwrap())),
            unhex(case["frame_hex"].as_str().unwrap())
        );
    }
    for case in v["lua_args"].as_array().unwrap() {
        assert_eq!(
            lua_args(&strings(&case["args"])),
            case["lua"].as_str().unwrap()
        );
    }
    for case in v["payload_chunk"].as_array().unwrap() {
        assert_eq!(
            payload_chunk(case["source"].as_str().unwrap(), &strings(&case["args"])),
            case["chunk"].as_str().unwrap()
        );
    }
    for case in v["stage_chunk"].as_array().unwrap() {
        assert_eq!(
            stage_chunk(
                case["name"].as_str().unwrap(),
                case["source"].as_str().unwrap()
            ),
            case["chunk"].as_str().unwrap()
        );
    }
}

#[test]
fn module_naming_matches_the_shared_vectors() {
    let v = vectors();
    for case in v["module_names"].as_array().unwrap() {
        let expected: Vec<(String, String)> = case["modules"]
            .as_array()
            .unwrap()
            .iter()
            .map(|pair| {
                (
                    pair[0].as_str().unwrap().to_string(),
                    pair[1].as_str().unwrap().to_string(),
                )
            })
            .collect();
        let got = module_names(
            case["root"].as_str().unwrap(),
            &strings(&case["files"]),
            case["prefix"].as_str().unwrap(),
        );
        assert_eq!(got, expected);
    }
    for (name, valid) in v["is_module_name"].as_object().unwrap() {
        assert_eq!(is_module_name(name), valid.as_bool().unwrap(), "{name:?}");
    }
}

/// What the scripted server does with each request it reads.
enum Step {
    /// Answer with this result, echoing the request id.
    Result(Value),
    /// Answer with this error object.
    Error(Value),
    /// Answer with a result under a different id.
    WrongId,
    /// Close the connection without answering.
    Drop,
}

fn read_frame(stream: &mut TcpStream) -> Option<Vec<u8>> {
    let mut length = [0u8; 4];
    stream.read_exact(&mut length).ok()?;
    let mut body = vec![0u8; u32::from_le_bytes(length) as usize];
    stream.read_exact(&mut body).ok()?;
    Some(body)
}

/// Serve `connections` scripted connections; returns the port and, when the
/// server is done, every request payload it received.
fn server(connections: Vec<Vec<Step>>) -> (u16, thread::JoinHandle<Vec<Vec<u8>>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let handle = thread::spawn(move || {
        let mut seen = Vec::new();
        for steps in connections {
            let (mut stream, _) = listener.accept().unwrap();
            let mut opener = [0u8; 10];
            stream.read_exact(&mut opener).unwrap();
            assert_eq!(&opener, OPENER, "every connection starts with the opener");
            for step in steps {
                let Some(payload) = read_frame(&mut stream) else {
                    break;
                };
                let request: Value = serde_json::from_slice(&payload).unwrap();
                seen.push(payload);
                let reply = match step {
                    Step::Result(result) => {
                        json!({"jsonrpc": "2.0", "id": request["id"], "result": result})
                    }
                    Step::Error(error) => {
                        json!({"jsonrpc": "2.0", "id": request["id"], "error": error})
                    }
                    Step::WrongId => json!({"jsonrpc": "2.0", "id": 999, "result": 1}),
                    Step::Drop => break,
                };
                stream
                    .write_all(&frame(reply.to_string().as_bytes()))
                    .unwrap();
            }
        }
        seen
    });
    (port, handle)
}

fn client(port: u16) -> Client {
    Client::new("127.0.0.1", port, Duration::from_secs(5))
}

#[test]
fn a_call_sends_one_framed_request_and_returns_the_result() {
    let (port, done) = server(vec![vec![
        Step::Result(json!(42)),
        Step::Result(json!({"seq": 9})),
    ]]);
    let mut c = client(port);
    let options = EvalOptions {
        quota: Some(0),
        target: Some(Target::Main),
        timeout: Some(2.5),
    };
    assert_eq!(c.eval("return 41+1", &options).unwrap(), json!(42));
    assert_eq!(c.ping().unwrap()["seq"], 9);
    drop(c);
    let seen = done.join().unwrap();
    let first: Value = serde_json::from_slice(&seen[0]).unwrap();
    assert_eq!(
        first,
        json!({"jsonrpc": "2.0", "id": 1, "method": "eval",
               "params": {"chunk": "return 41+1", "quota": 0, "target": "main", "timeout": 2.5}})
    );
    let second: Value = serde_json::from_slice(&seen[1]).unwrap();
    assert_eq!(second, json!({"jsonrpc": "2.0", "id": 2, "method": "ping"}));
}

#[test]
fn an_error_response_is_an_rpc_error_with_its_data() {
    let (port, _done) = server(vec![vec![Step::Error(
        json!({"code": 101, "message": "boom", "data": {"traceback": "t", "output": "printed"}}),
    )]]);
    match client(port).eval("error('boom')", &EvalOptions::default()) {
        Err(Error::Rpc {
            code,
            message,
            data,
        }) => {
            assert_eq!((code, message.as_str()), (101, "boom"));
            assert_eq!(data.unwrap()["output"], "printed");
        }
        other => panic!("expected an rpc error, got {other:?}"),
    }
    let shown = Error::Rpc {
        code: 101,
        message: "boom".into(),
        data: None,
    }
    .to_string();
    assert_eq!(shown, "rpc error 101 (runtime error): boom");
}

#[test]
fn a_lost_transport_reports_the_request_and_is_settled_from_the_journal() {
    // The connection dies with the request unanswered. The client must not
    // send it again; it reconnects and asks the journal by digest.
    let (port, done) = server(vec![
        vec![Step::Drop],
        vec![Step::Result(json!([
            {"seq": 1, "digest": "00000000", "state": "done", "head": "{}"},
            {"seq": 2, "digest": "PLACEHOLDER", "state": "done",
             "head": "{\"id\":1,\"result\":42}"}
        ]))],
    ]);
    let mut c = client(port);
    let pending = match c.eval("return 41+1", &EvalOptions::default()) {
        Err(Error::Transport {
            request: Some(request),
            message,
        }) => {
            assert_eq!(message, "connection closed by peer");
            request
        }
        other => panic!("expected a transport error carrying the request, got {other:?}"),
    };
    assert_eq!((pending.id, pending.method.as_str()), (1, "eval"));

    // The scripted journal cannot know the digest in advance, so look the
    // request up under the placeholder the server filed it as.
    let filed = PendingRequest {
        digest: "PLACEHOLDER".into(),
        ..pending.clone()
    };
    let outcome = c.settle(&filed).unwrap();
    assert_eq!(outcome.state, "done");
    assert_eq!(outcome.reply.unwrap()["result"], 42);

    drop(c);
    let seen = done.join().unwrap();
    assert_eq!(seen.len(), 2, "the lost request was sent exactly once");
    assert_eq!(
        pending.digest,
        fnv32a(&seen[0]),
        "the digest is of the bytes sent"
    );
    let lookup: Value = serde_json::from_slice(&seen[1]).unwrap();
    assert_eq!(lookup["method"], "journal");
}

#[test]
fn a_request_the_journal_never_saw_is_absent() {
    let (port, _done) = server(vec![vec![Step::Result(json!([]))]]);
    let pending = PendingRequest {
        id: 1,
        method: "eval".into(),
        params: None,
        digest: "feedface".into(),
    };
    let outcome = client(port).settle(&pending).unwrap();
    assert_eq!((outcome.state.as_str(), outcome.reply), ("absent", None));
}

#[test]
fn a_reply_to_another_request_is_a_transport_error() {
    let (port, _done) = server(vec![vec![Step::WrongId]]);
    match client(port).ping() {
        Err(Error::Transport {
            message,
            request: Some(_),
        }) => {
            assert_eq!(message, "reply id 999 does not match request 1");
        }
        other => panic!("expected a transport error, got {other:?}"),
    }
}

#[test]
fn nothing_listening_is_a_transport_error_without_a_request() {
    let port = TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    match client(port).ping() {
        Err(Error::Transport {
            message,
            request: None,
        }) => {
            assert!(
                message.starts_with(&format!("connect 127.0.0.1:{port}: ")),
                "{message}"
            );
        }
        other => panic!("expected a connect failure, got {other:?}"),
    }
}

#[test]
fn timed_reports_the_console_side_cost_of_that_exact_request() {
    let (port, _done) = server(vec![vec![
        Step::Result(json!({"seq": 10})),
        Step::Result(json!("ok")),
        Step::Result(json!([
            {"seq": 11, "method": "ping", "t0": 5.0, "t1": 5.5, "state": "done"},
            {"seq": 12, "method": "eval", "t0": 6.0, "t1": 6.25, "state": "done"},
            {"seq": 13, "method": "journal", "t0": 7.0, "state": "running"}
        ])),
    ]]);
    let (result, duration) = client(port)
        .timed("eval", Some(json!({"chunk": "return 'ok'"})))
        .unwrap();
    assert_eq!(result, "ok");
    assert_eq!(duration, Some(0.25));
}
