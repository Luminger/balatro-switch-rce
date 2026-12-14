//! Client for the launcher's JSONRPC/1 protocol (`docs/rpc-protocol.md`).
//!
//! The wire is a ten-byte opener, then length-prefixed JSON-RPC 2.0 frames
//! over one persistent TCP connection. There is no authentication and no
//! transport security: every connection is arbitrary Lua execution inside
//! the title, by design.
//!
//! The client NEVER retransmits. A call that loses its transport returns
//! [`Error::Transport`] carrying the unresolved request, and
//! [`Client::settle`] learns its outcome afterwards from the server's
//! journal, by request digest. Sending a request twice could run it twice.

use std::collections::VecDeque;
use std::fmt;
use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

use serde_json::{json, Map, Value};

pub const DEFAULT_PORT: u16 = 9026;
pub const OPENER: &[u8] = b"JSONRPC/1\n";
/// An empty frame: a length with nothing after it. It is not a request and
/// is never answered; it says the sender is still there. A follower answers
/// every `log` frame with one, which is how the launcher tells a follower
/// that is quiet from one that is gone.
pub const HEARTBEAT: &[u8] = &[0, 0, 0, 0];
/// Payloads always run in the launcher's own state: the worker that serves
/// RPC only looks like the launcher.
pub const PAYLOAD_TARGET: Target = Target::Main;
/// A reply longer than this is not a reply; the server caps them at 1 MiB.
const MAX_REPLY: usize = 8 * 1024 * 1024;

/// What an application error code means. Spec codes carry their own message.
pub fn app_error_name(code: i64) -> Option<&'static str> {
    Some(match code {
        100 => "compile error",
        101 => "runtime error",
        102 => "eval quota exceeded",
        103 => "request too large",
        104 => "unserializable result",
        _ => return None,
    })
}

/// The server's journal digest of a request: FNV-1a over the first 4096
/// bytes, as the console computes it.
///
/// Two properties of the Lua implementation are reproduced exactly, because
/// the digest is only useful if it matches. Only the hash's LOW byte is
/// xored with each input byte (Lua 5.1 has no bit operations), and the
/// multiply is done in double arithmetic: a Lua number is a double, and
/// `h * 16777619` exceeds 2^53, so integer maths would diverge.
pub fn fnv32a(data: &[u8]) -> String {
    let mut h: u32 = 2_166_136_261;
    for &byte in data.iter().take(4096) {
        let mixed = (h & 0xFFFF_FF00) | u32::from((h & 0xFF) as u8 ^ byte);
        h = (f64::from(mixed) * 16_777_619.0 % 4_294_967_296.0) as u32;
    }
    format!("{:04x}{:04x}", h >> 16, h & 0xFFFF)
}

/// One frame: a four-byte little-endian length, then the payload.
pub fn frame(payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(4 + payload.len());
    out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
    out.extend_from_slice(payload);
    out
}

/// Command-line arguments as a Lua table literal of strings.
pub fn lua_args<S: AsRef<str>>(args: &[S]) -> String {
    let rendered: Vec<String> = args
        .iter()
        .map(|arg| {
            let body = arg
                .as_ref()
                .replace('\\', "\\\\")
                .replace('"', "\\\"")
                .replace('\n', "\\n");
            format!("\"{body}\"")
        })
        .collect();
    format!("{{{}}}", rendered.join(", "))
}

/// Wrap a payload file into a chunk the launcher can evaluate.
///
/// The file becomes a function body rather than a quoted string, so nothing
/// in it needs escaping and a syntax error is reported against its own lines.
pub fn payload_chunk<S: AsRef<str>>(source: &str, args: &[S]) -> String {
    format!(
        "local spec = (function()\n{source}\nend)()\n\
         return require('launcher.payload').invoke(spec, {})\n",
        lua_args(args)
    )
}

/// The chunk that installs `source` as module `name` in a Lua state.
///
/// `package.loaded` is cleared first: `require` answers from it, so staging
/// over a module that was already required would otherwise change nothing.
pub fn stage_chunk(name: &str, source: &str) -> String {
    format!(
        "package.loaded[\"{name}\"] = nil\n\
         package.preload[\"{name}\"] = function(...)\n{source}\nend\n\
         return \"{name}\""
    )
}

/// `text` as a Lua long-bracket literal, which needs no escaping.
///
/// The level is one more than the longest run of `=` after a `]` in the
/// text, so nothing in it can close the literal early. A newline follows the
/// opening bracket because Lua drops the first one there; without it, text
/// that itself starts with a newline would lose it.
pub fn lua_long_string(text: &str) -> String {
    let mut level = 0;
    let bytes = text.as_bytes();
    for (at, _) in bytes.iter().enumerate().filter(|(_, byte)| **byte == b']') {
        let run = bytes[at + 1..]
            .iter()
            .take_while(|byte| **byte == b'=')
            .count();
        level = level.max(run + 1);
    }
    let bar = "=".repeat(level.max(1));
    format!("[{bar}[\n{text}]{bar}]")
}

/// Whether `name` can be staged: dot-separated parts of letters, digits,
/// `_` and `-`. The name is written into a Lua string literal, so anything
/// else is refused rather than escaped.
pub fn is_module_name(name: &str) -> bool {
    !name.is_empty()
        && name.split('.').all(|part| {
            !part.is_empty()
                && part
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
        })
}

/// The modules a directory of Lua files provides, in staging order.
///
/// `root` is the directory's own name and `files` are paths inside it, with
/// `/` between parts. A file is required by its path with dots for slashes,
/// under the directory's name, without `.lua` and without a trailing
/// `init`: `stats.lua` in `fs` is `fs.stats`, and `race/init.lua` is
/// `fs.race`. Files that are not Lua are not modules. Shallower paths come
/// first, so a package's own modules exist before anything deeper that
/// requires them while loading.
///
/// Returns `(module name, path)` pairs.
pub fn module_names<S: AsRef<str>>(root: &str, files: &[S], prefix: &str) -> Vec<(String, String)> {
    let mut lua: Vec<&str> = files
        .iter()
        .map(AsRef::as_ref)
        .filter(|path| path.ends_with(".lua"))
        .collect();
    lua.sort_by_key(|path| (path.split('/').count(), *path));
    lua.into_iter()
        .map(|path| {
            let mut parts: Vec<&str> = vec![root];
            parts.extend(path[..path.len() - 4].split('/'));
            if parts.last() == Some(&"init") {
                parts.pop();
            }
            let name = parts.join(".");
            let name = if prefix.is_empty() {
                name
            } else {
                format!("{prefix}.{name}")
            };
            (name, path.to_string())
        })
        .collect()
}

/// Which Lua state evaluates a chunk. States do not share memory.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Target {
    /// The state serving the connection (the RPC worker).
    Host,
    /// The launcher's own state: its table, the console, the native bridge.
    Main,
    /// The serving worker, named explicitly.
    Worker,
}

impl Target {
    pub fn as_str(self) -> &'static str {
        match self {
            Target::Host => "host",
            Target::Main => "main",
            Target::Worker => "worker",
        }
    }
}

/// Optional parameters of `eval`.
#[derive(Debug, Clone, Default)]
pub struct EvalOptions {
    /// Instruction-count quota; 0 disables it.
    pub quota: Option<u64>,
    pub target: Option<Target>,
    /// Seconds a `main` request may wait for the main thread.
    pub timeout: Option<f64>,
}

impl EvalOptions {
    pub fn target(target: Target) -> Self {
        EvalOptions {
            target: Some(target),
            ..Default::default()
        }
    }

    pub fn with_timeout(mut self, seconds: f64) -> Self {
        self.timeout = Some(seconds);
        self
    }
}

/// The `params` of an `eval` request.
pub fn eval_params(chunk: &str, options: &EvalOptions) -> Value {
    let mut params = Map::new();
    params.insert("chunk".into(), json!(chunk));
    if let Some(quota) = options.quota {
        params.insert("quota".into(), json!(quota));
    }
    if let Some(target) = options.target {
        params.insert("target".into(), json!(target.as_str()));
    }
    if let Some(timeout) = options.timeout {
        params.insert("timeout".into(), json!(timeout));
    }
    Value::Object(params)
}

/// A call whose transport died before its reply arrived.
#[derive(Debug, Clone, PartialEq)]
pub struct PendingRequest {
    pub id: u64,
    pub method: String,
    pub params: Option<Value>,
    /// What the server's journal files this request under.
    pub digest: String,
}

#[derive(Debug)]
pub enum Error {
    /// A JSON-RPC error response: the request arrived and was refused or failed.
    Rpc {
        code: i64,
        message: String,
        data: Option<Value>,
    },
    /// A connection-level failure. The request was NOT confirmed delivered,
    /// and must not be sent again: see [`Client::settle`].
    Transport {
        message: String,
        request: Option<PendingRequest>,
    },
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Rpc { code, message, .. } => match app_error_name(*code) {
                Some(name) => write!(f, "rpc error {code} ({name}): {message}"),
                None => write!(f, "rpc error {code}: {message}"),
            },
            Error::Transport { message, .. } => f.write_str(message),
        }
    }
}

impl std::error::Error for Error {}

pub type Result<T> = std::result::Result<T, Error>;

fn transport(message: impl Into<String>) -> Error {
    Error::Transport {
        message: message.into(),
        request: None,
    }
}

/// A TCP connection to the console, with the timeout on both directions.
fn open(host: &str, port: u16, timeout: Duration) -> Result<TcpStream> {
    let label = format!("connect {host}:{port}");
    let addresses = (host, port)
        .to_socket_addrs()
        .map_err(|e| transport(format!("{label}: {e}")))?;
    let mut last = None;
    for address in addresses {
        let ready = TcpStream::connect_timeout(&address, timeout).and_then(|stream| {
            stream.set_read_timeout(Some(timeout))?;
            stream.set_write_timeout(Some(timeout))?;
            stream.set_nodelay(true)?;
            Ok(stream)
        });
        match ready {
            Ok(stream) => return Ok(stream),
            Err(e) => last = Some(e),
        }
    }
    Err(transport(match last {
        Some(e) => format!("{label}: {e}"),
        None => format!("{label}: no address"),
    }))
}

/// What the journal knows about a request that lost its transport.
#[derive(Debug, Clone, PartialEq)]
pub struct JournalOutcome {
    /// `done`, `running`, or `absent` when the request never arrived.
    pub state: String,
    /// The reply, when the journal's head captured it whole.
    pub reply: Option<Value>,
    pub entry: Value,
}

/// How long one completed request took on the console, by its own clock.
#[derive(Debug, Clone, PartialEq)]
pub struct Timing {
    pub seq: u64,
    pub method: String,
    pub duration: f64,
}

/// One answer about the log: the lines themselves, and where they sit in
/// the launcher's one numbering of them.
///
/// The numbers are the whole point. "Nothing new" and "I missed some" look
/// alike in a stream of bare text, so every batch says which line it starts
/// at: a reader whose own position is lower than `first` lost the lines in
/// between, and knows exactly how many.
#[derive(Debug, Clone, PartialEq)]
pub struct LogBatch {
    /// The number of the first line in this batch; with none, where the
    /// next one will be.
    pub first: u64,
    /// The number of the newest line the launcher has.
    pub last: u64,
    /// How many lines the launcher is holding for a reader that joins.
    pub held: u64,
    pub lines: Vec<String>,
    /// Set on the last batch of a subscription the launcher ended itself,
    /// with its reason. The connection is closed after it.
    pub end: Option<String>,
    /// In the answer to a subscription: the longest the launcher will leave
    /// this follower in silence, in seconds. Longer than about twice that
    /// with nothing arriving means the console is gone.
    pub keepalive: Option<f64>,
}

impl LogBatch {
    fn read(value: &Value) -> Result<LogBatch> {
        let number = |key: &str| value.get(key).and_then(Value::as_u64);
        let lines = match value.get("lines") {
            Some(Value::Array(lines)) => lines
                .iter()
                .filter_map(|line| line.as_str().map(str::to_string))
                .collect(),
            _ => return Err(transport(format!("not a log batch: {value}"))),
        };
        match (number("first"), number("last")) {
            (Some(first), Some(last)) => Ok(LogBatch {
                first,
                last,
                held: number("held").unwrap_or(0),
                lines,
                end: value.get("end").and_then(Value::as_str).map(str::to_string),
                keepalive: value.get("keepalive").and_then(Value::as_f64),
            }),
            _ => Err(transport(format!("not a log batch: {value}"))),
        }
    }

    /// How many lines were lost between `after` and this batch. A reader
    /// that has read nothing yet has lost nothing.
    pub fn missed(&self, after: u64) -> u64 {
        if after == 0 {
            return 0;
        }
        self.first.saturating_sub(after + 1)
    }
}

pub struct Client {
    host: String,
    port: u16,
    timeout: Duration,
    stream: Option<TcpStream>,
    next_id: u64,
    /// Frames the launcher sent of its own accord - log lines - that arrived
    /// while a reply was being waited for. A subscribed connection carries
    /// both, so a call must put these aside rather than mistake one for its
    /// answer.
    notices: VecDeque<Value>,
}

impl Client {
    pub fn new(host: impl Into<String>, port: u16, timeout: Duration) -> Self {
        Client {
            host: host.into(),
            port,
            timeout,
            stream: None,
            next_id: 1,
            notices: VecDeque::new(),
        }
    }

    /// Open the connection and send the opener. A no-op when already open.
    pub fn connect(&mut self) -> Result<()> {
        if self.stream.is_some() {
            return Ok(());
        }
        let mut stream = open(&self.host, self.port, self.timeout)?;
        stream
            .write_all(OPENER)
            .map_err(|e| transport(format!("connect {}:{}: {e}", self.host, self.port)))?;
        self.stream = Some(stream);
        Ok(())
    }

    pub fn close(&mut self) {
        self.stream = None;
        self.notices.clear();
    }

    /// Read one frame, whatever it is.
    fn read_frame(&mut self) -> std::io::Result<Value> {
        let stream = self.stream.as_mut().expect("connect() ran");
        let mut length = [0u8; 4];
        stream.read_exact(&mut length)?;
        let length = u32::from_le_bytes(length) as usize;
        if length > MAX_REPLY {
            return Err(std::io::Error::other(format!(
                "implausible reply length {length}"
            )));
        }
        let mut body = vec![0u8; length];
        stream.read_exact(&mut body)?;
        serde_json::from_str(&String::from_utf8_lossy(&body))
            .map_err(|e| std::io::Error::other(format!("reply is not JSON: {e}")))
    }

    /// Answer a frame the launcher sent of its own accord, so it knows this
    /// end is still reading. A heartbeat that cannot be written is not an
    /// error of its own: the connection is broken, and the next read says so.
    fn beat(&mut self) {
        if let Some(stream) = self.stream.as_mut() {
            let _ = stream.write_all(HEARTBEAT);
        }
    }

    /// A frame the launcher sent of its own accord: a method and no id.
    fn is_notice(frame: &Value) -> bool {
        frame.get("method").is_some() && frame.get("id").is_none_or(Value::is_null)
    }

    fn exchange(&mut self, payload: &[u8], want_reply: bool) -> std::io::Result<Option<Value>> {
        let stream = self.stream.as_mut().expect("connect() ran");
        stream.write_all(&frame(payload))?;
        if !want_reply {
            return Ok(None);
        }
        loop {
            let frame = self.read_frame()?;
            // Log lines queued behind the reply, from a subscription this
            // same connection asked for. They are kept, not dropped: the
            // caller gets them from `next_log`.
            if Self::is_notice(&frame) {
                self.beat();
                self.notices.push_back(frame);
                continue;
            }
            return Ok(Some(frame));
        }
    }

    /// One request, one result.
    pub fn call(&mut self, method: &str, params: Option<Value>) -> Result<Value> {
        self.connect()?;
        let id = self.next_id;
        self.next_id += 1;
        let mut request = Map::new();
        request.insert("jsonrpc".into(), json!("2.0"));
        request.insert("id".into(), json!(id));
        request.insert("method".into(), json!(method));
        if let Some(params) = &params {
            request.insert("params".into(), params.clone());
        }
        let payload = Value::Object(request).to_string().into_bytes();
        let pending = PendingRequest {
            id,
            method: method.to_string(),
            params,
            digest: fnv32a(&payload),
        };
        let reply = match self.exchange(&payload, true) {
            Ok(reply) => reply.expect("a reply was asked for"),
            Err(e) => {
                self.close();
                let message = match e.kind() {
                    std::io::ErrorKind::UnexpectedEof => "connection closed by peer".to_string(),
                    // How a read timeout arrives depends on the platform.
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut => {
                        format!("no reply within {:.0} s", self.timeout.as_secs_f64())
                    }
                    _ => e.to_string(),
                };
                return Err(Error::Transport {
                    message,
                    request: Some(pending),
                });
            }
        };
        if reply.get("id").and_then(Value::as_u64) != Some(id) {
            self.close();
            return Err(Error::Transport {
                message: format!(
                    "reply id {} does not match request {id}",
                    reply.get("id").unwrap_or(&Value::Null)
                ),
                request: Some(pending),
            });
        }
        match reply.get("error") {
            Some(error) if !error.is_null() => Err(Error::Rpc {
                code: error.get("code").and_then(Value::as_i64).unwrap_or(-32603),
                message: error
                    .get("message")
                    .and_then(Value::as_str)
                    .unwrap_or("unknown error")
                    .to_string(),
                data: error.get("data").filter(|data| !data.is_null()).cloned(),
            }),
            _ => Ok(reply.get("result").cloned().unwrap_or(Value::Null)),
        }
    }

    pub fn ping(&mut self) -> Result<Value> {
        self.call("ping", None)
    }

    pub fn attest(&mut self) -> Result<Value> {
        self.call("attest", None)
    }

    /// Evaluate a Lua chunk on the console and return what it returned.
    pub fn eval(&mut self, chunk: &str, options: &EvalOptions) -> Result<Value> {
        self.call("eval", Some(eval_params(chunk, options)))
    }

    /// Push and run a payload file. Always in the launcher's own state.
    pub fn payload<S: AsRef<str>>(
        &mut self,
        source: &str,
        args: &[S],
        timeout: Option<f64>,
    ) -> Result<Value> {
        let options = EvalOptions {
            target: Some(PAYLOAD_TARGET),
            timeout,
            quota: None,
        };
        self.eval(&payload_chunk(source, args), &options)
    }

    /// Install a module into one of the launcher's Lua states. It stays
    /// until the title restarts; nothing is written to the save.
    pub fn stage_module(&mut self, name: &str, source: &str, target: Target) -> Result<Value> {
        let options = EvalOptions::target(target).with_timeout(60.0);
        self.eval(&stage_chunk(name, source), &options)
    }

    /// The end of the launcher's log, without following it.
    pub fn tail_logs(&mut self, from: Option<u64>) -> Result<LogBatch> {
        LogBatch::read(&self.call("log.tail", Some(json!({ "from": from })))?)
    }

    /// Follow the log on this connection: what the launcher holds comes back
    /// at once, and every line after it arrives by itself, without being
    /// asked for. Read them with [`Client::next_log`].
    ///
    /// The connection stays usable for ordinary calls, but it has to be
    /// READ: every batch is answered with a heartbeat as it is read, and a
    /// follower the launcher hears nothing from for about twice its
    /// keepalive is told so and closed. `keepalive` asks for a shorter one
    /// than the launcher's default of 25 s (1 to 60 s); the answer says
    /// which applies.
    pub fn subscribe_logs(
        &mut self,
        from: Option<u64>,
        keepalive: Option<f64>,
    ) -> Result<LogBatch> {
        let mut params = Map::new();
        params.insert("from".into(), json!(from));
        if let Some(keepalive) = keepalive {
            params.insert("keepalive".into(), json!(keepalive));
        }
        LogBatch::read(&self.call("log.subscribe", Some(Value::Object(params)))?)
    }

    /// Stop following. The reply says what the subscription had reached.
    pub fn unsubscribe_logs(&mut self) -> Result<Value> {
        self.call("log.unsubscribe", None)
    }

    /// The next batch of log lines the launcher sends, waiting at most
    /// `wait` for one.
    ///
    /// `Ok(None)` means the wait ran out with the launcher silent, which is
    /// not an error: a quiet launcher logs nothing. It does NOT mean the
    /// launcher is alive - the server writes an empty batch every so often
    /// precisely so that a dead peer is found - so a caller that waits
    /// longer than that keepalive and gets nothing has lost the console.
    pub fn next_log(&mut self, wait: Duration) -> Result<Option<LogBatch>> {
        if let Some(notice) = self.notices.pop_front() {
            return LogBatch::read(notice.get("params").unwrap_or(&Value::Null)).map(Some);
        }
        self.connect()?;
        let stream = self.stream.as_ref().expect("connect() ran");
        // Wait for the first byte without taking it. Timing out here loses
        // nothing; timing out part-way through a frame would leave the rest
        // of it to be read as the start of the next one.
        let restore = stream.read_timeout().ok().flatten();
        stream
            .set_read_timeout(Some(wait))
            .map_err(|e| transport(format!("set read timeout: {e}")))?;
        let waited = stream.peek(&mut [0u8; 1]);
        let _ = stream.set_read_timeout(restore);
        match waited {
            Ok(_) => {}
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                return Ok(None)
            }
            Err(e) => {
                self.close();
                return Err(transport(e.to_string()));
            }
        }
        let frame = self.read_frame();
        match frame {
            Ok(frame) if Self::is_notice(&frame) => {
                self.beat();
                LogBatch::read(frame.get("params").unwrap_or(&Value::Null)).map(Some)
            }
            Ok(frame) => {
                // A reply with nobody waiting for it: the connection's
                // framing is no longer understood, so it is not reused.
                self.close();
                Err(transport(format!(
                    "unexpected reply while following: {frame}"
                )))
            }
            Err(e) => {
                self.close();
                Err(transport(match e.kind() {
                    std::io::ErrorKind::UnexpectedEof => "connection closed by peer".to_string(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut => {
                        "timed out in the middle of a frame".to_string()
                    }
                    _ => e.to_string(),
                }))
            }
        }
    }

    /// The server's ring of recent requests after `after_seq`.
    pub fn journal(&mut self, after_seq: u64) -> Result<Vec<Value>> {
        let entries = self.call("journal", Some(json!({ "after_seq": after_seq })))?;
        match entries {
            Value::Array(entries) => Ok(entries),
            other => Err(transport(format!("journal is not a list: {other}"))),
        }
    }

    /// Console-side durations of completed requests after `after_seq`.
    ///
    /// A round trip timed from here includes the network and the console's
    /// scheduler, which over Wi-Fi is most of it. The server stamps each
    /// request when it starts and when its reply is framed, by its own
    /// clock, so this is what the work actually cost.
    pub fn timings(&mut self, after_seq: u64) -> Result<Vec<Timing>> {
        Ok(self
            .journal(after_seq)?
            .iter()
            .filter_map(|entry| {
                Some(Timing {
                    seq: entry.get("seq")?.as_u64()?,
                    method: entry.get("method")?.as_str()?.to_string(),
                    duration: entry.get("t1")?.as_f64()? - entry.get("t0")?.as_f64()?,
                })
            })
            .collect())
    }

    /// Call, then report what that exact request cost on the console.
    /// The duration is `None` when the journal no longer holds the entry.
    pub fn timed(&mut self, method: &str, params: Option<Value>) -> Result<(Value, Option<f64>)> {
        let before = self.ping()?.get("seq").and_then(Value::as_u64).unwrap_or(0);
        let result = self.call(method, params)?;
        let duration = self
            .timings(before)?
            .into_iter()
            .find(|timing| timing.method == method && timing.seq > before)
            .map(|timing| timing.duration);
        Ok((result, duration))
    }

    /// Resolve a lost request through the journal. Never resends.
    pub fn settle(&mut self, pending: &PendingRequest) -> Result<JournalOutcome> {
        for entry in self.journal(0)? {
            if entry.get("digest").and_then(Value::as_str) != Some(pending.digest.as_str()) {
                continue;
            }
            let reply = entry
                .get("head")
                .and_then(Value::as_str)
                .filter(|head| head.starts_with('{'))
                .and_then(|head| serde_json::from_str(head).ok());
            return Ok(JournalOutcome {
                state: entry
                    .get("state")
                    .and_then(Value::as_str)
                    .unwrap_or("?")
                    .to_string(),
                reply,
                entry,
            });
        }
        Ok(JournalOutcome {
            state: "absent".into(),
            reply: None,
            entry: Value::Null,
        })
    }
}

// ------------------------------------------------------------------ legacy
//
// Releases v1.0.0 and v1.1.0 speak an earlier protocol. A connection carries
// ONE Lua chunk: the client sends it and closes its sending side, the
// launcher evaluates it in its main state, and answers in text - whatever
// the chunk printed, then "-> " and tostring() of its result, or "error: "
// and the message. There are no methods, no targets and no journal.

/// The most a legacy launcher reads of one request.
pub const LEGACY_MAX_REQUEST: usize = 32768;
/// What a probe connection sends: a chunk a legacy launcher answers, and a
/// first ten bytes that a JSON-RPC launcher answers with its own name.
const PROBE: &str = "return \"loverce\"";

/// Which protocol the launcher at an address speaks.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Protocol {
    /// JSONRPC/1: persistent, framed, with methods (`docs/rpc-protocol.md`).
    JsonRpc,
    /// The text protocol of releases v1.0.0 and v1.1.0.
    Legacy,
}

/// A legacy launcher's answer to one chunk.
#[derive(Debug, Clone, PartialEq)]
pub struct LegacyReply {
    /// What the chunk printed, without a trailing newline.
    pub output: String,
    /// tostring() of what the chunk returned.
    pub result: String,
}

/// Read a legacy launcher's reply text.
pub fn parse_legacy_reply(text: &str) -> Result<LegacyReply> {
    let rpc = |code: i64, message: &str| Error::Rpc {
        code,
        message: message.to_string(),
        data: None,
    };
    let body = text.strip_suffix('\n').unwrap_or(text);
    if let Some(message) = body.strip_prefix("compile error: ") {
        return Err(rpc(100, message));
    }
    match body {
        "request too large" => return Err(rpc(103, body)),
        "reply too large" | "invalid reply" => return Err(rpc(104, body)),
        "internal evaluation error" => return Err(rpc(-32603, body)),
        _ => {}
    }
    // The result is the last thing in the reply. With nothing printed it is
    // the whole reply, however many lines the result itself has; otherwise
    // it starts at the last line that opens with a marker.
    let marker = |at: usize| body[at..].starts_with("-> ") || body[at..].starts_with("error: ");
    let start = if marker(0) {
        0
    } else {
        body.match_indices('\n')
            .map(|(index, _)| index + 1)
            .rfind(|&at| marker(at))
            .ok_or_else(|| {
                transport(format!(
                    "unrecognised reply: {}",
                    body.chars().take(80).collect::<String>()
                ))
            })?
    };
    let output = body[..start]
        .strip_suffix('\n')
        .unwrap_or(&body[..start])
        .to_string();
    match body[start..].strip_prefix("-> ") {
        Some(result) => Ok(LegacyReply {
            output,
            result: result.to_string(),
        }),
        None => Err(Error::Rpc {
            code: 101,
            message: body[start + "error: ".len()..].to_string(),
            data: if output.is_empty() {
                None
            } else {
                Some(json!({ "output": output }))
            },
        }),
    }
}

/// Send `bytes` on a fresh connection, close the sending side, and read
/// everything that comes back.
fn one_shot(host: &str, port: u16, timeout: Duration, bytes: &[u8]) -> Result<String> {
    let mut stream = open(host, port, timeout)?;
    let mut reply = Vec::new();
    let read = stream
        .write_all(bytes)
        .and_then(|()| stream.shutdown(std::net::Shutdown::Write))
        .and_then(|()| stream.read_to_end(&mut reply).map(|_| ()));
    // A server that closes without draining what it was sent resets the
    // connection; whatever it had already answered still counts.
    match read {
        Err(e) if reply.is_empty() => Err(transport(e.to_string())),
        _ => Ok(String::from_utf8_lossy(&reply).into_owned()),
    }
}

/// Find out which protocol the launcher speaks, without guessing from
/// timing: a JSON-RPC launcher answers anything that is not its opener with
/// one line naming itself, and a legacy launcher evaluates the probe.
pub fn detect(host: &str, port: u16, timeout: Duration) -> Result<Protocol> {
    let reply = one_shot(host, port, timeout, PROBE.as_bytes())?;
    if reply.starts_with("JSONRPC/1") {
        return Ok(Protocol::JsonRpc);
    }
    match parse_legacy_reply(&reply) {
        Ok(LegacyReply { result, .. }) if result == "loverce" => Ok(Protocol::Legacy),
        _ => Err(transport(format!(
            "{host}:{port} is not a launcher: it answered {:?}",
            reply.chars().take(60).collect::<String>()
        ))),
    }
}

/// Evaluate one chunk on a legacy launcher. It runs in the main state.
pub fn legacy_eval(host: &str, port: u16, timeout: Duration, chunk: &str) -> Result<LegacyReply> {
    if chunk.len() > LEGACY_MAX_REQUEST {
        return Err(Error::Rpc {
            code: 103,
            message: format!(
                "request too large: {} bytes, and this launcher reads {LEGACY_MAX_REQUEST}",
                chunk.len()
            ),
            data: None,
        });
    }
    parse_legacy_reply(&one_shot(host, port, timeout, chunk.as_bytes())?)
}

/// A launcher, whichever protocol it speaks, as far as both can do the same
/// thing: run a chunk in the launcher's main state and get text back.
///
/// This is for updating a console, which is the one job that has to work
/// against a release from before the current protocol. Everything else
/// uses [`Client`] and assumes the current one.
pub enum Session {
    JsonRpc(Client),
    Legacy {
        host: String,
        port: u16,
        timeout: Duration,
    },
}

impl Session {
    /// Find out what is listening and open a session with it.
    pub fn open(host: &str, port: u16, timeout: Duration) -> Result<Session> {
        Ok(match detect(host, port, timeout)? {
            Protocol::JsonRpc => Session::JsonRpc(Client::new(host, port, timeout)),
            Protocol::Legacy => Session::Legacy {
                host: host.to_string(),
                port,
                timeout,
            },
        })
    }

    pub fn protocol(&self) -> Protocol {
        match self {
            Session::JsonRpc(_) => Protocol::JsonRpc,
            Session::Legacy { .. } => Protocol::Legacy,
        }
    }

    /// The most bytes one chunk may be.
    pub fn max_chunk(&self) -> usize {
        match self {
            Session::JsonRpc(_) => 512 * 1024,
            Session::Legacy { .. } => LEGACY_MAX_REQUEST,
        }
    }

    /// Run a chunk in the launcher's main state. What it returns comes back
    /// as text: a string as it is, anything else as the launcher prints it.
    pub fn eval_main(&mut self, chunk: &str) -> Result<String> {
        match self {
            Session::JsonRpc(client) => {
                let options = EvalOptions::target(Target::Main).with_timeout(20.0);
                Ok(match client.eval(chunk, &options)? {
                    Value::String(text) => text,
                    other => other.to_string(),
                })
            }
            Session::Legacy {
                host,
                port,
                timeout,
            } => Ok(legacy_eval(host, *port, *timeout, chunk)?.result),
        }
    }
}

#[cfg(test)]
mod tests;
