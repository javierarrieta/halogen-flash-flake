# Shared shell-script builders for the NixOS and Home Manager modules.
# Platform context is passed explicitly: NixOS uses root/system paths and the
# system systemctl, while Home Manager uses user paths and `systemctl --user`.
rec {
  weightsPreCheck =
    { lib, pkgs, cfg, profiles }:
    if profiles.versionedActive then
      # The sync unit owns the fetch. The role unit only refuses to start on
      # a missing tree — without this podman happily creates an empty bind
      # source and serves a model that is not there.
      "${pkgs.coreutils}/bin/test -d '${profiles.currentLink}'"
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
      } --local-dir '${profiles.modelsDir}'"
    else
      "${pkgs.coreutils}/bin/test -d '${profiles.modelsDir}'";

  # Fetch the pinned revision, prune what it displaced, then move the server
  # onto it. Runs as root on NixOS: it must be able to restart the server
  # units, and the weight files it writes are world-readable, so the service
  # user reads them without owning them.
  weightsSyncScript =
    {
      lib,
      pkgs,
      cfg,
      profiles,
      roleUnitNames,
      targetRevisionFile,
      systemctlBin,
      systemctlUser,
    }:
    let
      systemctl = systemctlBin;
      systemctlPrefix = lib.optionalString systemctlUser "--user ";
      # Home Manager paths may contain whitespace or shell metacharacters.
      # Quote them there; NixOS keeps its existing raw assignments byte-for-byte.
      quotePath = p: if systemctlUser then lib.escapeShellArg p else p;
    in
    ''
    set -eu

    baseDir=${lib.escapeShellArg profiles.modelsBaseDir}
    modelsDir=${lib.escapeShellArg profiles.modelsDir}
    versionsDir=${lib.escapeShellArg profiles.versionsDir}
    currentLink=${lib.escapeShellArg profiles.currentLink}
    repo=${lib.escapeShellArg cfg.download.repo}
    targetRevisionFile=${quotePath targetRevisionFile}
    hf=${pkgs.python3Packages.huggingface-hub}/bin/hf
    systemctl=${systemctl}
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
        echo "       systemctl ${systemctlPrefix}stop ${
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
        echo "       systemctl ${systemctlPrefix}stop ${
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
      "$systemctl" ${systemctlPrefix}try-restart $restartUnits || {
        echo "halogen-weights: restart of $restartUnits failed" >&2
        write_metric restart_failed
        exit 1
      }
      for _u in $restartUnits; do
        if ! "$systemctl" ${systemctlPrefix}is-active --quiet "$_u"; then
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
  pullScript =
    {
      lib,
      pkgs,
      cfg,
      profiles,
      roleUnitNames,
      podmanPkg,
      imageFile,
      stateDir,
      systemctlBin,
      systemctlUser,
      serviceUser,
      home,
      runtimeDir,
      dropPrivileges,
    }:
    let
      systemctl = systemctlBin;
      systemctlPrefix = lib.optionalString systemctlUser "--user ";
      # Home Manager paths may contain whitespace or shell metacharacters.
      # Quote them there; NixOS keeps its existing raw defaults byte-for-byte.
      quotePath = p: if systemctlUser then lib.escapeShellArg p else p;
      envDefault = var: p: "\${${var}:-${quotePath p}}";
    in
    ''
    set -u

    # Rootless podman keeps images in the service user's storage, so the pull
    # and tag must run as that user; the restart needs root. This unit is
    # therefore root and drops for podman only. As root the drop prefix is empty.
    podman() {
      ${lib.optionalString dropPrivileges
        ''${pkgs.util-linux}/bin/runuser -u "${serviceUser}" -- ${pkgs.coreutils}/bin/env HOME="${home}" XDG_RUNTIME_DIR="${runtimeDir}" ''
      }${podmanPkg}/bin/podman "$@"
    }
    podman_pull() {
      ${lib.optionalString dropPrivileges
        ''${pkgs.util-linux}/bin/runuser -u "${serviceUser}" -- ${pkgs.coreutils}/bin/env HOME="${home}" XDG_RUNTIME_DIR="${runtimeDir}" ''
      }${pkgs.coreutils}/bin/timeout 300 ${podmanPkg}/bin/podman "$@"
    }

    sleepBin="${pkgs.coreutils}/bin/sleep"
    grepBin="${pkgs.gnugrep}/bin/grep"
    systemctl="${systemctl}"
    restartUnits=${lib.escapeShellArg (lib.concatMapStringsSep " " (u: u + ".service") roleUnitNames)}

    imageFile=${envDefault "HALOGEN_IMAGE_FILE" imageFile}
    stateDir=${envDefault "HALOGEN_STATE_DIR" stateDir}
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
      if ! "$systemctl" ${systemctlPrefix}try-restart --no-block $restartUnits; then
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
}
