# Evaluate one model profile with a host-shaped config (pull on, enableVision
# on; optional host overrides) and flatten the values the profile is responsible
# for. Tests select root for most cases and a non-root user for rootless paths.
{
  modelProfile,
  modelsBaseDir ? "/var/lib/halogen/models",
  download ? { },
  environment ? { },
  profiles ? { },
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
            environment
            profiles
            user
            ;
          pull.enable = true;
          download = {
            enable = true;
          }
          // download;
          enableVision = true;
        }
        // lib.optionalAttrs (modelsBaseDir != null) { inherit modelsBaseDir; };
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
  normalizedBase =
    if modelsBaseDir == null || modelsBaseDir == "/" then "" else lib.removeSuffix "/" modelsBaseDir;
  effectiveModelsDir = "${normalizedBase}/${modelProfile}";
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
  MODELS_BASE_DIR=${h.modelsBaseDir}
  MODELS_DIR=${effectiveModelsDir}
  REPO=${h.download.repo}
  REVISION=${h.download.revision}
  TARGET_REVISION=${lib.removeSuffix "\n" targetRevision}
  EXCLUDE=${builtins.concatStringsSep "," h.download.exclude}
  EXCLUDE_COUNT=${toString (builtins.length h.download.exclude)}
  MOUNTS_CURRENT=${boolToString (lib.hasInfix "${effectiveModelsDir}/current:/models:ro" exec)}
  PRECHECK_CURRENT=${boolToString (lib.hasInfix "${effectiveModelsDir}/current" pre)}
  MOUNTS_TOKENIZER=${boolToString (lib.hasInfix "${effectiveModelsDir}/current/tokenizer:/tokenizer:ro" exec)}
  WEIGHTS_SYNC_DIR=${boolToString (lib.hasInfix "modelsDir=${effectiveModelsDir}\n" weights.ExecStart)}
  VERSIONS_DIR=${boolToString (lib.hasInfix "versionsDir=${effectiveModelsDir}/versions\n" weights.ExecStart)}
  CURRENT_LINK=${boolToString (lib.hasInfix "currentLink=${effectiveModelsDir}/current\n" weights.ExecStart)}
  WEIGHTS_ENV=${boolToString (lib.hasInfix "HF_HOME=${effectiveModelsDir}/.cache" weightsEnv)}
  TMPFILES_DIR=${boolToString (lib.hasInfix "d ${effectiveModelsDir} 0755" tmpfiles)}
  RUNTIME_DIR=${boolToString (lib.hasInfix "d /run/user/1000 0700 halogen" tmpfiles)}
  HAS_KV_POOL=${boolToString (lib.hasInfix "HALOGEN_KV_POOL_POSITIONS=" exec)}
  HAS_CACHE_BRANCHES=${boolToString (lib.hasInfix "HALOGEN_CACHE_BRANCHES=" exec)}
  VISION=${boolToString (lib.hasInfix "HALOGEN_VISION_TOWER=1" exec)}
  EXEC_START=${exec}
''
