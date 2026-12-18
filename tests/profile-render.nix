# Evaluate one model profile with a host-shaped config (pull on, enableVision
# on; optional host overrides) and flatten the values the profile is responsible
# for. Tests select root for most cases and a non-root user for rootless paths.
{
  modelProfile,
  modelsDir ? "/opt/llm/models/halogen",
  download ? { },
  environment ? { },
  user ? "root",
}:
let
  lib = import (toString <nixpkgs> + "/lib");
  mod = import ../nixos/module.nix;
  ev = import (toString <nixpkgs> + "/nixos/lib/eval-config.nix") {
    system = "x86_64-linux";
    modules = [
      mod
      {
        nixpkgs.overlays = [
          # Expose each generated shell script as its text so assertions can
          # inspect the weights sync script body, not just its unit metadata.
          (_final: _prev: { writeShellScript = _name: text: text; })
        ];
        services.halogenFlash = {
          enable = true;
          inherit
            modelProfile
            modelsDir
            environment
            user
            ;
          pull.enable = true;
          download = {
            enable = true;
          }
          // download;
          enableVision = true;
        };
      }
      (lib.mkIf (user != "root") {
        users.users.${user} = {
          isSystemUser = true;
          uid = 1000;
          group = user;
        };
        users.groups.${user} = { };
      })
    ];
  };
  h = ev.config.services.halogenFlash;
  role = ev.config.systemd.services.halogen-flash.serviceConfig;
  weights = ev.config.systemd.services.halogen-flash-weights.serviceConfig;
  exec = role.ExecStart;
  pre = builtins.concatStringsSep " " role.ExecStartPre;
  weightsEnv = builtins.concatStringsSep " " weights.Environment;
  tmpfiles = builtins.concatStringsSep "\n" ev.config.systemd.tmpfiles.rules;
  targetRevision =
    if ev.config.environment.etc ? "halogen-flash/target-revision" then
      ev.config.environment.etc."halogen-flash/target-revision".text
    else
      "";
  boolToString = b: if b then "true" else "false";
in
''
  REPO=${h.download.repo}
  REVISION=${h.download.revision}
  TARGET_REVISION=${lib.removeSuffix "\n" targetRevision}
  EXCLUDE=${builtins.concatStringsSep "," h.download.exclude}
  EXCLUDE_COUNT=${toString (builtins.length h.download.exclude)}
  MOUNTS_QWEN3=${boolToString (lib.hasInfix "${modelsDir}/current:/models:ro" exec)}
  MOUNTS_QWEN4=${boolToString (lib.hasInfix "${modelsDir}-qwen4-35b-a3b-ht4/current:/models:ro" exec)}
  PRECHECK_QWEN3=${boolToString (lib.hasInfix "${modelsDir}/current" pre)}
  PRECHECK_QWEN4=${boolToString (lib.hasInfix "${modelsDir}-qwen4-35b-a3b-ht4/current" pre)}
  KV_POOL=${boolToString (lib.hasInfix "HALOGEN_KV_POOL_POSITIONS=786432" exec)}
  CACHE_BRANCHES=${boolToString (lib.hasInfix "HALOGEN_CACHE_BRANCHES=3" exec)}
  VISION=${boolToString (lib.hasInfix "HALOGEN_VISION_TOWER=1" exec)}
  WEIGHTS_SYNC_QWEN3=${boolToString (lib.hasInfix "modelsDir=${modelsDir}\n" weights.ExecStart)}
  WEIGHTS_SYNC_QWEN4=${boolToString (lib.hasInfix "modelsDir=${modelsDir}-qwen4-35b-a3b-ht4\n" weights.ExecStart)}
  VERSIONS_QWEN3=${boolToString (lib.hasInfix "versionsDir=${modelsDir}/versions\n" weights.ExecStart)}
  VERSIONS_QWEN4=${boolToString (lib.hasInfix "versionsDir=${modelsDir}-qwen4-35b-a3b-ht4/versions\n" weights.ExecStart)}
  CURRENT_LINK_QWEN3=${boolToString (lib.hasInfix "currentLink=${modelsDir}/current\n" weights.ExecStart)}
  CURRENT_LINK_QWEN4=${boolToString (lib.hasInfix "currentLink=${modelsDir}-qwen4-35b-a3b-ht4/current\n" weights.ExecStart)}
  WEIGHTS_QWEN3=${boolToString (lib.hasInfix "HF_HOME=${modelsDir}/.cache" weightsEnv)}
  WEIGHTS_QWEN4=${boolToString (lib.hasInfix "HF_HOME=${modelsDir}-qwen4-35b-a3b-ht4/.cache" weightsEnv)}
  TMPFILES_QWEN3=${boolToString (lib.hasInfix "d ${modelsDir} 0755" tmpfiles)}
  TMPFILES_QWEN4=${boolToString (lib.hasInfix "d ${modelsDir}-qwen4-35b-a3b-ht4 0755" tmpfiles)}
  RUNTIME_DIR=${boolToString (lib.hasInfix "d /run/user/1000 0700 halogen" tmpfiles)}
  EXEC_START=${exec}
''
