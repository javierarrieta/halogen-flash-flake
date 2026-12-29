{ scenario ? "enabled" }:
let
  # Nix resolves path literals relative to this file, so ../. is the flake root.
  nixpkgsPath = builtins.getEnv "HALOGEN_NIXPKGS_PATH";
  hmPath = builtins.getEnv "HALOGEN_HOME_MANAGER_PATH";
  self =
    if nixpkgsPath == "" || hmPath == "" then builtins.getFlake (toString ../.) else null;
  pkgs = import (if nixpkgsPath == "" then self.inputs.nixpkgs else nixpkgsPath) {
    system = "x86_64-linux";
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
      modelsBaseDir = "/home/test/models";
      download.enable = true;
      pull.enable = true;
    };
  };
  scenarios = {
    inherit enabled;
    disabled = { };
    noPull = enabled // {
      services.halogenFlash = enabled.services.halogenFlash // {
        pull.enable = false;
      };
    };
    split = enabled // {
      services.halogenFlash = enabled.services.halogenFlash // {
        mode = "split";
      };
    };
    unversioned = enabled // {
      services.halogenFlash = enabled.services.halogenFlash // {
        download = enabled.services.halogenFlash.download // {
          toVersionedDir = false;
        };
      };
    };
    whitespace = enabled // {
      services.halogenFlash = enabled.services.halogenFlash // {
        modelsBaseDir = "/home/test models/base";
      };
    };
  };

  homeDirectory =
    if scenario == "whitespace" then "/home/test home" else "/home/test";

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
      scenarios.${scenario}
    ];
  };
  c = ev.config;
in
{
  inherit (c.systemd.user) services paths timers;
  enable = c.services.halogenFlash.enable;
  options = builtins.attrNames (ev.options.services.halogenFlash or { });
  intents = builtins.mapAttrs (
    _: file: {
      text = file.text or "";
      force = file.force or false;
    }
  ) (pkgs.lib.filterAttrs
    (name: _: builtins.match "\\.config/halogen-flash/.*" name != null)
    c.home.file
  );
  hostConfig = {
    networking = c ? networking;
    users = c ? users;
    security = c ? security;
    tmpfiles = c ? systemd && c.systemd ? tmpfiles;
  };
}
