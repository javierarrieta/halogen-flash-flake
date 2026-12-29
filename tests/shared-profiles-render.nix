let
  lib = import (toString <nixpkgs> + "/lib");
  profiles = import ../lib/profiles.nix;
  builtInProfiles = builtins.fromJSON (builtins.readFile ../nixos/profiles.json);
  cfg = {
    modelProfile = "qwen4-35b-a3b-ht4";
    profiles = {
      qwen4-35b-a3b-ht4 = { revision = "override-revision"; };
    };
    modelsBaseDir = "/srv/models/";
    environment = { HOST_ENV = "yes"; };
    download = {
      enable = true;
      toVersionedDir = true;
      revision = "";
    };
    mode = "split";
  };
  resolved = profiles.resolve { inherit lib cfg builtInProfiles; };
in
{
  inherit (resolved)
    modelsBaseDir
    modelsDir
    targetRevision
    mountSource
    roleUnitNames
    ;
  repo = resolved.activeProfile.repo;
  revision = resolved.activeProfile.revision;
  environment = resolved.effectiveEnvironment;
  table = profiles.launcherTable { inherit lib builtInProfiles; };
}
