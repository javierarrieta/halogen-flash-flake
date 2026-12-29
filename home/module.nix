# Home Manager deployment of peonist-ai/halogen-flash-server.
#
# This module deliberately manages only the user session: rootless podman,
# user-owned intent/state files, and systemd --user units. Host prerequisites
# (GPU device access, subuid/subgid mappings, setuid helpers, memlock limits,
# firewall rules, and lingering) remain the host administrator's responsibility.
{ lib, pkgs, config, ... }:

let
  cfg = config.services.halogenFlash;
  profiles = import ../lib/profiles.nix;
  sharedOptions = import ../lib/options.nix;
  container = import ../lib/container.nix;
  scripts = import ../lib/scripts.nix;

  builtInProfiles = profiles.load ../nixos/profiles.json;
  defaultModelProfile = profiles.defaultModelProfile;
  p = profiles.resolve { inherit lib cfg builtInProfiles; };
  allProfiles = p.allProfiles;
  activeProfile = p.activeProfile;
  modelsDir = p.modelsDir;
  effectiveEnvironment = p.effectiveEnvironment;
  versionedActive = p.versionedActive;
  targetRevision = p.targetRevision;
  mountSource = p.mountSource;
  roleUnitNames = p.roleUnitNames;

  unknownProfileMessage = "services.halogenFlash.modelProfile: unknown profile `${cfg.modelProfile}`; available: ${lib.concatStringsSep ", " (builtins.attrNames allProfiles)}.";

  # The shared option definitions include two NixOS-only knobs. Remove them at
  # the module boundary rather than maintaining a second option definition.
  sharedOptionDefs = (sharedOptions.options {
    inherit lib activeProfile builtInProfiles defaultModelProfile;
    metricsTextfileDir = "";
    platform = "home-manager";
  }).options.services.halogenFlash;

  podmanPkg = pkgs.podman;
  targetRevisionFile = "${config.home.homeDirectory}/.config/halogen-flash/target-revision";
  desiredImageFile = "${config.home.homeDirectory}/.config/halogen-flash/desired-image";
  stateDir = "${config.home.homeDirectory}/.local/state/halogen-flash";

  weightsSyncScript = pkgs.writeShellScript "halogen-weights-sync" (
    scripts.weightsSyncScript {
      inherit lib pkgs cfg roleUnitNames;
      profiles = p;
      targetRevisionFile = targetRevisionFile;
      systemctlBin = "${pkgs.systemd}/bin/systemctl";
      systemctlUser = true;
    }
  );

  weightsPreCheck = scripts.weightsPreCheck {
    inherit lib pkgs cfg;
    profiles = p;
  };

  roleArgs =
    roleName:
    let
      extraEnv =
        (lib.optionalAttrs cfg.enableVision {
          HALOGEN_VISION_TOWER = "1";
        })
        // effectiveEnvironment;
    in
    container.podmanArgs {
      inherit lib mountSource;
      environment = extraEnv;
      extraRunArgs = cfg.extraRunArgs;
      containerName = container.containerName roleName;
      role = roleName;
      inherit (cfg) mode enginePort;
      # Home Manager has no NixOS firewall to configure, so pass the API port
      # through to the container itself.
      apiPort = cfg.port;
      mountReadOnly = true;
      includeTokenizer = true;
    };

  imageParts = container.imageParts cfg.image;
  localImage = container.localImage;
  runImage = if cfg.pull.enable then localImage else cfg.image;
  # Home Manager renders these values directly into unit INI files. Quote the
  # complete assignment or path so whitespace remains one systemd argument.
  sysdArg = container.sysdArg lib;
  sysdEnvironment = entries: map sysdArg entries;
  unitEnvironment = [ "HF_HOME=${modelsDir}/.cache" ];
  # User-manager services do not inherit a NixOS system PATH. Declare the
  # unqualified utilities used by the weights/pull scripts, with host fallback
  # directories for any host-provided helpers.
  userManagerPath = "${pkgs.coreutils}/bin:${pkgs.gnused}/bin:/usr/bin:/bin";
  scriptUnitEnvironment = unitEnvironment ++ [ "PATH=${userManagerPath}" ];

  pullScript = pkgs.writeShellScript "halogen-flash-pull" (
    scripts.pullScript {
      inherit lib pkgs cfg roleUnitNames;
      podmanPkg = pkgs.podman;
      profiles = p;
      imageFile = desiredImageFile;
      inherit stateDir;
      systemctlBin = "${pkgs.systemd}/bin/systemctl";
      systemctlUser = true;
      # These values are only used by the NixOS runuser branch. Home Manager
      # runs podman directly as the user and never drops privileges.
      serviceUser = config.home.username;
      home = config.home.homeDirectory;
      runtimeDir = "";
      dropPrivileges = false;
    }
  );

  mkRoleUnit =
    roleName:
    {
      Unit = {
        Description = "halogen-flash-server (${roleName})";
        After =
          lib.optionals cfg.pull.enable [ "halogen-flash-pull.service" ]
          ++ lib.optional (cfg.mode == "split" && roleName == "api") "halogen-flash-engine.service";
        Wants = lib.optionals cfg.pull.enable [ "halogen-flash-pull.service" ];
      };
      Install.WantedBy = [ "default.target" ];
      Service = {
        Environment = sysdEnvironment unitEnvironment;
        ExecStartPre = [ weightsPreCheck ];
        Restart = "on-failure";
        RestartSec = "30";
        ExecStart =
          let
            argv = roleArgs roleName ++ [
              runImage
              roleName
            ];
          in
          "${podmanPkg}/bin/podman run ${lib.concatMapStringsSep " " (container.sysdArg lib) argv}";
      }
      // lib.optionalAttrs cfg.download.enable { TimeoutStartSec = "2d"; }
      // container.stopCommands {
        podman = podmanPkg;
        containerName = container.containerName roleName;
      };
    };
in
{
  options.services.halogenFlash = builtins.removeAttrs sharedOptionDefs [ "user" "podmanHome" ];

  config = lib.mkMerge [
    {
      # Built-in profiles remain defaults so a user can override individual
      # fields without restating the complete profile.
      services.halogenFlash.profiles = lib.mapAttrs (
        _: profile: lib.mapAttrs (_: value: lib.mkDefault value) profile
      ) builtInProfiles;
    }

    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = cfg.modelsBaseDir != "" && lib.hasPrefix "/" cfg.modelsBaseDir;
          message = "services.halogenFlash.modelsBaseDir: must be a non-empty absolute path.";
        }
        {
          assertion = cfg.profiles ? ${cfg.modelProfile};
          message = unknownProfileMessage;
        }
        {
          assertion = builtins.all (name: builtins.match "[A-Za-z0-9][A-Za-z0-9._-]*" name != null) (
            builtins.attrNames cfg.profiles
          );
          message = "services.halogenFlash.profiles: profile names must be safe slugs (letters, digits, ., _, -).";
        }
      ];
    })

    (lib.mkIf (cfg.enable && cfg.mode == "all") {
      systemd.user.services."halogen-flash" = mkRoleUnit "all";
    })

    (lib.mkIf (cfg.enable && cfg.mode == "split") {
      systemd.user.services."halogen-flash-engine" = mkRoleUnit "engine";
      systemd.user.services."halogen-flash-api" = mkRoleUnit "api";
    })

    (lib.mkIf (cfg.enable && versionedActive) {
      home.file.".config/halogen-flash/target-revision" = {
        text = "profile=${cfg.modelProfile}\nrevision=${targetRevision}\n";
        force = true;
      };

      systemd.user.services."halogen-flash-weights" = {
        Unit = {
          Description = "Sync halogen-flash weights to the declared profile/revision";
          StartLimitBurst = 5;
          StartLimitIntervalSec = 3600;
        };
        Install.WantedBy = [ "default.target" ];
        Service = {
          Type = "oneshot";
          Environment = sysdEnvironment scriptUnitEnvironment;
          ExecStart = "${weightsSyncScript}";
          TimeoutStartSec = "2d";
          Restart = "on-failure";
          RestartSec = "60";
        };
      };

      systemd.user.paths."halogen-flash-weights" = {
        Install.WantedBy = [ "default.target" ];
        Path = {
          PathChanged = sysdArg targetRevisionFile;
          Unit = "halogen-flash-weights.service";
        };
      };
    })

    (lib.mkIf (cfg.enable && cfg.pull.enable) {
      home.file.".config/halogen-flash/desired-image" = {
        text = "image=${cfg.image}\ndigest=${imageParts.digest}\n";
        force = true;
      };

      systemd.user.services."halogen-flash-pull" = {
        Unit.Description = "Pull the halogen-flash-server image";
        Install.WantedBy = [ "default.target" ];
        Service = {
          Type = "oneshot";
          TimeoutStartSec = "30min";
          Environment = sysdEnvironment (scriptUnitEnvironment ++ [
            "HALOGEN_IMAGE_FILE=${desiredImageFile}"
            "HALOGEN_LOCAL_IMAGE=${localImage}"
            "HALOGEN_STATE_DIR=${stateDir}"
          ]);
          ExecStart = "${pullScript}";
        };
      };

      systemd.user.paths."halogen-flash-image" = {
        Install.WantedBy = [ "default.target" ];
        Path = {
          PathChanged = sysdArg desiredImageFile;
          Unit = "halogen-flash-pull.service";
        };
      };

      systemd.user.timers."halogen-flash-pull" = {
        Unit.Description = "Retry pulling the halogen-flash-server image";
        Install.WantedBy = [ "timers.target" ];
        Timer = {
          Unit = "halogen-flash-pull.service";
          OnBootSec = "5min";
          OnUnitActiveSec = "5min";
          AccuracySec = "30s";
        };
      };
    })

    (lib.mkIf (cfg.enable && cfg.pull.enable && imageParts.digest == "") {
      warnings = [
        ''
          services.halogenFlash.pull is enabled but services.halogenFlash.image
          (${cfg.image}) is not digest-pinned. The pull unit fetches a mutable
          tag, so the container that starts is whatever the registry served at
          that moment — not necessarily the release that was reviewed — and the
          "already in local storage" fallback is a guess rather than a proof.
          Pin it as `name:tag@sha256:<digest>` (scripts/bump-image.sh writes
          this form) or disable the pull.''
      ];
    })
  ];
}
