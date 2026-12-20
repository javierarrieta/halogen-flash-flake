# Render the generated image-pull shell script as plain text so the
# non-fatal-switch test can execute it against stubbed podman binaries.
{
  image ? "ghcr.io/example/halogen-flash-server:1.0.0@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  metricsDir ? "",
  user ? "root",
  mode ? "all",
}:
let
  mod = import ../nixos/module.nix;
  ev = import (toString <nixpkgs> + "/nixos/lib/eval-config.nix") {
    system = "x86_64-linux";
    modules = [
      mod
      {
        nixpkgs.overlays = [
          (_final: _prev: { writeShellScript = _name: text: text; })
        ];
        services.halogenFlash = {
          enable = true;
          pull.enable = true;
          inherit user mode;
          modelsBaseDir = "/var/lib/halogen/models";
          metricsTextfileDir = metricsDir;
          inherit image;
        };
        users.users.ollama.uid = 27002;
      }
    ];
  };
in
ev.config.systemd.services.halogen-flash-pull.serviceConfig.ExecStart
