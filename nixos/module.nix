# NixOS deployment for peonist-ai/halogen-flash-server.
#
# Runs the release image (engine + OpenAI front-end, one tag) under Podman,
# following upstream's own container contract (see their docker-compose.yml):
#   --device /dev/kfd --device /dev/dri  ROCm access to the iGPU (GTT memory)
#   --group-add keep-groups              podman extension: pass GID memberships through
#   --ipc=host                           load-bearing; no shm_size substitutes for it
#   --ulimit memlock=-1:-1
# The weights are NOT fetched from inside the container: this module either
# uses a pre-provisioned directory or runs `hf download` (the hf-hub CLI is
# idempotent and resumes/re-verifies), so the models volume can be read-only
# and a deployed server makes no outbound connections.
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

  # Built-in model profiles are structured data so the bump tooling and the
  # module read the same source instead of grepping Nix source. Consumers can
  # add or override profiles through `services.halogenFlash.profiles`.
  builtInProfiles = builtins.fromJSON (builtins.readFile ./profiles.json);
  defaultModelProfile = "qwen38-flash-next";

  unknownProfileMessage = "services.halogenFlash.modelProfile: unknown profile `${cfg.modelProfile}`; available: ${lib.concatStringsSep ", " (builtins.attrNames cfg.profiles)}.";

  allProfiles = cfg.profiles;
  activeProfile =
    if allProfiles ? ${cfg.modelProfile} then
      allProfiles.${cfg.modelProfile}
    else
      throw unknownProfileMessage;

  # The required base directory; the effective weights path is per profile,
  # so two profiles never share a weight tree.
  modelsBaseDir = if cfg.modelsBaseDir == "/" then "" else cfg.modelsBaseDir;
  modelsDir = "${modelsBaseDir}/${cfg.modelProfile}";

  # Profile defaults are always active; explicit host environment keys win.
  effectiveEnvironment = activeProfile.environment // cfg.environment;

  # Rootless runs need the setuid newuidmap/newgidmap: plain pkgs.podman
  # bundles crun/passt/etc. next to its binary, but the uid-mapping helpers
  # must be the system's setuid wrappers. virtualisation.podman.package is
  # exactly that (it bakes /run/wrappers into the helper lookup — same store
  # path as the host's own podman when it is enabled, so no rebuild).
  podmanPkg = if cfg.user != "root" then config.virtualisation.podman.package else pkgs.podman;

  # The versioned layout only exists when the module is the one fetching. With
  # downloads off the operator owns modelsDir outright, so mount it directly
  # and keep the pre-versioning behaviour byte-for-byte.
  versionedActive = cfg.download.enable && cfg.download.toVersionedDir;

  versionsDir = "${modelsDir}/versions";
  currentLink = "${modelsDir}/current";
  targetRevision =
    if cfg.download.revision != "" then cfg.download.revision else activeProfile.revision;

  # What the container actually mounts as /models. Constant under the
  # versioned layout (that constancy is the whole point); the raw base dir
  # otherwise.
  mountSource = if versionedActive then currentLink else modelsDir;

  # Units that read the weights tree, and therefore have to be restarted when
  # the symlink flips. Names are spelled out rather than derived from mkRoleUnit
  # so the restart target is obvious in the generated unit.
  roleUnitNames =
    if cfg.mode == "all" then
      [ "halogen-flash" ]
    else
      [
        "halogen-flash-engine"
        "halogen-flash-api"
      ];

  # Fetch the pinned revision, prune what it displaced, then move the server
  # onto it. Runs as root: it must be able to restart the server units, and
  # the weight files it writes are world-readable, so the service user reads
  # them without owning them.
  weightsSyncScript = pkgs.writeShellScript "halogen-weights-sync" ''
    set -eu

    baseDir=${lib.escapeShellArg modelsBaseDir}
    modelsDir=${lib.escapeShellArg modelsDir}
    versionsDir=${lib.escapeShellArg versionsDir}
    currentLink=${lib.escapeShellArg currentLink}
    repo=${lib.escapeShellArg cfg.download.repo}
    targetRevisionFile=/etc/halogen-flash/target-revision
    hf=${pkgs.python3Packages.huggingface-hub}/bin/hf
    systemctl=${pkgs.systemd}/bin/systemctl
    restartUnits=${lib.escapeShellArg (lib.concatMapStringsSep " " (u: u + ".service") roleUnitNames)}
    excludeArgs=( ${lib.escapeShellArgs cfg.download.exclude} )
    excludeFlags=()
    for _p in "''${excludeArgs[@]}"; do excludeFlags+=( --exclude "$_p" ); done
    exclusionsStr=${lib.escapeShellArg (lib.concatStringsSep "|" cfg.download.exclude)}

    textfileDir=${lib.escapeShellArg cfg.metricsTextfileDir}
    write_metric() {
      # Empty dir means metrics disabled on this host.
      [ -n "$textfileDir" ] || return 0
      mkdir -p "$textfileDir"
      {
        printf 'halogen_weights_desired_revision_info{revision="%s"} 1\n' "''${revision:-unknown}"
        printf 'halogen_weights_current_revision_info{revision="%s"} 1\n' "''${active:-none}"
        printf 'halogen_weights_state{state="%s"} 1\n' "$1"
      } > "$textfileDir/halogen-weights.prom.tmp.$$"
      mv "$textfileDir/halogen-weights.prom.tmp.$$" "$textfileDir/halogen-weights.prom"
    }

    # Emit one shell-safe single-quoted word for the operator commands below.
    shellQuote() {
      local s="$1" q="'"
      s="''${s//"$q"/"$q\\$q$q"}"
      printf "'%s'" "$s"
    }

    # Installed before anything can fail, so a failure that happens before the
    # intent file is even readable still publishes `failed` instead of leaving a
    # previous run's `complete` on the wire while the unit churns. The success
    # paths below clear the trap so they are not overwritten on the way out.
    trap 'write_metric failed' EXIT

    # The revision is run-time state, not build-time text: baking it into the
    # script made every bump rewrite the unit's ExecStart path, which is exactly
    # the restart we are trying to avoid. The intent file also carries the
    # profile name so switching between profiles with the same revision still
    # changes the watched file and starts this unit.
    if [ ! -r "$targetRevisionFile" ]; then
      echo "halogen-weights: $targetRevisionFile not readable; nothing to do" >&2
      exit 1
    fi
    # An old unit definition can be triggered against a new intent before
    # switch-to-configuration reloads it. It must not fetch another profile's
    # intent into its own tree; defer to the reloaded unit instead.
    intentProfile="$(sed -n 's/^profile=//p' "$targetRevisionFile" | tr -d '[:space:]')"
    if [ -n "$intentProfile" ] && [ "$intentProfile" != ${lib.escapeShellArg cfg.modelProfile} ]; then
      echo "halogen-weights: intent is for profile '$intentProfile'; this unit owns profile '${cfg.modelProfile}'; refusing to fetch and deferring to the reloaded unit" >&2
      exit 1
    fi
    revision="$(sed -n 's/^revision=//p' "$targetRevisionFile" | tr -d '[:space:]')"
    if [ -z "$revision" ]; then
      echo "halogen-weights: $targetRevisionFile has no revision; refusing to guess" >&2
      exit 1
    fi
    targetDir="$versionsDir/$revision"

    # The symlink is the single source of truth for what is live: the running
    # container has whatever it pointed at bind-mounted, and that binding
    # survives the link being flipped underneath it.
    active=""
    if [ -L "$currentLink" ]; then
      active="$(basename "$(readlink "$currentLink")")"
    fi

    if [ "$active" = "$revision" ] && [ -d "$targetDir" ]; then
      echo "halogen-weights: revision $revision already active, nothing to do"
      trap - EXIT
      write_metric complete
      exit 0
    fi

    # One-time migration guard. A pre-versioning install left the .hgn files
    # flat in the old modelsDir (now the base dir), and earlier releases kept
    # the versioned tree directly under that base dir. Nothing on those trees
    # says which profile/revision they belong to, and fetching a second copy
    # would need double the volume, so refuse and let a human decide rather
    # than silently filling the disk.
    hasFlatWeights() {
      local dir="$1" f
      [ -n "$dir" ] || return 1
      for f in "$dir"/*.hgn; do
        [ -f "$f" ] && return 0
      done
      return 1
    }

    hasLegacyBaseTree() {
      [ -n "$baseDir" ] || return 1
      # A symlink at base/current is always the old layout, even when the
      # selected profile happens to be named `current` (handled as a collision
      # below). A base/versions directory is legacy unless it is this profile's
      # own directory (profile named `versions`).
      [ -L "$baseDir/current" ] && return 0
      if [ "$baseDir/versions" != "$modelsDir" ] \
        && [ -d "$baseDir/versions" ] \
        && [ -n "$(ls -A "$baseDir/versions" 2>/dev/null)" ]; then
        # A profile literally named `versions` owns $baseDir/versions with its
        # own versions/ child and current symlink; that is another profile's
        # private tree, not the legacy base-level layout. An empty directory is
        # neither (e.g. tmpfiles' modelsDir for that profile, or an old aborted
        # mkdir), so do not refuse on it.
        if [ ! -L "$baseDir/versions/current" ] && [ ! -d "$baseDir/versions/versions" ]; then
          return 0
        fi
      fi
      return 1
    }

    refuseProfileCollision() {
      echo "halogen-weights: profile '${cfg.modelProfile}' uses $modelsDir, which collides with the legacy base-level weights layout under $baseDir." >&2
      echo "halogen-weights: refusing to rewrite a colliding tree. Rename the profile, or move the legacy weights to a non-colliding profile directory manually." >&2
      exit 1
    }

    if [ ! -L "$currentLink" ]; then
      if [ -n "$baseDir" ] && {
        { [ "$modelsDir" = "$baseDir/current" ] && [ -L "$baseDir/current" ]; } ||
        { [ "$modelsDir" = "$baseDir/versions" ] && [ -d "$baseDir/versions" ] && [ -n "$(ls -A "$baseDir/versions" 2>/dev/null)" ]; } ||
        { [ "$modelsDir" = "$baseDir/tokenizer" ] && hasFlatWeights "$baseDir"; };
      }; then
        refuseProfileCollision
      fi
      legacyFlatDir=""
      if hasFlatWeights "$modelsDir"; then
        legacyFlatDir="$modelsDir"
      elif hasFlatWeights "$baseDir"; then
        legacyFlatDir="$baseDir"
      fi
      if [ -n "$legacyFlatDir" ]; then
        targetQ="$(shellQuote "$targetDir")"
        flatQ="$(shellQuote "$legacyFlatDir")"
        flatTokQ="$(shellQuote "$legacyFlatDir/tokenizer")"
        flatCacheQ="$(shellQuote "$legacyFlatDir/.cache")"
        flatCacheDotQ="$(shellQuote "$legacyFlatDir/.cache/.")"
        modelsQ="$(shellQuote "$modelsDir")"
        modelsCacheQ="$(shellQuote "$modelsDir/.cache")"
        modelsCacheSlashQ="$(shellQuote "$modelsDir/.cache/")"
        currentQ="$(shellQuote "$currentLink")"
        echo "halogen-weights: legacy flat weights in $legacyFlatDir and no 'current' symlink." >&2
        echo "halogen-weights: refusing to fetch a duplicate weights copy. Pick one:" >&2
        echo "  a) if those files ARE revision $revision:" >&2
        echo "       systemctl stop ${
          lib.concatMapStringsSep " " (u: u + ".service") roleUnitNames
        }" >&2
        echo "       mkdir -p $targetQ" >&2
        echo "       mv $flatQ/*.hgn $targetQ/" >&2
        echo "       [ ! -d $flatTokQ ] || mv $flatTokQ $targetQ/" >&2
        echo "       if [ -d $flatCacheQ ] && [ $flatQ != $modelsQ ]; then mkdir -p $modelsCacheQ; cp -a $flatCacheDotQ $modelsCacheSlashQ && rm -rf $flatCacheQ; fi" >&2
        echo "       ln -sfn $targetQ $currentQ" >&2
        echo "     then re-run this unit; the moved tree is used as revision $revision." >&2
        echo "  b) or delete them and let this unit fetch a fresh copy." >&2
        exit 1
      fi

      if hasLegacyBaseTree; then
        if [ "$modelsDir" = "$baseDir/versions" ] || [ "$modelsDir" = "$baseDir/current" ]; then
          refuseProfileCollision
        fi
        baseVersionsQ="$(shellQuote "$baseDir/versions")"
        modelsVersionsQ="$(shellQuote "$modelsDir/versions")"
        baseCacheQ="$(shellQuote "$baseDir/.cache")"
        baseCacheDotQ="$(shellQuote "$baseDir/.cache/.")"
        modelsCacheQ="$(shellQuote "$modelsDir/.cache")"
        modelsCacheSlashQ="$(shellQuote "$modelsDir/.cache/")"
        revisionPlaceholderQ="$(shellQuote "$modelsDir/versions/<revision>")"
        targetCurrentQ="$(shellQuote "$modelsDir/current")"
        oldCurrentQ="$(shellQuote "$baseDir/current")"
        echo "halogen-weights: legacy versioned weights found directly under $baseDir (current/versions) and no 'current' symlink at $currentLink." >&2
        echo "halogen-weights: profiles now use private weight trees; refusing to fetch a duplicate weights copy." >&2
        echo "halogen-weights: move the existing tree under '$modelsDir', then re-run this unit:" >&2
        echo "  a) if the existing tree belongs to profile '${cfg.modelProfile}':" >&2
        echo "       systemctl stop ${
          lib.concatMapStringsSep " " (u: u + ".service") roleUnitNames
        }" >&2
        echo "       mkdir -p $modelsVersionsQ" >&2
        echo "       [ ! -d $baseVersionsQ ] || mv $baseVersionsQ/* $modelsVersionsQ/" >&2
        echo "       rmdir $baseVersionsQ 2>/dev/null || true" >&2
        echo "       if [ -d $baseCacheQ ]; then mkdir -p $modelsCacheQ; cp -a $baseCacheDotQ $modelsCacheSlashQ && rm -rf $baseCacheQ; fi" >&2
        echo "       ln -sfn $revisionPlaceholderQ $targetCurrentQ" >&2
        echo "       rm -f $oldCurrentQ" >&2
        echo "     (<revision> is the basename of the old '$baseDir/current' target if that symlink exists, otherwise the existing version directory matching the declared revision $revision)" >&2
        echo "  b) or move/delete the old tree and let this unit fetch a fresh copy." >&2
        exit 1
      fi
    fi

    # Only create it after the guards: their remediation must not race an
    # already-present profile versions/ directory and nest the moved tree.
    mkdir -p "$versionsDir"

    # Free the space BEFORE the fetch: keep only the tree the live server is
    # using, drop every other version. This also clears a half-fetched tree
    # left behind by an aborted run, so a retry never stacks on a partial.
    # Result: at most two versions on disk, the live one plus this fetch.
    for d in "$versionsDir"/*; do
      [ -d "$d" ] || continue
      name="$(basename "$d")"
      if [ "$name" != "$active" ] && [ "$name" != "$revision" ]; then
        echo "halogen-weights: pruning superseded version $d"
        rm -rf "$d"
      fi
    done

    markerFile="$targetDir/.halogen-weights-complete"
    expectedMarker="rev=$revision|excl=$exclusionsStr"
    alreadyComplete="false"
    if [ -d "$targetDir" ]; then
      if [ -f "$markerFile" ]; then
        read -r firstLine < "$markerFile"
        if [ "$firstLine" = "$expectedMarker" ]; then
          echo "halogen-weights: $targetDir complete (rev=$revision, excl=$exclusionsStr); linking and restarting"
          alreadyComplete="true"
        else
          echo "halogen-weights: $targetDir exists but exclusions/revision changed; will fetch (resumes from existing files)"
        fi
      else
        # Legacy / interrupted tree with no marker: adopt it (write marker)
        # rather than re-fetching a complete tree. A missing file in the tree
        # is handled by hf download (re-verifies); only exclusions that were
        # previously absent can be added now without deleting anything.
        echo "halogen-weights: $targetDir present without marker; adopting as complete (rev=$revision)"
        echo "$expectedMarker" > "$markerFile"
        alreadyComplete="true"
      fi
    fi

    if [ "$alreadyComplete" = "false" ]; then
      write_metric fetching
      echo "halogen-weights: fetching $repo @ $revision into $targetDir"
      "$hf" download "$repo" --revision "$revision" --local-dir "$targetDir" "''${excludeFlags[@]}"

      # Write the completion marker immediately after the fetch succeeds,
      # before the symlink flip. This means a failed/superseded fetch (e.g.
      # disk full, interrupted download with partial dir) never writes the
      # marker, so the next run sees the partial and resumes (re-fetches the
      # missing pieces) rather than trusting an incomplete tree.
      echo "$expectedMarker" > "$markerFile"
    fi

    # Atomic swap. `ln -sf` onto an existing symlink-to-a-directory follows
    # the link and creates the new one INSIDE it; rename(2) over the link
    # replaces the link itself, so stage under a temp name and move.
    tmpLink="$currentLink.new.$$"
    ln -s "$targetDir" "$tmpLink"
    mv -T "$tmpLink" "$currentLink"
    echo "halogen-weights: $currentLink -> $targetDir"
    trap - EXIT

    # The new tree is on disk and linked; now it is safe to move the server
    # onto it. try-restart so a host that has the unit masked does not fail
    # the sync.
    if [ -n "$restartUnits" ]; then
      echo "halogen-weights: restarting $restartUnits to load $revision"
      # The bump is only actually deployed once the server runs on the new tree.
      # try-restart exits 0 even for a unit that fails to come back, so the
      # outcome is checked rather than publishing `complete` over a dead server.
      "$systemctl" try-restart $restartUnits || {
        echo "halogen-weights: restart of $restartUnits failed" >&2
        write_metric restart_failed
        exit 1
      }
      for _u in $restartUnits; do
        if ! "$systemctl" is-active --quiet "$_u"; then
          echo "halogen-weights: $_u is not active after the restart" >&2
          write_metric restart_failed
          exit 1
        fi
      done
    fi
    write_metric complete

    # A bump that landed while this fetch was running is not silently dropped.
    # The path unit activates this service with StartUnit, which is a no-op while
    # it is already activating, so without this the newer intent would not be
    # picked up until the next change or a reboot. Exiting non-zero lets the
    # restart policy run the reconciler against the new intent.
    if [ -r "$targetRevisionFile" ]; then
      _now="$(sed -n 's/^revision=//p' "$targetRevisionFile" | tr -d '[:space:]')"
      if [ -n "$_now" ] && [ "$_now" != "$revision" ]; then
        echo "halogen-weights: intent moved to $_now mid-run; requeueing" >&2
        write_metric superseded
        exit 1
      fi
    fi
  '';

  weightsPreCheck =
    if versionedActive then
      # The sync unit owns the fetch. The role unit only refuses to start on
      # a missing tree — without this podman happily creates an empty bind
      # source and serves a model that is not there.
      "${pkgs.coreutils}/bin/test -d '${currentLink}'"
    else if cfg.download.enable then
      # Unversioned: download straight into modelsDir on every start.
      # First start transfers ~118 GiB (resumes when interrupted); later
      # starts re-verify existing files and only fetch what changed. With
      # `revision` set, hf fetches that exact commit instead of the floating
      # default branch.
      let
        revArg = lib.optionalString (cfg.download.revision != "") " --revision '${cfg.download.revision}'";
        excludeFlags = lib.concatMapStringsSep " " (
          p: "--exclude ${lib.escapeShellArg p}"
        ) cfg.download.exclude;
      in
      "${pkgs.python3Packages.huggingface-hub}/bin/hf download ${cfg.download.repo}${revArg}${
        lib.optionalString (cfg.download.exclude != [ ]) " ${excludeFlags}"
      } --local-dir '${modelsDir}'"
    else
      "${pkgs.coreutils}/bin/test -d '${modelsDir}'";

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
    [
      "--name"
      "halogen-flash-${roleName}"
      "--rm"
      # Take over a container left by a previous run instead of failing to
      # start. Without this the unit is permanently wedged by its own name:
      # `podman run` exits 125 with "the container name ... is already in use"
      # and Restart=on-failure loops on that forever.
      #
      # Not hypothetical. On 2026-10-19 a deploy restarted the unit; podman
      # exited on the stop signal but the container kept running under conmon
      # (rootless podman falls back to --cgroup-manager=cgroupfs, so the
      # container is outside this unit's cgroup and KillMode cannot reach it).
      # The survivor held the name, every subsequent start failed, and llm01
      # was down ~19 min until the container was removed by hand.
      "--replace"
      # Upstream contract — keep in sync with their docker-compose.yml. The
      # seccomp escape is load-bearing: ROCm's syscall surface (kfd ioctls,
      # large mappings) trips the default profile, and their README ships it
      # on every invocation.
      "--device"
      "/dev/kfd"
      "--device"
      "/dev/dri"
      "--group-add"
      "keep-groups"
      "--security-opt"
      "seccomp=unconfined"
      "--ipc=host"
      "--ulimit"
      "memlock=-1:-1"
      # Holds checkpoint + quality sidecar + tokenizer/; read-only, and every
      # role reads it (the API needs the tokenizer). Under the versioned
      # layout this is the `current` symlink, so the source path never moves
      # across a weights bump.
      "-v"
      "${mountSource}:/models:ro"
      # Upstream's HALOGEN_TOKENIZER default points at /tokenizer — a second
      # mount in their examples. Ours is the same tree; mount it where the
      # image expects it (harmless if the image already looks at
      # /models/tokenizer).
      "-v"
      "${mountSource}/tokenizer:/tokenizer:ro"
    ]
    # All modes run on the host network (upstream's split topology): the
    # engine binds the host's loopback (HALOGEN_BIND default 127.0.0.1,
    # never published) and the API binds 0.0.0.0 on the published port.
    # Host networking also avoids pasta's published-port address selection,
    # which binds -p forwards only on loopback + the pasta interface — a LAN
    # client then gets timeouts even with the firewall port open.
    ++ [ "--network=host" ]
    ++ (lib.optionals (cfg.mode == "split" && roleName == "api") [
      "-e"
      "HALOGEN_ENGINE=127.0.0.1:${toString cfg.enginePort}"
    ])
    ++ lib.concatMap (k: [
      "-e"
      "${k}=${extraEnv.${k}}"
    ]) (lib.attrNames extraEnv)
    # raw pass-through, appended last so it can override anything above
    ++ cfg.extraRunArgs;

  # Quote one argv element for a systemd ExecStart line (systemd splits on
  # unquoted spaces; inside double quotes it honors \\" and \\, and needs %
  # doubled to escape specifier expansion). nixpkgs has no ready-made helper
  # for this, so keep a local one.
  sysdArg =
    a:
    if builtins.match "[A-Za-z0-9_@+=:,./-]*" a != null then
      a
    else
      "\"${lib.replaceStrings [ "\\" "\"" "%" ] [ "\\\\" "\\\"" "%%" ] a}\"";

  # A digest-pinned reference (name:tag@sha256:...) names immutable bytes;
  # a bare tag does not. Split the two so the pull unit can verify local
  # presence against the digest instead of trusting a tag that may have
  # moved since it was reviewed.
  imageParts =
    let
      parts = builtins.match "(.*)@(sha256:[0-9a-f]{64})" cfg.image;
    in
    if parts != null then
      {
        ref = builtins.elemAt parts 0;
        digest = builtins.elemAt parts 1;
      }
    else
      {
        ref = cfg.image;
        digest = "";
      };

  # The reference the ROLE units run. Deliberately not `cfg.image`: naming the
  # reviewed digest there puts it in the role unit's ExecStart, and
  # switch-to-configuration restarts any unit whose generated text changed. The
  # pull unit resolves the desired image, publishes it under this constant tag,
  # and restarts the role units once the bytes are local, so the outage is the
  # weight load only. Same shape as `current` for the weights tree.
  localImage = "localhost/halogen-flash-server:pinned";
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

  # Pull the pinned image, but never let a dead registry take the server or
  # the deploy down. If the pull fails and the exact artifact is already in
  # local storage, those are the same bytes we would have pulled, so succeed
  # anyway. With a digest-pinned `image` that equivalence is provable; with a
  # bare tag it is a guess, which is what the `pull` warning is about.
  #
  # This unit deliberately exits 0 for every expected outcome (success, local
  # fallback, registry failure, malformed intent) and records the real state in
  # `halogen_image_state`. systemd's switch-to-configuration counts any failed
  # unit job or any unit left in failed/auto-restart state at the end of the
  # switch as exit 4, so exiting non-zero here turns a self-healing registry
  # blip into a failed deploy (issue #84). A timer retries instead of systemd
  # Restart=, which would leave the unit failed/auto-restarting and re-enter
  # that same exit-4 path.
  pullScript = ''
    set -u

    # Rootless podman keeps images in the service user's storage, so the pull
    # and tag must run as that user; the restart needs root. This unit is
    # therefore root and drops for podman only. As root the drop prefix is empty.
    podman() {
      ${lib.optionalString (cfg.user != "root")
        ''${pkgs.util-linux}/bin/runuser -u "$HALOGEN_SERVICE_USER" -- ${pkgs.coreutils}/bin/env HOME="$HOME" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" ''
      }${podmanPkg}/bin/podman "$@"
    }
    podman_pull() {
      ${lib.optionalString (cfg.user != "root")
        ''${pkgs.util-linux}/bin/runuser -u "$HALOGEN_SERVICE_USER" -- ${pkgs.coreutils}/bin/env HOME="$HOME" XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" ''
      }${pkgs.coreutils}/bin/timeout 300 ${podmanPkg}/bin/podman "$@"
    }

    sleepBin="${pkgs.coreutils}/bin/sleep"
    grepBin="${pkgs.gnugrep}/bin/grep"
    systemctl="${pkgs.systemd}/bin/systemctl"
    restartUnits=${lib.escapeShellArg (lib.concatMapStringsSep " " (u: u + ".service") roleUnitNames)}

    imageFile=''${HALOGEN_IMAGE_FILE:-/etc/halogen-flash/desired-image}
    stateDir=''${HALOGEN_STATE_DIR:-/var/lib/halogen-flash}
    markerFile="$stateDir/published-image-id"
    pulledFile="$stateDir/pulled-image"

    textfileDir=${lib.escapeShellArg cfg.metricsTextfileDir}
    metricPublished=""
    write_metric() {
      [ -n "$textfileDir" ] || return 0
      mkdir -p "$textfileDir"
      {
        if [ -n "''${digest:-}" ]; then
          printf 'halogen_image_desired_digest_info{digest="%s"} 1\n' "$digest"
        fi
        printf 'halogen_image_state{state="%s"} 1\n' "$1"
      } > "$textfileDir/halogen-image.prom.tmp.$$"
      mv "$textfileDir/halogen-image.prom.tmp.$$" "$textfileDir/halogen-image.prom"
      metricPublished="$1"
    }

    # Exit 0 on both normal exit and unexpected shell errors: the timer owns
    # retries, and a non-zero exit here is what fails a switch. Explicit states
    # above set metricPublished, so the trap only fills in the generic failed
    # state for a run that died before it could report.
    trap 'if [ -z "$metricPublished" ]; then write_metric failed; fi; exit 0' EXIT
    trap 'exit 0' TERM

    image=""
    digest=""
    if [ ! -r "$imageFile" ]; then
      echo "halogen-flash: cannot read $imageFile" >&2
      write_metric config_failed
      exit 0
    fi
    while IFS='=' read -r key value; do
      case "$key" in
        image) image="$value" ;;
        digest) digest="$value" ;;
      esac
    done < "$imageFile"
    if [ -z "$image" ]; then
      echo "halogen-flash: $imageFile has no image= line" >&2
      write_metric config_failed
      exit 0
    fi

    digest_is_local() {
      [ -n "$digest" ] || return 1
      podman images --digests --format '{{.Digest}}' | "$grepBin" -qxF "$digest"
    }

    pulledAlready=0
    # Skip the pull only when the exact desired reference resolves locally.
    # A digest that merely appears elsewhere in local storage (for example
    # under the local tag or another repository) cannot satisfy the publish
    # step's `podman image exists "$image"` check, so it must not skip the
    # pull: doing so would wedge the reconciler on pull_failed forever.
    if [ -n "$digest" ] && podman image exists "$image"; then
      echo "halogen-flash: pinned image for $image is already in local storage"
      pulledAlready=1
    elif [ -z "$digest" ] && [ -r "$pulledFile" ] && [ "$(cat "$pulledFile")" = "$image" ] \
         && podman image exists "$image"; then
      echo "halogen-flash: $image already pulled and present locally"
      pulledAlready=1
    fi

    if [ "$pulledAlready" -ne 1 ]; then
      attempts=3
      n=1
      pulled=0

      while [ "$n" -le "$attempts" ]; do
        if podman_pull pull --quiet "$image"; then
          echo "halogen-flash: pulled $image"
          pulled=1
          break
        fi
        echo "halogen-flash: pull attempt $n/$attempts failed for $image" >&2
        n=$((n + 1))
        if [ "$n" -le "$attempts" ]; then "$sleepBin" 15; fi
      done

      if [ "$pulled" -ne 1 ]; then
        if [ -n "$digest" ]; then
          if digest_is_local; then
            echo "halogen-flash: pull failed, pinned digest already in local storage"
          else
            echo "halogen-flash: pull failed and $image is not available locally" >&2
            write_metric pull_failed
            exit 0
          fi
        elif podman image exists "$image"; then
          echo "halogen-flash: pull failed, tag already in local storage (mutable tag: not necessarily current)" >&2
        else
          echo "halogen-flash: pull failed and $image is not available locally" >&2
          write_metric pull_failed
          exit 0
        fi
      fi
    fi

    # Publish the pinned bytes under the constant tag the role units run.
    pinnedId=""
    if podman image exists "$image"; then
      pinnedId="$(podman image inspect --format '{{.Id}}' "$image")"
    fi
    if [ -z "$pinnedId" ]; then
      echo "halogen-flash: $image is not in local storage; cannot publish $HALOGEN_LOCAL_IMAGE" >&2
      write_metric pull_failed
      exit 0
    fi
    previousId=""
    if podman image exists "$HALOGEN_LOCAL_IMAGE"; then
      previousId="$(podman image inspect --format '{{.Id}}' "$HALOGEN_LOCAL_IMAGE")"
    fi
    if [ "$previousId" != "$pinnedId" ]; then
      if ! podman tag "$pinnedId" "$HALOGEN_LOCAL_IMAGE"; then
        echo "halogen-flash: could not tag $pinnedId as $HALOGEN_LOCAL_IMAGE" >&2
        write_metric pull_failed
        exit 0
      fi
    fi

    mkdir -p "$stateDir"
    if ! printf '%s\n' "$image" > "$pulledFile"; then
      echo "halogen-flash: could not record $pulledFile; timer fast paths will fall back to inspecting storage" >&2
    fi

    # A hand-off fails recoverably only if the restart is retried even when the
    # tag already matches the new image. Three states: <id> completed,
    # pending:<id> restart owed, absent adopted as completed (a host updating
    # the module has a live server already on the tag, and restarting it is the
    # weight-load outage this indirection exists to avoid).
    published=""
    if [ -r "$markerFile" ]; then
      published="$(cat "$markerFile")"
    fi
    if [ "$previousId" = "$pinnedId" ] && { [ "$published" = "$pinnedId" ] || [ -z "$published" ]; }; then
      echo "halogen-flash: $HALOGEN_LOCAL_IMAGE already names $image and the role units already restarted onto it; server left alone"
      write_metric ok
      exit 0
    fi
    echo "halogen-flash: $HALOGEN_LOCAL_IMAGE -> $image"

    if [ -n "$restartUnits" ]; then
      # try-restart never starts a server that is down (on boot the role unit is
      # still queued behind this one and starts on localImage itself). --no-block
      # avoids waiting on a job the switch transaction is itself running.
      if ! printf 'pending:%s\n' "$pinnedId" > "$markerFile"; then
        echo "halogen-flash: could not write $markerFile; a failed hand-off will not be retried" >&2
      fi
      echo "halogen-flash: restarting $restartUnits to load the new image"
      if ! "$systemctl" try-restart --no-block $restartUnits; then
        echo "halogen-flash: restart of $restartUnits failed" >&2
        write_metric restart_failed
        exit 0
      fi
    fi
    if ! printf '%s\n' "$pinnedId" > "$markerFile"; then
      echo "halogen-flash: could not record the completed hand-off in $markerFile; the next timer tick may restart once more" >&2
    fi
    write_metric ok
    exit 0
  '';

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
      # Stop path — see the header note. The container is outside this unit's
      # cgroup under rootless podman, so systemd's own kill cannot reach it and
      # these podman-mediated directives are the only thing that does.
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
      ExecStop = "-${podmanPkg}/bin/podman stop -t 30 --ignore halogen-flash-${roleName}";
      ExecStopPost = "-${podmanPkg}/bin/podman rm -f --ignore halogen-flash-${roleName}";
      # Bounds ExecStop + ExecStopPost together. Explicit rather than inherited
      # so the relationship to the `-t 30` drain above stays visible if anyone
      # raises that timeout.
      TimeoutStopSec = "60";
      # systemd splits ExecStart itself (no shell): flag/value pairs stay
      # separate argv elements, each through sysdArg so paths/env values with
      # spaces survive. (escapeShellArgs was wrong here: it quotes per element
      # for a shell, producing one-argv "--name foo".)
      ExecStart =
        let
          argv = roleArgs roleName ++ [
            runImage
            roleName
          ];
        in
        "${podmanPkg}/bin/podman run ${lib.concatMapStringsSep " " sysdArg argv}";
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
  ];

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
      default = "ghcr.io/peonist-ai/halogen-flash-server:0.23.12@sha256:e5ed3f95d1ce493d781e028fb04af706e2f13f1c2a73291efc854c4c29d0b36f";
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
        `/etc/halogen-flash/desired-image`; the role units run the constant
        local tag instead, so bumping the image does not rewrite or restart
        them. Without `pull.enable`, the image is used as-is in the role units
        and never fetched: bump this option, `podman pull` it as `user`, then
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
        When enabled, `halogen-flash-pull.service` pulls `image` as `user` —
        which matters for rootless setups, where a root `podman pull` would
        land in the wrong store. The desired reference is written to
        `/etc/halogen-flash/desired-image` on activation; the pull unit reads
        it at run time, so an image bump changes only that intent file, not the
        unit text switch-to-configuration would restart. A path unit triggers
        the pull immediately on a change and a timer retries it.

        The pull unit also publishes the resolved bytes under the constant
        local tag (`localhost/halogen-flash-server:pinned`) the role units run,
        and restarts them once the tag moves (or an earlier hand-off did not
        complete). An image bump therefore leaves the role units byte-identical,
        so switch-to-configuration does not restart the server while the image
        downloads; it starts the server once the new bytes are local. The pull
        unit runs as root to issue that restart and drops to `user` for podman.

        The unit retries three times (each pull attempt bounded), and still
        succeeds if the pull fails while the exact artifact is already in local
        storage, so a registry outage does not take the server down. Expected
        failures — registry unreachable, image not local, malformed intent,
        failed restart enqueue — exit 0 and are reported through
        `halogen_image_state` in `metricsTextfileDir` (`ok`, `pull_failed`,
        `restart_failed`, `config_failed`, `failed`), not through a failed unit.
        This is deliberate: switch-to-configuration counts any failed job or
        failed/auto-restart unit as exit 4, so a failed pull unit would fail the
        deploy that merely rewrote the intent. The timer retries until the image
        lands and the hand-off completes. Role units order after the pull
        (`After=`/`Wants=`, never `Requires=`), which gives a fresh host and an
        image bump the best chance of starting with the image already local;
        because the pull script exits 0 even when the registry is down, that
        ordering cannot cascade into a failed switch job. The role units' own
        `Restart=on-failure` keeps retrying on a cold host until the image
        lands.

        A hand-off marker at `/var/lib/halogen-flash/published-image-id` records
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
              changes the server units at all. The switch writes the selected
              profile/revision intent to /etc/halogen-flash/target-revision and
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
      default = "/var/lib/node-exporter/textfiles";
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
