# Flake package and Home Manager module — design

Issue: #69 — “Please include package and homeModule in flake outputs”

## Goal

Make the flake useful outside a NixOS host configuration:

- `nix run` launches the pinned upstream Halogen container with podman.
- Home Manager users get a rootless `systemd --user` service with the same
  model/profile behavior, automated weight sync, and automated image pull as
  the NixOS module.
- The NixOS module keeps its current options and generated unit behavior.

## Non-goals

- Replacing the NixOS module's root-level mode or its host-management duties.
- Building the upstream server from source. Upstream publishes an OCI image.
- Managing host-level prerequisites from Home Manager (firewall, users,
  setuid wrappers, tmpfiles, linger, memlock hard limits, subuid/subgid).

## Public flake interface

Add per-system outputs for `x86_64-linux`:

- `packages.x86_64-linux.default` and
  `packages.x86_64-linux.halogen-flash-server`: the podman launcher.
- `apps.x86_64-linux.default` and
  `apps.x86_64-linux.halogen-flash-server`: the same program for `nix run`.
- `homeModules.default` and `homeModules.halogenFlash`: the Home Manager
  module.

Keep the NixOS module unchanged at the interface level:

- `nixosModules.default` remains the same module.
- Add `nixosModules.halogenFlash` as an alias.

## Shared core

Move reusable logic out of `nixos/module.nix` into `lib/` so the NixOS module,
the Home Manager module, and the launcher package share one source of truth:

- `lib/profiles.nix`: load `nixos/profiles.json`, merge built-in and user
  profiles, validate profile names and selections, and resolve the active
  profile plus effective model/base paths.
- `lib/options.nix`: shared option definitions for `enable`, `profiles`,
  `modelProfile`, `image`, `mode`, `pull`, `download`, `port`, `enginePort`,
  `modelsBaseDir`, `metricsTextfileDir`, `enableVision`, `environment`, and
  `extraRunArgs`.
- `lib/container.nix`: the upstream podman contract (`--device /dev/kfd`,
  `--device /dev/dri`, `--group-add keep-groups`, `--ipc=host`,
  `--ulimit memlock=-1:-1`), mounts, ports, environment, `--replace`, role
  argv, and the container-name/stop rules.
- `lib/scripts.nix`: weights-sync and image-pull script builders parameterized
  by platform context: `systemctl` versus `systemctl --user`, intent and state
  paths, root versus user podman, optional privilege drop, and restart target
  names.

`nixos/module.nix` retains only NixOS-specific wiring: system units, `/etc`
intents, firewall rule, users and setuid wrappers, tmpfiles, and the `runuser`
privilege drop in the pull script.

`home/module.nix` retains only Home Manager-specific wiring: user units,
user-owned config/state paths, rootless podman without privilege drop, and
Home Manager activation for intent files.

## `nix run` launcher

Build the launcher with `writeShellApplication`, with `podman` as a runtime
input, and use the shared image/profile defaults.

Behavior:

- Runs in the foreground via `exec podman run --rm` with `--replace` and the
  upstream container contract.
- Mounts the models directory at `/models` and publishes the API port.
- Defaults:
  - image: the module's pinned digest reference;
  - models directory:
    `${XDG_DATA_HOME:-$HOME/.local/share}/halogen-flash/models`;
  - port: `8731`;
  - download repo: the default profile's HuggingFace repo;
  - model profile: `qwen38-flash-next`.
- Runtime overrides via environment variables:
  - `HALOGEN_IMAGE`
  - `HALOGEN_MODELS_DIR`
  - `HALOGEN_PORT`
  - `HALOGEN_DOWNLOAD`
  - `HALOGEN_MODEL_PROFILE` (selects built-in profile defaults)
- Remaining command-line arguments are appended to `podman run` as extra
  options.

The launcher does not install units, manage versioned weights, or run the pull
script. It pulls the image on demand through podman.

## Home Manager module

The module defines `services.halogenFlash` for Home Manager and shares the
common options. NixOS-only options (`user`, `podmanHome`) are not present;
firewall, users, setuid wrappers, and system tmpfiles are not configured.
`metricsTextfileDir` defaults to empty (disabled).

### Role service

- Generates `systemd.user.services.halogen-flash` in `all` mode, or
  `halogen-flash-engine` and `halogen-flash-api` in `split` mode.
- Uses the shared container argv, `ExecStop`/`ExecStopPost` podman cleanup,
  `Restart=on-failure`, and `--replace`.
- Runs as the Home Manager user with rootless podman; no `User=`, no
  `runuser`, and no system paths.
- Supports `download.enable` with `toVersionedDir = false` by fetching in the
  unit's `ExecStartPre` and `toVersionedDir = true` by using the user weights
  sync unit.

### Weight pull automation

- Home Manager activation writes
  `~/.config/halogen-flash/target-revision` with the selected profile and
  revision. The file changes when either value changes.
- `systemd.user.paths.halogen-flash-weights` watches that file and starts
  `systemd.user.services.halogen-flash-weights`.
- The shared sync script:
  - validates the intent profile and revision;
  - uses the versioned layout under
    `<modelsBaseDir>/<modelProfile>/versions/<revision>` with the existing
    migration guards, completion marker, pruning, and atomic `current` flip;
  - runs `hf download` as the user;
  - restarts the user role units with
    `systemctl --user try-restart --no-block`.
- The weights unit is a oneshot with no `RemainAfterExit`, bounded
  `StartLimit*`, `Restart=on-failure`, and `TimeoutStartSec = "2d"`.

### Image pull automation

- Home Manager activation writes
  `~/.config/halogen-flash/desired-image`.
- `systemd.user.paths.halogen-flash-image` and
  `systemd.user.timers.halogen-flash-pull` drive
  `systemd.user.services.halogen-flash-pull`.
- The shared pull script pulls into the user's rootless podman storage, tags
  `localhost/halogen-flash-server:pinned`, maintains the hand-off marker under
  `~/.local/state/halogen-flash`, and restarts the user role units through
  `systemctl --user`. Its non-fatal exit behavior and metric states match the
  NixOS module.

### Host prerequisites and constraints

Document that Home Manager cannot set host-level prerequisites:

- the user needs `video`/`render` access for `/dev/kfd` and `/dev/dri`;
- rootless podman needs subuid/subgid configuration;
- the `memlock` hard limit may need raising by host policy for
  `--ulimit memlock=-1:-1`;
- linger is recommended so the user manager keeps running after logout.

## Compatibility

- Existing NixOS option names, defaults, generated unit contents, and test
  behavior stay unchanged.
- Existing NixOS users are unaffected by the new outputs.
- README gains `nix run` and Home Manager sections, including the rootless
  differences; CHANGELOG records the new outputs.

## Testing

- Keep all existing tests passing unchanged:
  `test-unit-invariance.sh`, `test-weights-guard.sh`,
  `test-pull-nonfatal.sh`, `test-pull-script.sh`,
  `test-bump-profiles.sh`, and `test-no-mentions.sh`.
- Add flake-output checks:
  - evaluate `packages.x86_64-linux.default`,
    `apps.x86_64-linux.default`, `nixosModules.default`, and
    `homeModules.default`;
  - run the built launcher against a stub `podman` and assert the pinned
    image, contract flags, env, mount, and pass-through arguments;
  - evaluate the Home Manager module with a `home-manager` flake input
    (`nixpkgs.follows = "nixpkgs"`, used only for checks/tests) and assert the
    generated user services, path/timer units, intent files, and unit
    properties;
  - render and execute the Home Manager weights/pull scripts against stubs to
    cover `systemctl --user` and rootless paths.
- Wire new checks into `nix flake check` and the CI `verify` job.
