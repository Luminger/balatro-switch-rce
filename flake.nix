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
      # CommonServer has no SmObjectFactory. Upstream's extra condition
      # retains closed acc:u0 sessions in its wait set, so a second benign
      # account request blocks indefinitely. Patch ONLY the emulator source;
      # no emulator or title binaries are stored in this repository.
      sessionFixedRyubing = pkgs: pkgs.ryubing.overrideAttrs (old: {
        patches = (old.patches or []) ++ [ ./build/ryubing-closed-session.patch ];
      });
      # The command-line client. Its tests read the protocol vectors both
      # clients are held to, and it compiles in the launcher modules it
      # loads onto a console, so both travel with the source.
      loverce = pkgs: pkgs.rustPlatform.buildRustPackage {
        pname = "loverce";
        version = "0.1.0";
        src = pkgs.lib.fileset.toSource {
          root = ./.;
          fileset = pkgs.lib.fileset.unions [
            ./src/rust ./src/lua/launcher ./test/protocol_vectors.json
          ];
        };
        cargoRoot = "src/rust";
        buildAndTestSubdir = "src/rust";
        cargoLock.lockFile = ./src/rust/Cargo.lock;
      };
    in
    {
      packages = forAllSystems (pkgs: {
        loverce = loverce pkgs;
      } // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
          ryubing-session-fixed = sessionFixedRyubing pkgs;
        });
      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShellNoCC {
          packages = [
            # Build driver, metadata encoder and RPC client (stdlib only),
            # Pillow checks reviewed emulator screenshots. Unicorn replays
            # byte-built native frames against private exact SDK dumps;
            # rp++ (native C++) does the gadget census, not Python.
            (pkgs.python3.withPackages (ps: [ ps.pillow ps.unicorn ]))
            # Lua syntax checks, offline test harness and the fingerprint.lua
            # fingerprint cross-check.
            pkgs.luajit
            # Type check over the shipped launcher sources
            # (build/check_typed_lua.sh). The annotations are comments to
            # the console's LuaJIT 5.1; nothing here is shipped.
            pkgs.lua-language-server
            pkgs.jq
          ];
        };
        # The command-line client (src/rust). Separate from the build shell,
        # which needs no compiler: building a save archive is Python and Lua.
        rust = pkgs.mkShell {
          packages = [ pkgs.cargo pkgs.rustc pkgs.clippy pkgs.rustfmt ];
        };
        # Emulator tests are opt-in: the normal build shell remains light.
        # Only the emulator binary and generic host tools are supplied here.
        # Title images, keys, firmware and provisioned profiles are never
        # fetched or included in this flake.
      } // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        emulator = pkgs.mkShellNoCC {
          inputsFrom = [ self.devShells.${pkgs.stdenv.hostPlatform.system}.default ];
          # loverce is here so every emulator run also exercises it.
          packages = [ (sessionFixedRyubing pkgs) (loverce pkgs) pkgs.xorg-server
                       pkgs.xauth pkgs.iproute2 pkgs.xdotool ];
        };
      });
    };
}
