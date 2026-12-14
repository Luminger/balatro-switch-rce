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

#[test]
fn a_long_string_cannot_be_closed_by_what_it_holds() {
    assert_eq!(lua_long_string("plain"), "[=[\nplain]=]");
    // Text holding a closing bracket of one level gets the next level.
    assert_eq!(lua_long_string("a]=]b"), "[==[\na]=]b]==]");
    assert_eq!(lua_long_string("x]==="), "[====[\nx]===]====]");
    // A bracket at the very end must not merge with the closing one.
    let ending = lua_long_string("tail]");
    assert_eq!(ending, "[=[\ntail]]=]");
    // The newline after the opening bracket is the one Lua drops, so text
    // that starts with a newline keeps its own.
    assert!(lua_long_string("\nfirst").starts_with("[=[\n\nfirst"));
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
    /// Write log lines of the server's own accord, then answer the request
    /// that was read. This is what a launcher a client is following does:
    /// the notification and the reply share the connection.
    LogThenResult(Value, Value),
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
                let mut heartbeat_due = false;
                let reply = match step {
                    Step::Result(result) => {
                        json!({"jsonrpc": "2.0", "id": request["id"], "result": result})
                    }
                    Step::Error(error) => {
                        json!({"jsonrpc": "2.0", "id": request["id"], "error": error})
                    }
                    Step::WrongId => json!({"jsonrpc": "2.0", "id": 999, "result": 1}),
                    Step::Drop => break,
                    Step::LogThenResult(params, result) => {
                        let notice = json!({"jsonrpc": "2.0", "method": "log", "params": params});
                        stream
                            .write_all(&frame(notice.to_string().as_bytes()))
                            .unwrap();
                        heartbeat_due = true;
                        json!({"jsonrpc": "2.0", "id": request["id"], "result": result})
                    }
                };
                stream
                    .write_all(&frame(reply.to_string().as_bytes()))
                    .unwrap();
                if heartbeat_due {
                    // The client answers the pushed batch with a heartbeat.
                    // It is read here, because a connection closed with
                    // bytes still unread is RESET, and on Windows a reset
                    // throws away the reply the client has not read yet.
                    assert_eq!(read_frame(&mut stream), Some(Vec::new()));
                }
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

// ------------------------------------------------------------------ legacy

/// A launcher from release v1.0.0/v1.1.0: one chunk per connection, read to
/// the end of the client's sending side, answered in text by `answer`.
fn legacy_server(
    connections: usize,
    answer: fn(&str) -> String,
) -> (u16, thread::JoinHandle<Vec<String>>) {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let handle = thread::spawn(move || {
        let mut seen = Vec::new();
        for _ in 0..connections {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = String::new();
            stream.read_to_string(&mut request).unwrap();
            stream.write_all(answer(&request).as_bytes()).unwrap();
            seen.push(request);
        }
        seen
    });
    (port, handle)
}

/// What the release's repl.lua does with a chunk, for the chunks used here.
fn release_repl(chunk: &str) -> String {
    match chunk {
        "return \"loverce\"" => "-> loverce\n".into(),
        "return 41+1" => "-> 42\n".into(),
        "print('a') print('b') return 'done'" => "a\nb\n-> done\n".into(),
        "return 'two\\nlines'" => "-> two\nlines\n".into(),
        "error('boom')" => "error: @repl:1: boom\n".into(),
        "print('seen') error('late')" => "seen\nerror: @repl:1: late\n".into(),
        "syntax error here" => "compile error: @repl:1: '=' expected near 'error'\n".into(),
        other => format!("-> unexpected chunk {other:?}\n"),
    }
}

#[test]
fn a_legacy_reply_is_its_printed_output_then_its_result() {
    let reply = |text: &str| parse_legacy_reply(text).unwrap();
    assert_eq!(
        reply("-> 42\n"),
        LegacyReply {
            output: "".into(),
            result: "42".into()
        }
    );
    assert_eq!(
        reply("a\nb\n-> done\n"),
        LegacyReply {
            output: "a\nb".into(),
            result: "done".into()
        }
    );
    // A result of several lines, with nothing printed, is all result.
    assert_eq!(reply("-> TITLE\tx\nUSER\ty\n").result, "TITLE\tx\nUSER\ty");
    assert_eq!(reply("-> \n").result, "");
}

#[test]
fn legacy_failures_carry_the_codes_the_newer_protocol_uses() {
    let code = |text: &str| match parse_legacy_reply(text) {
        Err(Error::Rpc {
            code,
            message,
            data,
        }) => (code, message, data),
        other => panic!("expected an rpc error for {text:?}, got {other:?}"),
    };
    assert_eq!(
        code("error: @repl:1: boom\n"),
        (101, "@repl:1: boom".into(), None)
    );
    let (number, message, data) = code("seen\nerror: @repl:1: late\n");
    assert_eq!((number, message.as_str()), (101, "@repl:1: late"));
    assert_eq!(data.unwrap()["output"], "seen");
    assert_eq!(code("compile error: @repl:1: x\n").0, 100);
    assert_eq!(code("request too large\n").0, 103);
    assert_eq!(code("reply too large\n").0, 104);
    assert_eq!(code("internal evaluation error\n").0, -32603);
    assert!(matches!(
        parse_legacy_reply("garbage\n"),
        Err(Error::Transport { .. })
    ));
}

#[test]
fn a_legacy_launcher_is_detected_and_evaluates_one_chunk_per_connection() {
    let (port, done) = legacy_server(4, release_repl);
    let timeout = Duration::from_secs(5);
    assert_eq!(
        detect("127.0.0.1", port, timeout).unwrap(),
        Protocol::Legacy
    );
    let mut session = Session::open("127.0.0.1", port, timeout).unwrap();
    assert_eq!(session.protocol(), Protocol::Legacy);
    assert_eq!(session.max_chunk(), LEGACY_MAX_REQUEST);
    assert_eq!(session.eval_main("return 41+1").unwrap(), "42");
    assert_eq!(
        session.eval_main("return 'two\\nlines'").unwrap(),
        "two\nlines"
    );
    drop(session);
    let seen = done.join().unwrap();
    assert_eq!(
        seen,
        [
            "return \"loverce\"",
            "return \"loverce\"",
            "return 41+1",
            "return 'two\\nlines'"
        ]
    );
}

#[test]
fn a_legacy_launcher_never_answers_the_current_protocol() {
    // It reads until the sender closes, so a client that assumes the
    // current protocol just waits. That has to end as a timeout that says
    // so, on every platform, because it is what the hint is hung on.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut sent = Vec::new();
        let _ = stream.read_to_end(&mut sent);
        sent
    });
    let mut current = Client::new("127.0.0.1", port, Duration::from_millis(300));
    match current.ping() {
        Err(Error::Transport {
            message,
            request: Some(_),
        }) => {
            assert!(message.starts_with("no reply within"), "{message}");
        }
        other => panic!("expected a timeout, got {other:?}"),
    }
    drop(current);
    assert!(server.join().unwrap().starts_with(OPENER));
}

#[test]
fn a_chunk_too_large_for_a_legacy_launcher_is_refused_before_it_is_sent() {
    // Nothing listens: the refusal must come without a connection.
    let chunk = "x".repeat(LEGACY_MAX_REQUEST + 1);
    match legacy_eval("127.0.0.1", 9, Duration::from_secs(1), &chunk) {
        Err(Error::Rpc {
            code: 103, message, ..
        }) => assert!(message.contains("32768"), "{message}"),
        other => panic!("expected a too-large refusal, got {other:?}"),
    }
}

#[test]
fn a_json_rpc_launcher_is_detected_by_the_line_it_rejects_a_probe_with() {
    // The newer server answers anything that is not its opener with one line.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut sent = Vec::new();
        stream.read_to_end(&mut sent).unwrap();
        assert!(sent.len() >= OPENER.len() && &sent[..OPENER.len()] != OPENER);
        stream.write_all(b"JSONRPC/1 expected\n").unwrap();
    });
    assert_eq!(
        detect("127.0.0.1", port, Duration::from_secs(5)).unwrap(),
        Protocol::JsonRpc
    );
    server.join().unwrap();
}

#[test]
fn something_that_is_not_a_launcher_is_reported_as_such() {
    let (port, _done) = legacy_server(1, |_| "HTTP/1.1 400 Bad Request\r\n\r\n".into());
    match detect("127.0.0.1", port, Duration::from_secs(5)) {
        Err(Error::Transport { message, .. }) => {
            assert!(message.contains("is not a launcher"), "{message}")
        }
        other => panic!("expected a refusal, got {other:?}"),
    }
}

// ------------------------------------------------------------ the log
//
// Following is the one thing the launcher starts by itself: a subscribed
// connection carries frames nobody asked for. What has to hold is that a
// client tells those from its replies, keeps them, and can say what it
// missed.

#[test]
fn a_batch_says_where_it_sits_and_what_was_missed() {
    let batch = LogBatch::read(&json!({"first": 7, "last": 9, "held": 3,
                                       "lines": ["a", "b", "c"]}))
    .unwrap();
    assert_eq!(batch.lines.len(), 3);
    assert_eq!(batch.missed(6), 0);
    // Four lines written while this reader was away, and gone from the
    // launcher's own hold: 3, 4, 5 and 6.
    assert_eq!(batch.missed(2), 4);
    // A reader that has read nothing has missed nothing: whatever the
    // launcher dropped before it attached was never its to read.
    assert_eq!(batch.missed(0), 0);
    // An empty batch names where the next line will be, so a keepalive
    // moves nobody's position.
    let beat = LogBatch::read(&json!({"first": 10, "last": 9, "lines": []})).unwrap();
    assert!(beat.lines.is_empty() && beat.missed(9) == 0);
    assert!(beat.end.is_none());
    // The launcher ends a subscription itself when a newer follower takes
    // its place, and says so in a last batch.
    let last = LogBatch::read(&json!({"first": 10, "last": 9, "lines": [],
                                      "end": "displaced by a newer follower"}))
    .unwrap();
    assert_eq!(last.end.as_deref(), Some("displaced by a newer follower"));
    assert_eq!(vectors()["log"]["end_field"], "end");
    assert!(LogBatch::read(&json!({"first": 1})).is_err());
    assert!(LogBatch::read(&json!("nothing")).is_err());
}

#[test]
fn subscribing_asks_for_the_log_and_reads_what_arrives_unasked() {
    let (port, done) = server(vec![vec![
        Step::Result(json!({"first": 1, "last": 2, "held": 2, "lines": ["one", "two"]})),
        // A line arrives before the reply to the ping that was sent next.
        Step::LogThenResult(
            json!({"first": 3, "last": 3, "held": 3, "lines": ["three"]}),
            json!({"seq": 4}),
        ),
    ]]);
    let mut c = client(port);
    let opening = c.subscribe_logs(None, None).unwrap();
    assert_eq!(opening.lines, vec!["one", "two"]);

    // The ordinary call still gets its own answer, not the log line.
    assert_eq!(c.ping().unwrap()["seq"], 4);
    // And the line is not lost: it was put aside and comes back here.
    let pushed = c.next_log(Duration::from_millis(50)).unwrap().unwrap();
    assert_eq!(pushed.lines, vec!["three"]);
    assert_eq!(pushed.missed(opening.last), 0);

    drop(c);
    let seen = done.join().unwrap();
    let first: Value = serde_json::from_slice(&seen[0]).unwrap();
    let methods = &vectors()["log"]["methods"];
    assert_eq!(
        first,
        json!({"jsonrpc": "2.0", "id": 1, "method": methods["subscribe"],
               "params": {"from": null}})
    );
}

#[test]
fn the_shared_vectors_name_what_following_sends_and_accepts() {
    // Two clients, one protocol: the method names and the shape of a batch
    // are fixed in the vectors file both are held to.
    let v = vectors();
    let methods = &v["log"]["methods"];
    assert_eq!(methods["tail"], "log.tail");
    assert_eq!(methods["subscribe"], "log.subscribe");
    assert_eq!(methods["unsubscribe"], "log.unsubscribe");
    assert_eq!(v["log"]["notification_method"], "log");
    let batch = LogBatch::read(&json!({"first": 1, "last": 1, "held": 1, "lines": ["x"]})).unwrap();
    for field in strings(&v["log"]["batch_fields"]) {
        // Every field the vectors name is one this client reads.
        match field.as_str() {
            "first" => assert_eq!(batch.first, 1),
            "last" => assert_eq!(batch.last, 1),
            "held" => assert_eq!(batch.held, 1),
            "lines" => assert_eq!(batch.lines, vec!["x"]),
            other => panic!("the vectors name a batch field this client ignores: {other}"),
        }
    }
}

#[test]
fn a_silent_launcher_is_not_an_error_and_a_gone_one_is() {
    // Nothing on the wire: following waits, then says so without closing.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut opener = [0u8; 10];
        stream.read_exact(&mut opener).unwrap();
        // Hold the connection open, saying nothing, then close it.
        thread::sleep(Duration::from_millis(120));
        drop(stream);
    });
    let mut c = client(port);
    c.connect().unwrap();
    assert_eq!(c.next_log(Duration::from_millis(30)).unwrap(), None);
    // The connection is still the same one: a quiet launcher is not a lost
    // one, and nothing was re-sent.
    let gone = loop {
        match c.next_log(Duration::from_millis(60)) {
            Ok(None) => continue,
            other => break other,
        }
    };
    assert!(
        matches!(&gone, Err(Error::Transport { message, .. }) if message.contains("closed by peer")),
        "{gone:?}"
    );
    server.join().unwrap();
}

#[test]
fn a_reply_nobody_asked_for_ends_the_following() {
    let (port, done) = server(vec![vec![Step::Result(
        json!({"first": 1, "last": 1, "held": 1, "lines": ["only"]}),
    )]]);
    let mut c = client(port);
    c.subscribe_logs(Some(0), None).unwrap();
    // The scripted server answers nothing further and closes; a client that
    // is following reports that rather than waiting for a frame that the
    // protocol says will not come.
    assert!(c.next_log(Duration::from_millis(200)).is_err());
    done.join().unwrap();
}

#[test]
fn every_pushed_batch_is_answered_with_a_heartbeat() {
    // The launcher finds a follower that has gone by what it no longer
    // sends, so a follower that IS there has to say so: one empty frame for
    // every batch it reads, and nothing else.
    assert_eq!(
        unhex(vectors()["heartbeat_frame_hex"].as_str().unwrap()),
        HEARTBEAT
    );
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut opener = [0u8; 10];
        stream.read_exact(&mut opener).unwrap();
        let request: Value = serde_json::from_slice(&read_frame(&mut stream).unwrap()).unwrap();
        let reply = json!({"jsonrpc": "2.0", "id": request["id"],
                           "result": {"first": 1, "last": 0, "held": 0, "lines": [],
                                      "keepalive": 2}});
        stream
            .write_all(&frame(reply.to_string().as_bytes()))
            .unwrap();
        let mut answers = Vec::new();
        for number in 1..=2 {
            let notice = json!({"jsonrpc": "2.0", "method": "log",
                                "params": {"first": number, "last": number, "held": 1,
                                           "lines": ["x"]}});
            stream
                .write_all(&frame(notice.to_string().as_bytes()))
                .unwrap();
            // What comes back for it: exactly one frame, and it is empty.
            answers.push(read_frame(&mut stream).unwrap());
        }
        (request, answers)
    });
    let mut c = client(port);
    let opening = c.subscribe_logs(Some(7), Some(2.0)).unwrap();
    assert_eq!(opening.keepalive, Some(2.0));
    assert_eq!(
        c.next_log(Duration::from_secs(2)).unwrap().unwrap().first,
        1
    );
    assert_eq!(
        c.next_log(Duration::from_secs(2)).unwrap().unwrap().first,
        2
    );
    let (request, answers) = server.join().unwrap();
    assert_eq!(request["params"], json!({"from": 7, "keepalive": 2.0}));
    assert_eq!(answers, vec![Vec::<u8>::new(), Vec::<u8>::new()]);
}
