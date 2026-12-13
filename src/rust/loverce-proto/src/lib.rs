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

use std::fmt;
use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

use serde_json::{json, Map, Value};

pub const DEFAULT_PORT: u16 = 9026;
pub const OPENER: &[u8] = b"JSONRPC/1\n";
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

pub struct Client {
    host: String,
    port: u16,
    timeout: Duration,
    stream: Option<TcpStream>,
    next_id: u64,
}

impl Client {
    pub fn new(host: impl Into<String>, port: u16, timeout: Duration) -> Self {
        Client {
            host: host.into(),
            port,
            timeout,
            stream: None,
            next_id: 1,
        }
    }

    /// Open the connection and send the opener. A no-op when already open.
    pub fn connect(&mut self) -> Result<()> {
        if self.stream.is_some() {
            return Ok(());
        }
        let label = format!("connect {}:{}", self.host, self.port);
        let addresses = (self.host.as_str(), self.port)
            .to_socket_addrs()
            .map_err(|e| transport(format!("{label}: {e}")))?;
        let mut last = None;
        for address in addresses {
            match TcpStream::connect_timeout(&address, self.timeout) {
                Ok(mut stream) => {
                    let ready = stream
                        .set_read_timeout(Some(self.timeout))
                        .and_then(|()| stream.set_write_timeout(Some(self.timeout)))
                        .and_then(|()| stream.set_nodelay(true))
                        .and_then(|()| stream.write_all(OPENER));
                    match ready {
                        Ok(()) => {
                            self.stream = Some(stream);
                            return Ok(());
                        }
                        Err(e) => last = Some(e),
                    }
                }
                Err(e) => last = Some(e),
            }
        }
        Err(transport(match last {
            Some(e) => format!("{label}: {e}"),
            None => format!("{label}: no address"),
        }))
    }

    pub fn close(&mut self) {
        self.stream = None;
    }

    fn exchange(&mut self, payload: &[u8], want_reply: bool) -> std::io::Result<Option<Value>> {
        let stream = self.stream.as_mut().expect("connect() ran");
        stream.write_all(&frame(payload))?;
        if !want_reply {
            return Ok(None);
        }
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
            .map(Some)
            .map_err(|e| std::io::Error::other(format!("reply is not JSON: {e}")))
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

#[cfg(test)]
mod tests;
