//! The console side of `slots` and `install`, and how it gets there.
//!
//! Reading and writing another account's save takes code on the console:
//! the service and account modules, the save writer, and a native-call
//! stack to drive them. A launcher in the field may be too old to have any
//! of it, or have versions that predate a fix. So `loverce` does not ask:
//! it carries those modules itself, compiled in from this repository's
//! launcher sources, and loads them into the running launcher's main state.
//!
//! They are loaded into a private table, not into `package.loaded`: the
//! running launcher keeps every module it has, and the kit's modules see
//! only each other. The kit identifies the title image itself and builds
//! its own native calls, so it needs nothing from the launcher it is
//! visiting beyond what every release has had: evaluating Lua in the main
//! state.

use loverce_proto::{fnv32a, lua_long_string, Session};

use crate::Failure;

/// The kit's modules, each before anything that requires it.
const MODULES: [(&str, &str); 11] = [
    ("launcher.log", LOG_STUB),
    (
        "launcher.bytes",
        include_str!("../../../lua/launcher/bytes.lua"),
    ),
    (
        "launcher.offsets",
        include_str!("../../../lua/launcher/offsets.lua"),
    ),
    (
        "launcher.resolve",
        include_str!("../../../lua/launcher/resolve.lua"),
    ),
    (
        "launcher.jank_ffi",
        include_str!("../../../lua/launcher/jank_ffi.lua"),
    ),
    (
        "launcher.native_call",
        include_str!("../../../lua/launcher/native_call.lua"),
    ),
    (
        "launcher.savedata",
        include_str!("../../../lua/launcher/savedata.lua"),
    ),
    (
        "launcher.filesystem",
        include_str!("../../../lua/launcher/filesystem.lua"),
    ),
    (
        "launcher.service",
        include_str!("../../../lua/launcher/service.lua"),
    ),
    (
        "launcher.accounts",
        include_str!("../../../lua/launcher/accounts.lua"),
    ),
    (
        "launcher.save_install",
        include_str!("../../../lua/launcher/save_install.lua"),
    ),
];

/// What the kit's modules get when they ask for the log: the visit leaves
/// no lines on the console's screen or in its save.
const LOG_STUB: &str = "local function quiet(...) return ... end\n\
return { phase = quiet, stage = quiet, info = quiet, warn = quiet, error = quiet,\n\
         success = quiet, build_id = \"loverce\" }\n";

/// Source bytes per request while loading. Small enough for the oldest
/// protocol, whose requests end at 32 KiB.
const PIECE: usize = 20 * 1024;

/// Creates the kit's table on the console, unless this exact kit is
/// already there from an earlier command in the same title session.
const BOOTSTRAP: &str = r#"
local kit = rawget(_G, "__LOVERCE_KIT")
if kit and kit.version == "@VERSION@" and kit.complete then return "ready" end
kit = { version = "@VERSION@", sources = {}, loaded = {}, parts = {} }
function kit.require(name)
  local source = kit.sources[name]
  if not source then return require(name) end
  local module = kit.loaded[name]
  if module == nil then
    local chunk, why = loadstring(source, "@loverce/" .. name)
    if not chunk then error(why, 0) end
    setfenv(chunk, kit.env)
    module = chunk(name)
    if module == nil then module = true end
    kit.loaded[name] = module
  end
  return module
end
kit.env = setmetatable({ require = kit.require }, { __index = _G, __newindex = _G })
rawset(_G, "__LOVERCE_KIT", kit)
return "empty"
"#;

/// What every chunk that uses the kit starts with: the title image, as the
/// kit itself identified it, and native calls built on that.
const RUNTIME: &str = r#"
local kit = rawget(_G, "__LOVERCE_KIT")
if not (kit and kit.complete and kit.version == "@VERSION@") then
  return "ERR the installer is not loaded in this title session"
end
local ffi = require("ffi")
local runtime = kit.runtime
if not runtime then
  local found, image, why = pcall(kit.require("launcher.resolve").resolve, ffi)
  if not found then return "ERR identifying the title image failed: " .. tostring(image) end
  if not image then return "ERR this title image is not supported: " .. tostring(why) end
  local native_call = kit.require("launcher.native_call")
  local victim = love.graphics.present
  runtime = { image = image, call = {
    declare = function(ret, args, address)
      return native_call.declare(ffi, victim, image, ret, args, address)
    end,
    invoke = function(target, args)
      return native_call.gp_invoke(ffi, victim, image, target, args)
    end,
    victim = victim, raw = ffi } }
  kit.runtime = runtime
end
local image, call = runtime.image, runtime.call
local service = kit.require("launcher.service")
local accounts = kit.require("launcher.accounts")
local install = kit.require("launcher.save_install")
"#;

/// Identifies this exact kit: a digest of everything it loads.
pub fn version() -> String {
    let mut all = String::from(BOOTSTRAP);
    for (name, source) in MODULES {
        all.push_str(name);
        all.push_str(source);
    }
    // The console digest reads only a prefix; fold the whole text down first.
    let folded: Vec<u8> = all
        .as_bytes()
        .chunks(4096)
        .flat_map(|chunk| fnv32a(chunk).into_bytes())
        .collect();
    fnv32a(&folded)
}

/// The start of a chunk that uses the kit.
pub fn runtime() -> String {
    RUNTIME.replace("@VERSION@", &version())
}

/// `source` cut into pieces of at most `limit` bytes, on character boundaries.
fn pieces(source: &str, limit: usize) -> Vec<&str> {
    let mut out = Vec::new();
    let mut rest = source;
    while !rest.is_empty() {
        let mut end = rest.len().min(limit);
        while !rest.is_char_boundary(end) {
            end -= 1;
        }
        out.push(&rest[..end]);
        rest = &rest[end..];
    }
    out
}

/// The chunks that put one module's source on the console, in order. The
/// last one answers with the length it assembled.
fn module_chunks(name: &str, source: &str) -> Vec<String> {
    let mut chunks: Vec<String> = pieces(source, PIECE)
        .into_iter()
        .map(|piece| {
            format!(
                "local kit = rawget(_G, \"__LOVERCE_KIT\")\n\
                 kit.parts[#kit.parts + 1] = {}\nreturn #kit.parts",
                lua_long_string(piece)
            )
        })
        .collect();
    chunks.push(format!(
        "local kit = rawget(_G, \"__LOVERCE_KIT\")\n\
         kit.sources[\"{name}\"] = table.concat(kit.parts)\nkit.parts = {{}}\n\
         return tostring(#kit.sources[\"{name}\"])"
    ));
    chunks
}

/// Make sure this kit is loaded in the launcher's main state.
/// `loaded` is told about each module as it arrives.
pub fn load(session: &mut Session, mut loaded: impl FnMut(&str, usize)) -> Result<(), Failure> {
    let state = session.eval_main(&BOOTSTRAP.replace("@VERSION@", &version()))?;
    if state == "ready" {
        return Ok(());
    }
    for (name, source) in MODULES {
        let mut arrived = String::new();
        for chunk in module_chunks(name, source) {
            arrived = session.eval_main(&chunk)?;
        }
        if arrived != source.len().to_string() {
            return Err(Failure::Refused(format!(
                "{name} did not arrive whole: sent {} bytes, the console has {arrived}",
                source.len()
            )));
        }
        loaded(name, source.len());
    }
    session.eval_main("rawget(_G, \"__LOVERCE_KIT\").complete = true\nreturn \"ready\"")?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_module_the_kit_loads_is_one_of_its_own_or_a_builtin() {
        // A module that required something outside the kit would silently
        // use the visited launcher's copy, whatever version that is.
        let names: Vec<&str> = MODULES.iter().map(|(name, _)| *name).collect();
        for (index, (name, source)) in MODULES.iter().enumerate() {
            for (at, _) in source.match_indices("require(\"launcher.") {
                let rest = &source[at + "require(\"".len()..];
                let wanted = &rest[..rest.find('"').unwrap()];
                let position = names.iter().position(|known| *known == wanted);
                assert!(
                    position.is_some_and(|before| before < index),
                    "{name} requires {wanted}, which the kit does not load before it"
                );
            }
        }
    }

    #[test]
    fn a_module_is_sent_in_pieces_the_oldest_protocol_can_read() {
        let source = MODULES
            .iter()
            .find(|(name, _)| *name == "launcher.native_call")
            .unwrap()
            .1;
        let chunks = module_chunks("launcher.native_call", source);
        assert!(chunks.len() > 2, "a large module takes several requests");
        for chunk in &chunks {
            assert!(
                chunk.len() < loverce_proto::LEGACY_MAX_REQUEST,
                "{} bytes",
                chunk.len()
            );
        }
        assert_eq!(pieces(source, PIECE).concat(), source);
        // Long strings turn CR LF into LF, which would change what arrives.
        for (name, source) in MODULES {
            assert!(!source.contains('\r'), "{name} has a carriage return");
        }
    }

    #[test]
    fn pieces_never_split_a_character() {
        let text = "aä€😀".repeat(50);
        for limit in 1..12 {
            let cut = pieces(&text, limit.max(4));
            assert_eq!(cut.concat(), text);
        }
    }

    #[test]
    fn the_version_names_this_exact_kit() {
        let version = version();
        assert_eq!(version.len(), 8);
        assert!(runtime().contains(&version) && !runtime().contains("@VERSION@"));
    }
}
