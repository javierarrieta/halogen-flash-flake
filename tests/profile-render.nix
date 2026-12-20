# Evaluate one model profile with a host-shaped config (pull on, enableVision
# on; optional host overrides) and flatten the values the profile is responsible
# for. Tests select root for most cases and a non-root user for rootless paths.
{
  modelProfile ? "qwen38-flash-next",
  modelsBaseDir ? "/var/lib/halogen/models",
  download ? { },
  environment ? { },
  profiles ? { },
  user ? "root",
}:
let
  lib = import (toString <nixpkgs> + "/lib");
  mod = import ../nixos/module.nix;
  builtInProfiles = builtins.fromJSON (builtins.readFile ../nixos/profiles.json);
  builtInEntry = builtInProfiles.${modelProfile} or null;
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
  weightsService = ev.config.systemd.services.halogen-flash-weights or { };
  weights = weightsService.serviceConfig or { };
  weightsScript = weights.ExecStart or "";
  role = ev.config.systemd.services.halogen-flash.serviceConfig;
  exec = role.ExecStart;
  pre = builtins.concatStringsSep " " role.ExecStartPre;
  weightsEnv = builtins.concatStringsSep " " (weights.Environment or [ ]);
  tmpfiles = builtins.concatStringsSep "\n" ev.config.systemd.tmpfiles.rules;

  scriptLines = lib.splitString "\n" weightsScript;
  scriptValue =
    key:
    builtins.unsafeDiscardStringContext (
      lib.removePrefix "${key}=" (lib.findFirst (line: lib.hasPrefix "${key}=" line) "" scriptLines)
    );
  actualModelsDir =
    let
      fromScript = scriptValue "modelsDir";
    in
    if fromScript != "" then
      fromScript
    else
      "${if h.modelsBaseDir == "/" then "" else h.modelsBaseDir}/${modelProfile}";

  targetIntent =
    if ev.config.environment.etc ? "halogen-flash/target-revision" then
      ev.config.environment.etc."halogen-flash/target-revision".text
    else
      "";
  targetLines = lib.splitString "\n" targetIntent;
  targetValue =
    prefix: lib.removePrefix prefix (lib.findFirst (line: lib.hasPrefix prefix line) "" targetLines);

  # Read assertion booleans without forcing every message: NixOS includes
  # assertions whose message expressions only evaluate when their assertion is
  # false (and are unrelated to this module). Ignore unrelated failures and
  # report only module-prefixed false assertions.
  moduleAssertionsOk =
    !(builtins.any (
      a:
      if a.assertion then
        false
      else
        let
          message = a.message;
        in
        builtins.isString message && lib.hasPrefix "services.halogenFlash" message
    ) ev.config.assertions);

  builtInRepo = if builtInEntry == null then "" else builtInEntry.repo or "";
  builtInRevision = if builtInEntry == null then "" else builtInEntry.revision or "";
  builtInExclude =
    if builtInEntry == null then "" else lib.concatStringsSep "," (builtInEntry.exclude or [ ]);
  builtInExcludeCount =
    if builtInEntry == null then 0 else builtins.length (builtInEntry.exclude or [ ]);

  boolToString = b: if b then "true" else "false";
in
''
  MODELS_BASE_DIR=${h.modelsBaseDir}
  MODELS_DIR=${actualModelsDir}
  REPO=${h.download.repo}
  REVISION=${h.download.revision}
  TARGET_PROFILE=${targetValue "profile="}
  TARGET_REVISION=${targetValue "revision="}
  EXCLUDE=${builtins.concatStringsSep "," h.download.exclude}
  EXCLUDE_COUNT=${toString (builtins.length h.download.exclude)}
  BUILTIN_REPO=${builtInRepo}
  BUILTIN_REVISION=${builtInRevision}
  BUILTIN_EXCLUDE=${builtInExclude}
  BUILTIN_EXCLUDE_COUNT=${toString builtInExcludeCount}
  ASSERTIONS_OK=${boolToString moduleAssertionsOk}
  MOUNTS_CURRENT=${boolToString (lib.hasInfix "${actualModelsDir}/current:/models:ro" exec)}
  PRECHECK_CURRENT=${boolToString (lib.hasInfix "${actualModelsDir}/current" pre)}
  MOUNTS_TOKENIZER=${boolToString (lib.hasInfix "${actualModelsDir}/current/tokenizer:/tokenizer:ro" exec)}
  WEIGHTS_SYNC_DIR=${boolToString (lib.hasInfix "modelsDir=${actualModelsDir}\n" weightsScript)}
  VERSIONS_DIR=${boolToString (lib.hasInfix "versionsDir=${actualModelsDir}/versions\n" weightsScript)}
  CURRENT_LINK=${boolToString (lib.hasInfix "currentLink=${actualModelsDir}/current\n" weightsScript)}
  WEIGHTS_ENV=${boolToString (lib.hasInfix "HF_HOME=${actualModelsDir}/.cache" weightsEnv)}
  TMPFILES_DIR=${boolToString (lib.hasInfix "d ${actualModelsDir} 0755" tmpfiles)}
  RUNTIME_DIR=${boolToString (lib.hasInfix "d /run/user/1000 0700 halogen" tmpfiles)}
  HAS_KV_POOL=${boolToString (lib.hasInfix "HALOGEN_KV_POOL_POSITIONS=" exec)}
  HAS_CACHE_BRANCHES=${boolToString (lib.hasInfix "HALOGEN_CACHE_BRANCHES=" exec)}
  VISION=${boolToString (lib.hasInfix "HALOGEN_VISION_TOWER=1" exec)}
  PRECHECK=${pre}
  EXEC_START=${exec}
''
