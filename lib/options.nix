# Shared option definitions for the NixOS module and the Home Manager module.
rec {
  # The one shared pinned-image literal. scripts/bump-image.sh and the
  # bump-image workflow read and patch it here.
  imageDefault = "ghcr.io/peonist-ai/halogen-flash-server:0.23.12@sha256:e5ed3f95d1ce493d781e028fb04af706e2f13f1c2a73291efc854c4c29d0b36f";

  options =
    {
      lib,
      activeProfile,
      builtInProfiles,
      defaultModelProfile,
      metricsTextfileDir,
      platform ? "nixos",
    }:
    let
      isNixOS = platform == "nixos";
      desiredImageFile =
        if isNixOS then "/etc/halogen-flash/desired-image" else "~/.config/halogen-flash/desired-image";
      targetRevisionFile =
        if isNixOS then "/etc/halogen-flash/target-revision" else "~/.config/halogen-flash/target-revision";
      stateDir =
        if isNixOS then "/var/lib/halogen-flash" else "~/.local/state/halogen-flash";
      activationName = if isNixOS then "switch-to-configuration" else "Home Manager activation";
      activationSubject = if isNixOS then "The switch" else "Home Manager activation";
      imagePullAs =
        if isNixOS then "`podman pull` it as `user`" else "`podman pull` it as the Home Manager user";
      pullIntro =
        if isNixOS then ''
          When enabled, `halogen-flash-pull.service` pulls `image` as `user` —
          which matters for rootless setups, where a root `podman pull` would
          land in the wrong store.''
        else ''
          When enabled, `halogen-flash-pull.service` pulls `image` with rootless
          podman as the Home Manager user.'';
      pullRunAs =
        if isNixOS then ''
          The pull unit runs as root to issue that restart and drops to `user` for podman.''
        else ''
          The pull unit runs as the Home Manager user and restarts the user role units
          directly.'';
      failureRationale =
        if isNixOS then ''
          This is deliberate: switch-to-configuration counts any failed job or
          failed/auto-restart unit as exit 4, so a failed pull unit would fail the
          deploy that merely rewrote the intent.''
        else ''
          This is deliberate: the unit stays non-fatal and the timer owns retries,
          so a registry outage cannot fail a Home Manager activation.'';
    in
    {
      options.services.halogenFlash = {
        enable = lib.mkEnableOption "halogen-flash-server, the ROCm inference server for Qwen models on AMD Strix Halo";

        profiles = lib.mkOption {
          type = lib.types.attrsOf (
            lib.types.submodule {
              options = {
                label = lib.mkOption {
                  type = lib.types.str;
                  default = "";
                  description = "Human-readable profile label for option documentation.";
                };
                repo = lib.mkOption {
                  type = lib.types.str;
                  description = "HuggingFace repo id: checkpoint, quality sidecar and tokenizer.";
                };
                revision = lib.mkOption {
                  type = lib.types.str;
                  description = "Pinned HuggingFace commit sha for this profile.";
                };
                exclude = lib.mkOption {
                  type = lib.types.listOf lib.types.str;
                  default = [ ];
                  description = "Glob patterns passed to `hf download --exclude`.";
                };
                environment = lib.mkOption {
                  type = lib.types.attrsOf lib.types.str;
                  default = { };
                  description = "Runtime environment defaults for this profile.";
                };
              };
            }
          );
          default = { };
          description = ''
            Model profiles keyed by profile name. Built-in profiles are loaded from
            `profiles.json`; entries here add new profiles or override individual
            fields of a built-in. A selected profile supplies defaults for
            `download.repo`, `download.revision`, `download.exclude`, `environment`,
            and selects the models subdirectory `<modelsBaseDir>/<modelProfile>`.
          '';
        };

        modelProfile = lib.mkOption {
          type = lib.types.str;
          default = defaultModelProfile;
          description = ''
            Model profile name from `services.halogenFlash.profiles`. Selects the
            profile's weights identity (`download.repo`, `download.revision`,
            `download.exclude`), its `environment` defaults, and the weights
            directory `<modelsBaseDir>/<modelProfile>`.

            Built-in profiles:
            ${lib.concatMapStrings (
              name:
              "\n  `${name}` — ${builtInProfiles.${name}.label}: ${builtInProfiles.${name}.repo} @ ${
                builtInProfiles.${name}.revision
              }"
            ) (builtins.attrNames builtInProfiles)}

            Explicit `download.*` and `environment` settings override the selected
            profile's defaults. Only one model profile is instantiated at a time,
            so port and GPU memory ownership stay exclusive.
          '';
        };

        user = lib.mkOption {
          type = lib.types.str;
          default = "root";
          description = ''
            User the systemd units (podman + weights ExecStartPre) run as.
            Default root: has CAP_DAC_OVERRIDE for /dev/kfd + /dev/dri and uses
            the system podman store, matching upstream's docker-compose.

            A non-root user means ROOTLESS podman: the container process runs as
            that uid, and the image lives in that user's podman storage
            (podmanHome) — it must be pulled BY that user, a root `podman pull`
            does not help. The user needs render/video group access for /dev/kfd
            + /dev/dri; the module handles linger, subuid/subgid range
            allocation and ownership of the effective models directory/podmanHome
            (tmpfiles).

            The weights sync unit always runs as root regardless of this option,
            because it has to restart the server units once a new tree lands.
            Files it writes are world-readable, so the service user reads them
            fine without owning them. For revision bumps that unit is started by
            `halogen-flash-weights.path` when the declared intent changes, not by
            the switch; switching `modelProfile` changes the sync unit's
            profile-derived paths and may run the initial fetch during activation
            (see `download.toVersionedDir`). The pull unit also runs as root so it
            can restart the role units after publishing the new image; it drops to
            `user` only for podman, because rootless image storage is per-user.
          '';
        };

        podmanHome = lib.mkOption {
          type = lib.types.str;
          default = "/var/lib/halogen";
          description = ''
            $HOME for the unit (only used when user != "root"): holds the user's
            podman storage (containers/ — image layers, reserve tens of GiB) and
            stray state files. Put it on a big volume; for a root run it is
            unused.
          '';
        };

        image = lib.mkOption {
          type = lib.types.str;
          default = imageDefault;
          description = ''
            Full container-image reference for the release build. The role units run
            one reference on purpose (with `pull.enable`, the constant local tag
            this reference is published into): an API older than the engine
            silently mis-routes requests (upstream issue #26).

            Prefer the digest-pinned form `name:tag@sha256:<digest>`. It is
            what makes `pull.enable` safe: the pull unit's offline fallback
            ("already in local storage") then means the same bytes rather than
            whatever a mutable tag last pointed at. The bump script in this repo
            writes the pinned form for you.

            With `pull.enable`, this reference is resolved by the pull unit from
            `${desiredImageFile}`; the role units run the constant
            local tag instead, so bumping the image does not rewrite or restart
            them. Without `pull.enable`, the image is used as-is in the role units
            and never fetched: bump this option, ${imagePullAs}, then
            restart.
          '';
        };

        pull = lib.mkOption {
          type = lib.types.submodule {
            options.enable = lib.mkEnableOption ''
              a background reconciler that pulls the image and retries on a timer
            '';
          };
          default = {
            enable = false;
          };
          description = ''
            ${pullIntro} The desired reference is written to
            `${desiredImageFile}` on activation; the pull unit reads
            it at run time, so an image bump changes only that intent file, not the
            unit text ${activationName} would restart. A path unit triggers
            the pull immediately on a change and a timer retries it.

            The pull unit also publishes the resolved bytes under the constant
            local tag (`localhost/halogen-flash-server:pinned`) the role units run,
            and restarts them once the tag moves (or an earlier hand-off did not
            complete). An image bump therefore leaves the role units byte-identical,
            so ${activationName} does not restart the server while the image
            downloads; it starts the server once the new bytes are local.
            ${pullRunAs}

            The unit retries three times (each pull attempt bounded), and still
            succeeds if the pull fails while the exact artifact is already in local
            storage, so a registry outage does not take the server down. Expected
            failures — registry unreachable, image not local, malformed intent,
            failed restart enqueue — exit 0 and are reported through
            `halogen_image_state` in `metricsTextfileDir` (`ok`, `pull_failed`,
            `restart_failed`, `config_failed`, `failed`), not through a failed unit.
            ${failureRationale} The timer retries until the image
            lands and the hand-off completes. Role units order after the pull
            (`After=`/`Wants=`, never `Requires=`), which gives a fresh host and an
            image bump the best chance of starting with the image already local;
            because the pull script exits 0 even when the registry is down, that
            ordering cannot cascade into a failed switch job. The role units' own
            `Restart=on-failure` keeps retrying on a cold host until the image
            lands.

            A hand-off marker at `${stateDir}/published-image-id` records
            `pending:<id>` while a restart is owed; deleting it while the tag is
            current reads as an adopted completed hand-off and issues no restart.
            `HALOGEN_STATE_DIR` and `HALOGEN_IMAGE_FILE` are internal test overrides,
            not supported knobs.

            Only enable this with a digest-pinned `image`; the module warns
            otherwise.
          '';
        };

        mode = lib.mkOption {
          type = lib.types.enum [
            "all"
            "split"
          ];
          default = "all";
          description = ''
            all: one container running engine + OpenAI front-end (the upstream
            quickstart shape); restarting reloads the active model profile's
            weights (Qwen3.8 ~115 GiB, Qwen4 ~41 GiB).

            split: two units on host networking, so an API restart costs no weight
            reload; only the API port is reachable from outside, the engine stays
            bound to loopback.
          '';
        };

        port = lib.mkOption {
          type = lib.types.port;
          default = 8731;
          description = "Host port of the OpenAI-compatible endpoint in all mode.";
        };

        enginePort = lib.mkOption {
          type = lib.types.port;
          default = 8730;
          description = "Engine port on host loopback in split mode (never published).";
        };

        modelsBaseDir = lib.mkOption {
          type = lib.types.str;
          default = "";
          example = "/opt/llm/halogen/models";
          apply =
            d:
            let
              stripTrailing =
                s:
                if s == "" || s == "/" then
                  s
                else if lib.hasSuffix "/" s then
                  stripTrailing (lib.removeSuffix "/" s)
                else
                  s;
            in
            stripTrailing d;
          description = ''
            Required base directory for the weights. The effective models
            directory is `<modelsBaseDir>/<modelProfile>`, so each profile has a
            private weight tree and switching profiles never shares or re-downloads
            another profile's weights. Trailing slashes are normalized away.

            With `download.toVersionedDir` (the default) the effective directory
            holds `versions/<revision>/` plus a `current` symlink, and the container
            mounts `current` as /models — so this path stays constant across weight
            bumps. Needs ~2x the weight size of headroom on a big volume during a
            bump (on llm01 that is /opt/llm).

            With versioning off it is the weight tree itself, exactly as
            `hf download <repo> --local-dir` writes it.
          '';
        };

        download = lib.mkOption {
          type = lib.types.submodule (
            { ... }: rec {
              options.enable = lib.mkEnableOption "fetching the weights with huggingface-hub";
              options.repo = lib.mkOption {
                type = lib.types.str;
                default = activeProfile.repo;
                description = "HuggingFace repo id: checkpoint, quality sidecar and tokenizer.";
              };
              options.revision = lib.mkOption {
                type = lib.types.str;
                default = activeProfile.revision;
                example = "cd24312f5c5e671659f538ed1f489120c658901f";
                description = ''
                  HuggingFace commit sha to pin the weights to. Defaults to the
                  active model profile's pinned revision so the weights are as
                  immutable as the image. Setting it to "" falls back to the active
                  model profile's revision in the versioned layout (the default). With
                  `download.toVersionedDir = false`, the unversioned `hf download`
                  omits `--revision` and floats on the repo's default branch, which
                  is dangerous: an upstream push would swap the model underneath a
                  digest-pinned image with no review and no rollback path, and may
                  not even match what that image expects.
                '';
              };
              options.toVersionedDir = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = ''
                  Fetch into the effective models directory under
                  `versions/<revision>/` and point its `current` sibling at the live
                  revision, instead of pulling straight into the effective models
                  directory.

                  Because the units mount `current`, a revision bump no longer
                  changes the server units at all. ${activationSubject} writes the selected
                  profile/revision intent to `${targetRevisionFile}` and
                  returns in seconds;
                  `halogen-flash-weights.path` then starts
                  `halogen-flash-weights.service`, which downloads the new tree
                  while the old server keeps serving, flips the symlink, and only
                  then restarts the server to load it. For revision bumps the
                  deploy never waits on the transfer, and the window where the
                  server is down is the weight load (minutes), not the full
                  weight-tree transfer (hours). Switching `modelProfile` changes the
                  profile-derived paths and defaults baked into the sync unit, so
                  the first switch to a profile can run that profile's initial
                  fetch during activation; later revision bumps for that profile
                  stay non-blocking.

                  Superseded versions are pruned BEFORE each fetch, so the volume
                  only ever needs room for two: the live tree and the one being
                  fetched. Roll back by writing the older revision to the intent
                  file as a `revision=<sha>` line (keeping the matching
                  `profile=<name>` line), or by pointing `current` at the older
                  tree, and let the path unit act.

                  Set false for the original behaviour (fetch into the effective
                  models directory in the role unit's ExecStartPre, which blocks
                  startup).
                '';
              };
              options.exclude = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                # Default comes from the active model profile. qwen38-flash-next
                # skips its unused w4b/ht43 checkpoints; qwen4-35b-a3b-ht4 currently
                # fetches everything. Override per host if a profile needs a
                # different set.
                default = activeProfile.exclude;
                description = ''
                  Glob patterns passed to `hf download --exclude`, naming files in the
                  weights repo that must never be fetched. Patterns apply against file
                  paths in the repo (`fnmatch`), not the mounted tree. The module
                  records the exclusions in the fetch-completion marker, so changing
                  them forces a fresh download of anything previously excluded; nothing
                  is deleted.
                '';
              };
            }
          );
          default = {
            enable = false;
            repo = activeProfile.repo;
            revision = activeProfile.revision;
            toVersionedDir = true;
            exclude = activeProfile.exclude;
          };
          description = ''
            When enabled, the weights are fetched with `hf download <repo>
            --revision <rev> --local-dir <dir>`: the first time it transfers
            the weights this model profile fetches (Qwen3.8 ~118 GiB, Qwen4 ~41 GiB; it
            resumes when interrupted), afterwards hf-hub re-verifies existing
            files and only fetches what changed. The container therefore never
            dials out.

            With `toVersionedDir = true` (default) that fetch runs in its own
            `halogen-flash-weights.service` oneshot, triggered by
            `halogen-flash-weights.path` when the declared intent changes. It prunes
            superseded versions first, then atomically flips the `current` symlink
            and restarts the server units. A revision change is therefore a deploy
            that returns immediately, a background download, and one short reload —
            and a failed download fails only the weights unit, never the deploy that
            requested it. Changing `modelProfile` changes the profile-derived paths
            and defaults in the sync unit, so the first switch to a profile can run
            that profile's initial fetch during activation; revision bumps for an
            active profile remain non-blocking.

            With `toVersionedDir = false` the fetch runs in the role unit's
            ExecStartPre, so the deploy that introduces a revision change is
            down for the whole transfer and needs a health-gate warmup window
            that can outlast it (see cominGitOps.healthGate.halogenWarmupSec
            downstream).

            When disabled, provision the directory yourself (`hf download ...
            --local-dir <modelsBaseDir>/<modelProfile>` by hand) — a plain
            `test -d` runs instead.
          '';
        };

        metricsTextfileDir = lib.mkOption {
          type = lib.types.str;
          default = metricsTextfileDir;
          example = "";
          description = ''
            Directory for the `halogen-weights.prom` and `halogen-image.prom`
            node_exporter textfiles, or "" to disable metric emission. The sync
            unit records the desired revision, the live revision, and its own state
            there at every transition. The pull unit records
            `halogen_image_desired_digest_info` and
            `halogen_image_state{state="ok|pull_failed|restart_failed|config_failed|failed"}`.

            This exists because a decoupled fetch can fail long after the deploy
            that requested it reported success; without this the failure is
            invisible to monitoring. The directory must be one node_exporter
            actually reads -- enabling the textfile collector is the host's job,
            not this module's.
          '';
        };

        enableVision = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Set HALOGEN_VISION_TOWER to the vision sidecar inside the mounted
            tree so images are accepted on /v1. The engine wants a PATH (it
            names the file it found, e.g. /models/qwen38-flash-next-vision.hgn);
            the sidecar must have been downloaded with the weights. Off by
            default: a text-only server is byte-identical to a build without any
            of it and allocates nothing for it.
          '';
        };

        environment = lib.mkOption {
          type = lib.types.attrsOf lib.types.str;
          default = { };
          description = ''
            Extra HALOGEN_* variables passed with -e. The active model profile's
            `environment` defaults are merged in first; keys set here override them.
            Profile defaults are for model-specific requirements only: do not copy
            shipped defaults here, because a stale override silently wins once the
            image changes. See the upstream docs/FLAGS.md for what each one costs.
          '';
        };

        extraRunArgs = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Additional raw `podman run` arguments, appended last.";
        };
      };
    };
}
