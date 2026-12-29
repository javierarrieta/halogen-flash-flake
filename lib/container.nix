# Shared upstream podman contract and container argv construction for the
# NixOS module, the Home Manager module, and the launcher. Keep the static
# flags here in sync with upstream's docker-compose.yml; no consumer should
# duplicate the list.
rec {
  # The constant local tag the role units run. The pull unit publishes the
  # resolved reviewed digest under this tag, so bumping the image never
  # rewrites or restarts the role units.
  localImage = "localhost/halogen-flash-server:pinned";

  containerName = roleName: "halogen-flash-${roleName}";

  # Upstream contract:
  #   --device /dev/kfd --device /dev/dri  ROCm access to the iGPU (GTT memory)
  #   --group-add keep-groups              podman extension: pass GID memberships through
  #   --security-opt seccomp=unconfined    ROCm's syscall surface (kfd ioctls, large
  #                                        mappings) trips the default profile; upstream
  #                                        ships it on every invocation
  #   --ipc=host                           load-bearing; no shm_size substitutes for it
  #   --ulimit memlock=-1:-1
  contractArgs = [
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
  ];

  # A digest-pinned reference (name:tag@sha256:...) names immutable bytes; a
  # bare tag does not. Split the two so the pull unit can verify local presence
  # against the digest instead of trusting a tag that may have moved since it
  # was reviewed.
  imageParts =
    image:
    let
      parts = builtins.match "(.*)@(sha256:[0-9a-f]{64})" image;
    in
    if parts == null then
      {
        ref = image;
        digest = "";
      }
    else
      {
        ref = builtins.elemAt parts 0;
        digest = builtins.elemAt parts 1;
      };

  # Quote one argv element for a systemd ExecStart line (systemd splits on
  # unquoted spaces; inside double quotes it honors \" and \, and needs %
  # doubled to escape specifier expansion). nixpkgs has no ready-made helper
  # for this, so keep a local one.
  sysdArg =
    lib: a:
    if builtins.match "[A-Za-z0-9_@+=:,./-]*" a != null then
      a
    else
      "\"${lib.replaceStrings [ "\\" "\"" "%" ] [ "\\\\" "\\\"" "%%" ] a}\"";

  # Argument list before the image and role arguments. Preserve this order so
  # NixOS role units stay byte-identical.
  podmanArgs =
    {
      lib,
      mountSource,
      environment,
      extraRunArgs,
      containerName,
      role,
      mode,
      enginePort,
      apiPort,
      mountReadOnly,
      includeTokenizer,
    }:
    [
      "--name"
      containerName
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
    ]
    ++ contractArgs
    ++ [
      # Holds checkpoint + quality sidecar + tokenizer/; read-only, and every
      # role reads it (the API needs the tokenizer). Under the versioned
      # layout this is the `current` symlink, so the source path never moves
      # across a weights bump.
      "-v"
      "${mountSource}:/models:${if mountReadOnly then "ro" else "rw"}"
    ]
    ++ lib.optionals includeTokenizer [
      # Upstream's HALOGEN_TOKENIZER default points at /tokenizer — a second
      # mount in their examples. Ours is the same tree; mount it where the
      # image expects it (harmless if the image already looks at
      # /models/tokenizer).
      "-v"
      "${mountSource}/tokenizer:/tokenizer:ro"
    ]
    ++ [
      # All modes run on the host network (upstream's split topology): the
      # engine binds the host's loopback (HALOGEN_BIND default 127.0.0.1,
      # never published) and the API binds 0.0.0.0 on the published port.
      # Host networking also avoids pasta's published-port address selection,
      # which binds -p forwards only on loopback + the pasta interface — a LAN
      # client then gets timeouts even with the firewall port open.
      "--network=host"
    ]
    ++ lib.optionals (mode == "split" && role == "api") [
      "-e"
      "HALOGEN_ENGINE=127.0.0.1:${toString enginePort}"
    ]
    ++ lib.optionals (apiPort != null) [ "-e" "HALOGEN_API_PORT=${toString apiPort}" ]
    ++ lib.concatMap (key: [
      "-e"
      "${key}=${environment.${key}}"
    ]) (lib.attrNames environment)
    # raw pass-through, appended last so it can override anything above
    ++ extraRunArgs;

  # Lifecycle is podman-mediated, NOT cgroup-mediated: under rootless podman
  # the container is outside the unit's cgroup, so systemd's kill cannot reach
  # it. Both directives are `-`-prefixed (ignore failure) and neither may be
  # `+`-prefixed: rootless podman keeps its state in the service user's store.
  stopCommands =
    { podman, containerName }:
    {
      ExecStop = "-${podman}/bin/podman stop -t 30 --ignore ${containerName}";
      ExecStopPost = "-${podman}/bin/podman rm -f --ignore ${containerName}";
      TimeoutStopSec = "60";
    };
}
