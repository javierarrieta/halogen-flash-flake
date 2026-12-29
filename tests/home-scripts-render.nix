# Render the actual Home Manager weights/pull scripts as plain text so the
# execution test can run them against temporary trees and stubbed binaries.
{
  script ? "weights",
  base ? "/tmp/halogen-flash-models",
  homeDirectory ? "/tmp/halogen-flash-home",
  metricsDir ? "",
  unit ? false,
}:
let
  # Nix resolves path literals relative to this file, so ../. is the flake root.
  nixpkgsPath = builtins.getEnv "HALOGEN_NIXPKGS_PATH";
  hmPath = builtins.getEnv "HALOGEN_HOME_MANAGER_PATH";
  self =
    if nixpkgsPath == "" || hmPath == "" then builtins.getFlake (toString ../.) else null;
  pkgs = import (if nixpkgsPath == "" then self.inputs.nixpkgs else nixpkgsPath) {
    system = "x86_64-linux";
    overlays = [
      (_final: _prev: { writeShellScript = _name: text: text; })
    ];
  };
  hm =
    if hmPath == "" then
      self.inputs.home-manager
    else
      { lib = import (hmPath + "/lib") { inherit (pkgs) lib; }; };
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

  serviceName =
    if script == "weights" then
      "halogen-flash-weights"
    else if script == "pull" then
      "halogen-flash-pull"
    else
      throw "unknown Home Manager script: ${script}";
  service = c.systemd.user.services.${serviceName};

  # Home Manager normalizes ExecStart to a list. The module supplies one script
  # for each service; joining also keeps this renderer usable if Home Manager
  # represents the same command as multiple list entries.
  serviceScript =
    let
      execStart = service.Service.ExecStart;
    in
    if builtins.isList execStart then builtins.concatStringsSep "\n" execStart else execStart;
in
if unit then {
  Environment = service.Service.Environment;
  inherit (service.Service) ExecStart;
} else
  serviceScript
