# Evaluate one model profile with a host-shaped config (rootless user, pull on,
# enableVision on) and flatten the values the profile is responsible for.
{
  profile,
  modelsDir ? "/opt/llm/models/halogen",
}:
let
  lib = import (toString <nixpkgs> + "/lib");
  mod = import ../nixos/module.nix;
  ev = import (toString <nixpkgs> + "/nixos/lib/eval-config.nix") {
    system = "x86_64-linux";
    modules = [
      mod
      {
        services.halogenFlash = {
          enable = true;
          inherit profile modelsDir;
          pull.enable = true;
          download.enable = true;
          enableVision = true;
        };
      }
    ];
  };
  h = ev.config.services.halogenFlash;
  role = ev.config.systemd.services.halogen-flash.serviceConfig;
  weights = ev.config.systemd.services.halogen-flash-weights.serviceConfig;
  boolToString = b: if b then "true" else "false";
in
''
  REPO=${h.download.repo}
  REVISION=${h.download.revision}
  EXCLUDE=${builtins.concatStringsSep "," h.download.exclude}
  IMAGE=${h.image}
  MOUNTS_QWEN3=${boolToString (lib.hasInfix "${modelsDir}/current:/models:ro" role.ExecStart)}
  MOUNTS_QWEN4=${boolToString (lib.hasInfix "${modelsDir}-qwen4/current:/models:ro" role.ExecStart)}
  KV_POOL=${boolToString (lib.hasInfix "HALOGEN_KV_POOL_POSITIONS=786432" role.ExecStart)}
  CACHE_BRANCHES=${boolToString (lib.hasInfix "HALOGEN_CACHE_BRANCHES=3" role.ExecStart)}
  VISION=${boolToString (lib.hasInfix "HALOGEN_VISION_TOWER=1" role.ExecStart)}
  WEIGHTS_QWEN4=${boolToString (lib.hasInfix "HF_HOME=${modelsDir}-qwen4/.cache" (builtins.concatStringsSep " " weights.Environment))}
''
