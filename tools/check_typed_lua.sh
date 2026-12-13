#!/usr/bin/env bash
# Host-only LuaLS type check over the SHIPPED launcher tree plus the
# pushable payloads. Annotations are comments to the console's LuaJIT 5.1
# runtime; neither this checker nor the type stubs are sent to a console.
#
# The whole tree is checked, not a hand-picked subset, so a module cannot
# quietly fall out of coverage. Diagnostics are limited to the ones that
# catch real mistakes (see .luarc.json): wrong argument and return types,
# undefined fields, and field injection into typed structures.
#
# The checker is also verified against a known-bad fixture. Without that, a
# broken config or a missing stub reports a green run over code it never
# actually understood.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/log"

cp "$ROOT/.luarc.json" "$TMP/.luarc.json"
cp -r "$ROOT/types" "$TMP/types"
cp -r "$ROOT/src/lua/launcher" "$TMP/launcher"
cp "$ROOT/src/lua/conf.lua" "$ROOT/src/lua/main.lua" "$ROOT/src/lua/probe.lua" "$TMP/"
mkdir -p "$TMP/payloads"
cp "$ROOT"/payloads/*.lua "$TMP/payloads/"

if command -v lua-language-server >/dev/null 2>&1; then
  checker=(lua-language-server)
else
  # Uses the local Nix store; contacts neither a console nor Nintendo.
  checker=(nix shell nixpkgs#lua-language-server --command lua-language-server)
fi

check() {
  rm -f "$TMP/log/check.json"
  "${checker[@]}" --check="$TMP" --checklevel=Error --check_format=json \
    --check_out_path="$TMP/log/check.json" --logpath="$TMP/log" \
    --configpath="$TMP/.luarc.json" >"$TMP/output" 2>&1 || true
  if [[ ! -f "$TMP/log/check.json" ]]; then
    echo 'LuaLS did not write diagnostics:' >&2
    tail -20 "$TMP/output" >&2
    exit 1
  fi
}

check
if ! jq -e '[.[][]] | length == 0' "$TMP/log/check.json" >/dev/null; then
  echo 'Launcher sources have LuaLS errors:' >&2
  jq -r 'to_entries[] | .key as $file | .value[] |
    "\($file):\(.range.start.line + 1): \(.code): \(.message)"' \
    "$TMP/log/check.json" >&2
  exit 1
fi

# Negative control: the checker must still fail on the mistakes it exists to
# catch. A green run over a tree whose stubs stopped loading looks identical
# to a green run over correct code, so prove the difference every time.
cp "$ROOT/test/typed/invalid_launcher.lua" "$TMP/invalid_launcher.lua"
check
# Counted by the codes the control actually plants, INCLUDING arity: a
# counter with a hand-written list of codes silently ignores any mistake the
# list predates, which is how a planted missing-parameter case read as a
# control that had not fired.
fired=$(jq '[.[][] | select(.code == "param-type-mismatch"
                            or .code == "undefined-field"
                            or .code == "assign-type-mismatch"
                            or .code == "missing-parameter"
                            or .code == "redundant-parameter")] | length' \
  "$TMP/log/check.json")
if [[ "${fired:-0}" -lt 4 ]]; then
  echo "LuaLS missed the negative control (fired=${fired:-0}, expected >= 4):" >&2
  tail -20 "$TMP/output" >&2
  exit 1
fi

printf 'PASS: launcher sources type-check; negative control fired %s diagnostics\n' "$fired"
