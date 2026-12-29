{ pkgs, self }:
let
  runTest = name: scripts: extraEnv:
    pkgs.runCommand "halogen-flash-${name}-check" ({
      nativeBuildInputs = with pkgs; [
        bash
        coreutils
        diffutils
        gnugrep
        gnused
        jq
        nix
        python3
      ];
      NIX_PATH = "nixpkgs=${pkgs.path}";
      # Nested nix commands need flakes and must not try to build their own
      # derivations inside this check's sandbox.
      NIX_CONFIG = "experimental-features = nix-command flakes\nsandbox = false";
      # Keep the locked inputs available to the tests' impure getFlake calls.
      FLAKE_INPUT_PATHS = "${self.inputs.nixpkgs.outPath} ${self.inputs.home-manager.outPath}";
      HALOGEN_NIXPKGS_PATH = "${self.inputs.nixpkgs.outPath}";
      HALOGEN_HOME_MANAGER_PATH = "${self.inputs.home-manager.outPath}";
      # Force the module aliases at evaluation time; nested nix in the sandbox
      # cannot fetch flake inputs from the network.
      HALOGEN_FLAKE_ALIASES_PRECHECKED = builtins.seq self.homeModules.default (
        builtins.seq self.homeModules.halogenFlash (
          builtins.seq self.nixosModules.default (builtins.seq self.nixosModules.halogenFlash "1")
        )
      );
    } // extraEnv) ''
      set -euo pipefail
      export NIX_PATH NIX_CONFIG

      work="$(mktemp -d)"
      trap 'chmod -R u+w "$work" 2>/dev/null || true; rm -rf "$work" 2>/dev/null || true' EXIT
      export HOME="$work/home"
      mkdir -p "$HOME" "$work/tools"

      # The Home Manager script test rewrites store binary paths to the paths
      # returned by command -v. Use temporary symlinks for these two tools so
      # that rewrite does not leave the original store paths behind.
      for tool in grep timeout; do
        ln -s "$(command -v "$tool")" "$work/tools/$tool"
      done
      export PATH="$work/tools:$PATH"

      for script in ${builtins.concatStringsSep " " (map (script: "${self}/tests/${script}") scripts)}; do
        printf 'Running %s\n' "$script"
        bash "$script"
      done

      touch "$out"
    '';
  # Build the stub-podman launcher outside the sandboxed check so the test
  # never runs a nested `nix build`.
  launcherStub = import ../launcher.nix {
    inherit pkgs;
    podman = pkgs.writeShellScriptBin "podman" ''
      printf '%s\n' "$*" >> "$PODMAN_LOG"
    '';
  };
in
{
  shared = runTest "shared" [ "test-shared-profiles.sh" "test-container-contract.sh" ] { };
  launcher = runTest "launcher" [ "test-launcher.sh" ] {
    HALOGEN_LAUNCHER_BIN = "${launcherStub}/bin/halogen-flash-server";
  };
  home-module = runTest "home-module" [ "test-home-module.sh" ] { };
  home-scripts = runTest "home-scripts" [ "test-home-scripts.sh" ] { };
  flake-outputs = runTest "flake-outputs" [ "test-flake-outputs.sh" ] { };
}
