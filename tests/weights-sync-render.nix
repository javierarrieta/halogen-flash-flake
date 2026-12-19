# Render the generated weights-sync shell script for a profile/base/revision so
# the guard test can execute it against temp trees with stubbed hf/systemctl.
{
  profile ? "qwen38-flash-next",
  base,
  revision ? "revtest",
}:
let
  mod = import ../nixos/module.nix;
  builtInProfiles = builtins.fromJSON (builtins.readFile ../nixos/profiles.json);
  extraProfiles =
    if builtins.hasAttr profile builtInProfiles then
      { }
    else
      {
        ${profile} = {
          repo = "fixture/repo";
          revision = revision;
        };
      };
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
          modelProfile = profile;
          modelsBaseDir = base;
          download = {
            enable = true;
            inherit revision;
          };
          metricsTextfileDir = "";
          profiles = extraProfiles;
        };
      }
    ];
  };
in
ev.config.systemd.services.halogen-flash-weights.serviceConfig.ExecStart
