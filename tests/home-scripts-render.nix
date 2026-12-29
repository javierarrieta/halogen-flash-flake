# Render the actual Home Manager weights/pull scripts as plain text so the
# execution test can run them against temporary trees and stubbed binaries.
{
  script ? "weights",
  base ? "/tmp/halogen-flash-models",
  homeDirectory ? "/tmp/halogen-flash-home",
  metricsDir ? "",
}:
let
  # Nix resolves path literals relative to this file, so ../. is the flake root.
  self = builtins.getFlake (toString ../.);
  hm = self.inputs.home-manager;
  pkgs = import self.inputs.nixpkgs {
    system = "x86_64-linux";
    overlays = [
      (_final: _prev: { writeShellScript = _name: text: text; })
    ];
  };
  module = import ../home/module.nix;

  enabled = {
    services.halogenFlash = {
      enable = true;
      modelsBaseDir = base;
      download = {
        enable = true;
        # Keep the execution assertion focused on the requested fetch argv.
        exclude = [ ];
      };
      pull.enable = true;
      metricsTextfileDir = metricsDir;
    };
  };

  ev = hm.lib.homeManagerConfiguration {
    inherit pkgs;
    modules = [
      module
      {
        home.username = "test";
        home.homeDirectory = homeDirectory;
        # release-26.05 requires an explicit state version.
        home.stateVersion = "26.05";
      }
      enabled
    ];
  };
  c = ev.config;

  # Home Manager normalizes ExecStart to a list. The module currently supplies
  # one script for each service; joining also keeps this renderer usable if
  # Home Manager represents the same command as multiple list entries.
  serviceScript =
    name:
    let
      execStart = c.systemd.user.services.${name}.Service.ExecStart;
    in
    if builtins.isList execStart then builtins.concatStringsSep "\n" execStart else execStart;
in
if script == "weights" then
  serviceScript "halogen-flash-weights"
else if script == "pull" then
  serviceScript "halogen-flash-pull"
else
  throw "unknown Home Manager script: ${script}"
