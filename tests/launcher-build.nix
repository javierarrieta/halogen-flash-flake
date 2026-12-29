let
  pkgs = import <nixpkgs> { system = "x86_64-linux"; };
  stub = pkgs.writeShellScriptBin "podman" ''
    printf '%s\n' "$*" >> "$PODMAN_LOG"
  '';
in import ../launcher.nix { inherit pkgs; podman = stub; }
