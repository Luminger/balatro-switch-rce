{
  description = "love2d-switch-rce: build environment for the LÖVE savedata launcher";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
  };

  outputs = { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forAllSystems = f:
        nixpkgs.lib.genAttrs systems
          (system: f nixpkgs.legacyPackages.${system});
    in
    {
      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShellNoCC {
          packages = [
            # Build driver, metadata encoder and RPC client (stdlib only),
            # plus Pillow for the screenshot renderer (tools/screenshot.py).
            (pkgs.python3.withPackages (ps: [ ps.pillow ]))
            # Lua syntax checks, offline test harness and the fingerprint.lua
            # fingerprint cross-check.
            pkgs.luajit
            # Type check over the shipped launcher sources
            # (tools/check_typed_lua.sh). The annotations are comments to
            # the console's LuaJIT 5.1; nothing here is shipped.
            pkgs.lua-language-server
            pkgs.jq
          ];
        };
      });
    };
}
