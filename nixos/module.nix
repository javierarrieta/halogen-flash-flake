# NixOS deployment for peonist-ai/halogen-flash-server.
#
# Runs the release image (engine + OpenAI front-end, one tag) under Podman,
# following upstream's own container contract (see their docker-compose.yml):
#   --device /dev/kfd --device /dev/dri  ROCm access to the iGPU (GTT memory)
#   --group-add keep-groups              podman extension: pass GID memberships through
#   --ipc=host                           load-bearing; no shm_size substitutes for it
#   --ulimit memlock=-1:-1
# In this NixOS module, the weights are NOT fetched from inside the container: this module either
# uses a pre-provisioned directory or runs `hf download` (the hf-hub CLI is
# idempotent and resumes/re-verifies), so the models volume can be read-only
# and a deployed server makes no outbound connections. This describes only the
# NixOS module, not the launcher or Home Manager: `nix run` uses the upstream
# container's `HALOGEN_DOWNLOAD` first-start fetch and therefore needs a writable
# models mount when downloading is enabled.
#
# Versioned weights layout (the default, `download.toVersionedDir = true`).
# `modelsBaseDir` is REQUIRED. The effective weights directory is
# `<modelsBaseDir>/<modelProfile>`; every profile gets its own subdirectory,
# so switching profiles never shares or rewrites another profile's tree, and
# a trailing slash on the base is normalized away. The effective directory
# holds:
#
#   <modelsBaseDir>/<modelProfile>/
#   ├── .cache/                     hf metadata (survives version pruning)
#   ├── versions/
#   │   ├── e053f488.../            one weight tree per revision
#   │   └── a1b2c3d4.../
#   └── current -> versions/a1b2c3d4...
#
# The units mount `current`, so the mount path is CONSTANT across revisions.
# That is what makes a weights update non-blocking: `halogen-flash-weights`
# fetches the new tree while the old server keeps serving, flips the symlink,
# and only then restarts the server to load it. A bind mount pins the inode
# it was created from, so flipping the symlink never disturbs a running
# container — the old tree stays valid for it until it is restarted.
#
# For revision bumps the fetch is NOT part of the deploy. The switch writes the
# desired profile/revision intent to /etc/halogen-flash/target-revision and
# returns; `halogen-flash-weights.path` watches that file and starts the sync
# unit when its contents change. For that to hold, the sync unit's generated
# text must be byte-identical across revisions: switch-to-configuration restarts
# any unit whose text changed, so interpolating the revision into the
# description or the ExecStart script would restart the fetch unit on every bump
# and hold the server behind it. The revision is read from the intent file at
# run time instead. Switching `modelProfile` changes the profile-derived paths
# and defaults baked into the sync unit, so the first switch to a profile can
# run that profile's initial fetch during activation; subsequent revision bumps
# within the profile remain non-blocking.
#
# Two things follow from that and must not be "helpfully" reverted:
#   * the sync unit's `description` is a fixed string;
#   * the sync unit has NO RemainAfterExit — a PathUnit activates with StartUnit,
#     which is a no-op on an already-active RemainAfterExit oneshot, so keeping
#     it would make every bump after the first silently do nothing.
# tests/test-unit-invariance.sh asserts the first and pins the second.
#
# The image gets the same indirection. With `pull.enable` the role units run a
# CONSTANT local tag (`localImage`) and only the pull unit resolves `cfg.image`
# (from `/etc/halogen-flash/desired-image`). An image bump then changes neither
# the role units nor the pull unit text, so switch-to-configuration restarts
# nothing: the path unit starts the pull, it pulls and tags while the old
# container keeps serving, and only then restarts the server once onto the new
# bytes. The pull unit runs as root so it can issue that restart, dropping to
# `user` for podman itself because rootless podman stores images per user.
#
# The pull failure path is also deliberately non-fatal to a switch: the script
# exits 0 for expected failures and records `halogen_image_state`, and a timer
# retries. switch-to-configuration counts any failed job or failed/auto-restart
# unit as exit 4, so leaving the pull unit failed would fail the deploy that
# merely rewrote the intent (issue #84).
#
# Disk is capped at TWO versions: the sync unit prunes every version dir that
# is not the live one before it starts a fetch, so a revision bump never needs
# room for three. That prune is unchanged and load-bearing.
#
# Lifecycle: stopping the unit is podman-mediated, NOT cgroup-mediated.
# Under rootless podman (`user` != root, which is how llm01 runs) the unit has
# no logind session, so podman logs "Falling back to --cgroup-manager=cgroupfs"
# and the container's cgroup is not a descendant of the unit's. Measured on
# 2026-10-19 when a deploy restarted the unit and the old container survived it:
#   * KillMode=control-group reaches only the unit's own cgroup, so
#     `systemctl stop` kills the `podman run` client and leaves the container
#     running under conmon — holding ~29 GB of GTT, reporting `Up` to podman
#     while `halogen:engine_up` is 0;
#   * TimeoutStopSec cannot fix that: a longer stop timeout only delays the
#     same KILL, which misses the container identically;
#   * the survivor keeps the fixed --name, so every later start exits 125 (that
#     part is recovered by --replace on ExecStart, which stays as the backstop).
# So the unit stops and removes the container through podman itself, which
# addresses it via podman's own state rather than through a cgroup it does not
# own. Check 9 in tests/test-unit-invariance.sh pins ExecStop/ExecStopPost.
#
# Do NOT "fix" this by moving podman to the systemd cgroup manager or by adding
# Delegate=. Rootless podman creates its scopes under
# user.slice/user-<uid>.slice/user@<uid>.service/, which is not under
# system.slice/halogen-flash.service either — enabling lingering changes where
# the scope lives, not whether this system unit owns it, so KillMode still would
# not reach the container. That is why the explicit stop directives are the
# cause-level fix here and not a symptom patch; it is also what podman's own
# quadlet unit generator emits for the same reason.
{
  lib,
  pkgs,
  config,
  ...
}:

let
  cfg = config.services.halogenFlash;
  profiles = import ../lib/profiles.nix;
  sharedOptions = import ../lib/options.nix;
  container = import ../lib/container.nix;
  scripts = import ../lib/scripts.nix;

  # Built-in model profiles are structured data so the bump tooling and the
  # module read the same source instead of grepping Nix source. Consumers can
  # add or override profiles through `services.halogenFlash.profiles`.
  builtInProfiles = profiles.load ./profiles.json;
  defaultModelProfile = profiles.defaultModelProfile;

  p = profiles.resolve { inherit lib cfg builtInProfiles; };

  unknownProfileMessage = "services.halogenFlash.modelProfile: unknown profile `${cfg.modelProfile}`; available: ${lib.concatStringsSep ", " (builtins.attrNames allProfiles)}.";

  allProfiles = p.allProfiles;
  activeProfile = p.activeProfile;

  # The effective weights path is per profile, so two profiles never share a
  # weight tree.
  modelsDir = p.modelsDir;

  # Profile defaults are always active; explicit host environment keys win.
  effectiveEnvironment = p.effectiveEnvironment;

  # Rootless runs need the setuid newuidmap/newgidmap: plain pkgs.podman
  # bundles crun/passt/etc. next to its binary, but the uid-mapping helpers
  # must be the system's setuid wrappers. virtualisation.podman.package is
  # exactly that (it bakes /run/wrappers into the helper lookup — same store
  # path as the host's own podman when it is enabled, so no rebuild).
  podmanPkg = if cfg.user != "root" then config.virtualisation.podman.package else pkgs.podman;

  # The versioned layout only exists when the module is the one fetching. With
  # downloads off the operator owns modelsDir outright, so mount it directly
  # and keep the pre-versioning behaviour byte-for-byte.
  versionedActive = p.versionedActive;

  targetRevision = p.targetRevision;

  # What the container actually mounts as /models. Constant under the
  # versioned layout (that constancy is the whole point); the raw base dir
  # otherwise.
  mountSource = p.mountSource;

  # Units that read the weights tree, and therefore have to be restarted when
  # the symlink flips. Names are spelled out rather than derived from mkRoleUnit
  # so the restart target is obvious in the generated unit.
  roleUnitNames = p.roleUnitNames;

  # Fetch the pinned revision, prune what it displaced, then move the server
  # onto it. Runs as root: it must be able to restart the server units, and
  # the weight files it writes are world-readable, so the service user reads
  # them without owning them.
  weightsSyncScript = pkgs.writeShellScript "halogen-weights-sync" (
    scripts.weightsSyncScript {
      inherit lib pkgs cfg roleUnitNames;
      profiles = p;
      targetRevisionFile = "/etc/halogen-flash/target-revision";
      systemctlBin = "${pkgs.systemd}/bin/systemctl";
      systemctlUser = false;
    }
  );

  weightsPreCheck = scripts.weightsPreCheck {
    inherit lib pkgs cfg;
    profiles = p;
  };

  roleArgs =
    roleName:
    let
      # Do not mirror shipped defaults here — when the image changes, a stale
      # override silently wins (upstream's own words on their compose file).
      extraEnv =
        (lib.optionalAttrs cfg.enableVision {
          # `1` tells the engine to look for the vision sidecar beside the
          # checkpoint inside the container's `/models` mount (i.e. the same
          # mount source that `current` points to). A raw host absolute path
          # (`${mountSource}/...`) does not exist inside the container namespace.
          HALOGEN_VISION_TOWER = "1";
        })
        // effectiveEnvironment;
    in
    # Shared upstream podman argv lives in lib/container.nix; keep it in sync
    # with upstream's docker-compose.yml.
    container.podmanArgs {
      inherit lib mountSource;
      environment = extraEnv;
      extraRunArgs = cfg.extraRunArgs;
      containerName = container.containerName roleName;
      role = roleName;
      inherit (cfg) mode enginePort;
      apiPort = null;
      mountReadOnly = true;
      includeTokenizer = true;
    };

  # A digest-pinned reference (name:tag@sha256:...) names immutable bytes;
  # a bare tag does not. Split the two so the pull unit can verify local
  # presence against the digest instead of trusting a tag that may have
  # moved since it was reviewed.
  imageParts = container.imageParts cfg.image;

  # The reference the ROLE units run. Deliberately not `cfg.image`: naming the
  # reviewed digest there puts it in the role unit's ExecStart, and
  # switch-to-configuration restarts any unit whose generated text changed. The
  # pull unit resolves the desired image, publishes it under this constant tag,
  # and restarts the role units once the bytes are local, so the outage is the
  # weight load only. Same shape as `current` for the weights tree.
  localImage = container.localImage;
  runImage = if cfg.pull.enable then localImage else cfg.image;

  # Shared by the role units and the pull unit. Rootless podman needs $HOME
  # (its storage lives under it) and XDG_RUNTIME_DIR (systemd sets neither
  # for system units with User=); root runs need neither.
  unitEnvironment = [
    "HF_HOME=${modelsDir}/.cache"
  ]
  ++ lib.optionals (cfg.user != "root") [
    "HOME=${cfg.podmanHome}"
    "XDG_RUNTIME_DIR=/run/user/${toString config.users.users.${cfg.user}.uid}"
  ];

  # Shared pull script lives in lib/scripts.nix: this module supplies the root
  # unit's intent/state paths and the rootless runuser drop for podman.
  pullScript = scripts.pullScript {
    inherit lib pkgs cfg roleUnitNames podmanPkg;
    profiles = p;
    imageFile = "/etc/halogen-flash/desired-image";
    stateDir = "/var/lib/halogen-flash";
    systemctlBin = "${pkgs.systemd}/bin/systemctl";
    systemctlUser = false;
    # The runuser branch emits these shell references so the unit's
    # Environment values drive the drop and the script text stays unchanged.
    serviceUser = "$HALOGEN_SERVICE_USER";
    home = "$HOME";
    runtimeDir = "$XDG_RUNTIME_DIR";
    dropPrivileges = cfg.user != "root";
  };

  mkRoleUnit = roleName: {
    description = "halogen-flash-server (${roleName})";
    wantedBy = [ "multi-user.target" ];
    after =
      # The pull unit is a soft dependency only: ordering so a fresh start or
      # an image bump waits for the image to land, but Wants= (not Requires=).
      # The pull script itself exits 0 on every expected failure and reports
      # through its metric, so this cannot cascade a registry outage into a
      # failed switch job (issue #84).
      (lib.optionals cfg.pull.enable [ "halogen-flash-pull.service" ])
      # No edge on halogen-flash-weights.service: the fetch is a background
      # reconciler, and ordering here would let a multi-hour download delay
      # a server restart. ExecStartPre's `test -d` is the only guard -- on a
      # fresh host with no weights the unit fails loudly and retries, which is
      # the same contract the pull unit has for a missing image.
      ++ (lib.optionals (cfg.download.enable && !versionedActive) [ "network-online.target" ])
      # split mode: don't race the engine to boot; its weight load takes
      # minutes and an API that starts first crash-loops until it is ready.
      ++ lib.optional (cfg.mode == "split" && roleName == "api") "halogen-flash-engine.service";
    wants =
      (lib.optionals (cfg.download.enable || cfg.pull.enable) [ "network-online.target" ])
      # The pull unit — Wants= (not Requires=): see the `after` comment above.
      ++ (lib.optionals cfg.pull.enable [ "halogen-flash-pull.service" ]);
    serviceConfig = {
      User = cfg.user;
      # Keep hub tmp/locks next to weights: predictable, per-host, no HOME
      # dependence (root vs service user diverge otherwise).
      Environment = unitEnvironment;
      ExecStartPre = [ weightsPreCheck ];
      # Generous headroom only while we fetch: the first ever start pulls
      # ~118 GiB of weights. Under the versioned layout the fetch lives in
      # the sync unit, so this only has to cover a weight load (minutes),
      # but keep the long ceiling for the unversioned path.
      # (mkIf rather than optionalString: an empty TimeoutStartSec= is a
      # parse failure systemd only warns about.)
      TimeoutStartSec = lib.mkIf cfg.download.enable "2d";
      # memlock=-1:-1 (upstream contract) needs to RAISE the hard limit — a
      # privileged operation. systemd applies this as root before switching
      # to User=, which is what makes the rootless podman run able to honor
      # it; without it podman exits immediately with EPERM as non-root.
      LimitMEMLOCK = "infinity";
      # Weight reloads take minutes; give repeated load failures real room.
      # No StartLimit* here on purpose: the manager default is 5 starts in 10 s,
      # which RestartSec=30 never reaches, so a failed load keeps retrying until
      # the weights unit flips `current` and restarts it. That unbounded retry is
      # what lets a host that booted before its weights existed recover on its
      # own once the fetch lands.
      Restart = "on-failure";
      RestartSec = "30";
      # Stop path — see the header note and lib/container.nix. The container is
      # outside this unit's cgroup under rootless podman, so systemd's own kill
      # cannot reach it and these podman-mediated directives are the only thing
      # that does.
      #
      # Both are `-`-prefixed (ignore failure): a cleanup error must not fail the
      # unit, or the comin health gate rolls back a deploy over a container that
      # was already gone. Neither may be `+`-prefixed: rootless podman keeps its
      # state in cfg.user's store, so a root-prefixed cleanup would clean root's
      # store and leave the real container holding the GPU. systemd applies
      # User= and Environment= to Exec*Post too, so HOME/XDG_RUNTIME_DIR are
      # already the values rootless podman needs.
      #
      # ExecStop drains (in-flight requests finish, GTT unmaps cleanly; upstream
      # documents --ignore for exactly this ExecStop-references-a-gone-container
      # case). ExecStopPost is the backstop and, unlike ExecStop, also runs after
      # a FAILED start — that is what reaps a half-created container. `--rm` on
      # ExecStart already removes a container that exits by itself, so on the
      # happy path the rm is a no-op.
      #
      # systemd splits ExecStart itself (no shell): flag/value pairs stay
      # separate argv elements, each through container.sysdArg so paths/env
      # values with spaces survive. (escapeShellArgs was wrong here: it quotes
      # per element for a shell, producing one-argv "--name foo".)
      ExecStart =
        let
          argv = roleArgs roleName ++ [
            runImage
            roleName
          ];
        in
        "${podmanPkg}/bin/podman run ${lib.concatMapStringsSep " " (container.sysdArg lib) argv}";
    } // container.stopCommands {
      podman = podmanPkg;
      containerName = container.containerName roleName;
    };
  };

in
{
  imports = [
    (lib.mkRemovedOptionModule [ "services" "halogenFlash" "modelsDir" ] ''
      services.halogenFlash.modelsDir was replaced by the required
      services.halogenFlash.modelsBaseDir.

      The effective weights directory is now <modelsBaseDir>/<modelProfile>.
      Move the existing weights tree under the profile subdirectory, then set:
        services.halogenFlash.modelsBaseDir = "<old modelsDir>";

      See README.md "Migrating from modelsDir" for the exact migration commands.
    '')
    (sharedOptions.options {
      inherit lib activeProfile builtInProfiles defaultModelProfile;
      metricsTextfileDir = "/var/lib/node-exporter/textfiles";
    })
  ];

  # Runs podman as a system unit as cfg.user (default root; non-root =
  # rootless podman with the container running as that uid). As root the
  # container process gets CAP_DAC_OVERRIDE for /dev/kfd + /dev/dri;
  # --group-add keep-groups stays to match upstream's invocation (and is what
  # carries render/video GIDs through in rootless mode).
  #
  # GPU memory budget is host-wide: llm01's GTT (~112–120 GiB) is a single
  # pool shared with whatever else the iGPU holds (llama-cpp-server), so this
  # and that are mutually exclusive — run one or the other at a time.
  config = lib.mkMerge ([
    # Built-in profiles are defaults, so a host can add a profile or override a
    # single field through `services.halogenFlash.profiles` without restating
    # the rest of the profile.
    {
      services.halogenFlash.profiles = lib.mapAttrs (
        _: profile: lib.mapAttrs (_: value: lib.mkDefault value) profile
      ) builtInProfiles;
    }
    # Assertions are forced even when the service is disabled, so keep them
    # behind cfg.enable: modelsBaseDir is required only for an enabled service.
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
    # Explicit unit names (no mapAttrsToList over dynamic keys): keeps the
    # merge plain attrsets, which is what the current NixOS module system
    # handles without trouble.
    (lib.mkIf (cfg.enable && cfg.mode == "all") {
      systemd.services."halogen-flash" = mkRoleUnit "all";
    })
    # The weights sync unit. For revision bumps it is a background reconciler,
    # not part of the deploy: it runs at boot and whenever
    # halogen-flash-weights.path sees the declared intent change, and exits
    # immediately when nothing changed. Its generated text must not depend on the
    # revision -- see the description below. A profile switch changes the
    # profile-derived paths/defaults in that text.
    (lib.mkIf (cfg.enable && versionedActive) {
      # The declared intent. Written on every activation; its bytes change when
      # the pinned revision or the selected profile changes, so a profile switch
      # with the same revision still fires the path unit. environment.etc (not
      # tmpfiles) because it renames into place atomically and always exists
      # after activation, which is what PathChanged needs.
      environment.etc."halogen-flash/target-revision".text =
        "profile=${cfg.modelProfile}\nrevision=${targetRevision}\n";
    })
    (lib.mkIf (cfg.enable && versionedActive) {
      systemd.services."halogen-flash-weights" = {
        # Constant on purpose. switch-to-configuration restarts units whose
        # generated text changed, so naming the revision here would stop the
        # fetch unit on every bump and hold the server behind it. The
        # profile/revision intent is read from /etc/halogen-flash/target-revision
        # at run time instead.
        description = "Sync halogen-flash weights to the declared profile/revision";
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          Type = "oneshot";
          # RemainAfterExit deliberately NOT set: a PathUnit activates this unit
          # with StartUnit, and starting an already-active RemainAfterExit oneshot
          # is a no-op -- the second bump would silently do nothing. Leaving the
          # unit inactive after a run is what makes repeat bumps work. Nothing
          # orders off this unit any more, so nothing needs it to stay active.
          # root, not cfg.user: the unit restarts the server units after
          # flipping the symlink, which a non-root user cannot do.
          User = "root";
          # Same hub cache location the role units use, under the BASE dir
          # so pruning a version never throws away resumable metadata.
          Environment = [ "HF_HOME=${modelsDir}/.cache" ];
          ExecStart = weightsSyncScript;
          # A revision bump is a fresh ~112 GiB transfer.
          TimeoutStartSec = "2d";
          Restart = "on-failure";
          RestartSec = "60";
        };
        # StartLimit* is a [Unit] directive, not a [Service] one. NixOS renders
        # serviceConfig into [Service], where systemd ignores unknown keys with a
        # warning, so declaring them there silently loses the bound: the manager
        # defaults (5 starts in 10 s) never trip against RestartSec=60 and a
        # permanently failing fetch churns forever instead of settling `failed`.
        unitConfig = {
          # Bounded: the fetch is no longer a deploy, so a permanently failing
          # download must settle in a visible `failed` state rather than churn
          # forever. Five attempts in an hour rides out an HF blip.
          StartLimitBurst = 5;
          StartLimitIntervalSec = 3600;
        };
      };

      # The trigger. The deploy only rewrites the intent file; this notices.
      systemd.paths."halogen-flash-weights" = {
        description = "Watch the declared halogen-flash weights profile/revision";
        wantedBy = [ "multi-user.target" ];
        pathConfig = {
          PathChanged = "/etc/halogen-flash/target-revision";
          Unit = "halogen-flash-weights.service";
        };
      };
    })
    (lib.mkIf (cfg.enable && cfg.pull.enable) {
      # The declared image. Constant unit text across image bumps is what keeps
      # switch-to-configuration from restarting the pull unit (and, with it,
      # failing the switch) when only the reviewed image changed. Like the
      # weights intent, this is rewritten atomically on activation.
      environment.etc."halogen-flash/desired-image".text =
        "image=${cfg.image}\ndigest=${imageParts.digest}\n";

      systemd.services."halogen-flash-pull" = {
        description = "Pull the halogen-flash-server image";
        wantedBy = [ "multi-user.target" ];
        # Deliberately NO ordering edge on halogen-flash-weights.service: that
        # unit can legitimately run for up to 2 days (~112 GiB fetch), and
        # After= would hold the pull behind the whole transfer.
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];
        # Holds published-image-id (the hand-off marker) and pulled-image (the
        # bare-tag fast path marker). systemd creates it owned by User= (root).
        serviceConfig = {
          Type = "oneshot";
          # No RemainAfterExit: PathUnit activation is a no-op on an
          # already-active oneshot, and the timer must be able to run it again.
          # Root so it can restart the role units after publishing the new
          # image; the script drops to cfg.user for podman itself because
          # rootless podman stores images per service user.
          User = "root";
          StateDirectory = "halogen-flash";
          # The desired reference is read from the intent file at run time so
          # the unit text is identical across image values.
          Environment = unitEnvironment ++ [
            "HALOGEN_IMAGE_FILE=/etc/halogen-flash/desired-image"
            "HALOGEN_LOCAL_IMAGE=${localImage}"
            "HALOGEN_SERVICE_USER=${cfg.user}"
            "HALOGEN_STATE_DIR=/var/lib/halogen-flash"
          ];
          ExecStart = "${pkgs.writeShellScript "halogen-flash-pull" pullScript}";
          # The image is the engine + front-end only (a few GiB); the
          # ~118 GiB of weights are a separate volume and untouched
          # here. Each pull attempt is bounded inside the script; this is the
          # backstop above 3 attempts plus retry sleeps.
          TimeoutStartSec = "30min";
        };
        # Deliberately no Restart= or StartLimit*: the script exits 0 for every
        # expected outcome and the timer below retries. systemd Restart= would
        # leave this unit in failed/auto-restart state, which
        # switch-to-configuration also treats as a failed switch.
      };

      # The trigger. The deploy only rewrites the intent file; this notices and
      # starts the pull outside the switch transaction.
      systemd.paths."halogen-flash-image" = {
        description = "Watch the declared halogen-flash image";
        wantedBy = [ "multi-user.target" ];
        pathConfig = {
          PathChanged = "/etc/halogen-flash/desired-image";
          Unit = "halogen-flash-pull.service";
        };
      };

      # Retry after a failed pull without systemd Restart=. The script fast
      # paths when the desired image is already local, so an idle tick does no
      # network work.
      systemd.timers."halogen-flash-pull" = {
        description = "Retry pulling the halogen-flash-server image";
        wantedBy = [ "multi-user.target" ];
        timerConfig = {
          Unit = "halogen-flash-pull.service";
          OnBootSec = "5min";
          OnUnitActiveSec = "5min";
          AccuracySec = "30s";
        };
      };
    })
    (lib.mkIf (cfg.enable && cfg.mode == "split") {
      systemd.services."halogen-flash-engine" = mkRoleUnit "engine";
      systemd.services."halogen-flash-api" = mkRoleUnit "api";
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
    # The published API port (the engine port is loopback-only, and
    # loopback traffic does not traverse the firewall).
    (lib.mkIf cfg.enable { networking.firewall.allowedTCPPorts = [ cfg.port ]; })
    # Rootless mode support: linger keeps /run/user/<uid> alive for podman,
    # subuid/subgid ranges are REQUIRED by rootless podman (auto-allocation
    # only defaults on for isNormalUser — a system user like ollama needs
    # this), and tmpfiles gives the user ownership of its storage and the
    # weights (Z also fixes ownership of a pre-fetched tree).
    (lib.mkIf (cfg.enable && cfg.user != "root") {
      users.users.${cfg.user} = {
        linger = true;
        autoSubUidGidRange = true;
      };
      # Rootless podman with a subuid range execs newuidmap/newgidmap,
      # which only work setuid-root. Define the wrappers here so hosts
      # without virtualisation.podman (or programs.shadow) get them too;
      # identical definitions merge cleanly with those modules'.
      security.wrappers = {
        newuidmap = {
          setuid = true;
          owner = "root";
          group = "root";
          source = "${pkgs.shadow}/bin/newuidmap";
        };
        newgidmap = {
          setuid = true;
          owner = "root";
          group = "root";
          source = "${pkgs.shadow}/bin/newgidmap";
        };
      };
      systemd.tmpfiles.rules = [
        # Guarantee the runtime dir exists before the first start — logind
        # creates it for linger, but can race the unit on a fresh switch.
        "d /run/user/${toString config.users.users.${cfg.user}.uid} 0700 ${cfg.user} ${
          config.users.users.${cfg.user}.group
        } - -"
        "d ${cfg.podmanHome} 0750 ${cfg.user} ${config.users.users.${cfg.user}.group} - -"
        # The base dir has to exist before the sync unit runs as root, and
        # Z keeps a pre-fetched tree readable by the service user.
        "d ${modelsDir} 0755 ${cfg.user} ${config.users.users.${cfg.user}.group} - -"
        "Z ${modelsDir} 0755 ${cfg.user} ${config.users.users.${cfg.user}.group} - -"
      ];
    })
  ]);
}
