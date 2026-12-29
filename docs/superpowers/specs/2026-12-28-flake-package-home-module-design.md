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

Add per-system outputs for `x86_64-linux` (built from `inputs.nixpkgs`; the
launcher package function lives under `packages.x86_64-linux`):

- `packages.x86_64-linux.default` and
  `packages.x86_64-linux.halogen-flash-server`: the podman launcher.
- `apps.x86_64-linux.default` and
  `apps.x86_64-linux.halogen-flash-server`: the same program for `nix run`.

Add top-level (not per-system) flake outputs:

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
  `extraRunArgs`. The definitions are shared, while defaults that legitimately
  differ by platform remain per-platform parameters: `metricsTextfileDir`
  keeps the NixOS default `/var/lib/node-exporter/textfiles` and defaults to
  `""` (disabled) for Home Manager; `modelsBaseDir` keeps default `""` with
  the same enabled-service assertion (non-empty absolute path) in both
  modules; shared profile-name validation and the `modelsBaseDir` assertion
  apply to Home Manager too. The pinned image default lives here as the one
  shared literal; `lib/container.nix` owns the constant local tag
  (`localhost/halogen-flash-server:pinned`) so both the NixOS and Home
  Manager modules use the same values.
- `lib/container.nix`: the upstream podman contract (`--device /dev/kfd`,
  `--device /dev/dri`, `--group-add keep-groups`, `--ipc=host`,
  `--ulimit memlock=-1:-1`, and the existing `--security-opt
  seccomp=unconfined` preserved for byte-identical NixOS units), mounts,
  environment, `--replace`, role argv, the constant local tag, and the
  container-name/stop rules. It owns the host-network/engine-port wiring
  (`--network=host`, and `HALOGEN_ENGINE` in split mode); no container port is
  published (there is no `-p`), so NixOS units stay byte-identical.
- `lib/scripts.nix`: weights-sync and image-pull script builders parameterized
  by platform context: `systemctl` versus `systemctl --user`, intent and state
  paths, root versus user podman, optional privilege drop, and restart target
  names. The weights-sync restart stays blocking on both platforms (the shared
  script verifies `is-active` after `try-restart`); only the pull script uses
  `--no-block`.

`nixos/module.nix` retains only NixOS-specific wiring: system units, `/etc`
intents, firewall rule, users and setuid wrappers, tmpfiles, and the `runuser`
privilege drop in the pull script.

Moving the shared literals changes the files that existing bump tooling
searches, so that tooling moves with them in the same change:

- `scripts/bump-image.sh` reads and patches the pinned `image` literal in the
  shared option file (`lib/options.nix`) rather than `nixos/module.nix`, and
  its header comments and path-specific PR/help text are updated accordingly:
  pin/default references point at `lib/options.nix`, while the PR-body sentence
  that points at `nixos/module.nix` as the home of the container-contract flags
  points at `lib/container.nix` instead.
- `.github/workflows/bump-image.yml` stages `lib/options.nix` instead of
  `nixos/module.nix` in the `bump` job (`git add lib/options.nix
  nixos/profiles.json`), and its header comments, step name, and run summary
  that refer to `nixos/module.nix` are updated accordingly.
- The `verify` job's “evaluated image appears literally” check greps the same
  shared option file instead of `nixos/module.nix`.
- `tests/test-bump-profiles.sh` copies both the shared option file and
  `nixos/profiles.json` into its fixture directory, and its real-file `cmp`
  guard, mismatch messages, and diff paths move from `nixos/module.nix` to
  `lib/options.nix`; all other assertions stay unchanged.

`home/module.nix` retains only Home Manager-specific wiring: user units,
user-owned config/state paths, rootless podman without privilege drop, and
Home Manager activation for intent files. Home Manager's `systemd.user.*`
options use systemd's section-based schema (`Unit`, `Install`, `Service`,
`Path`, `Timer`); all Home Manager unit wiring below is expressed in that
schema (`Install.WantedBy`, `Unit.After`, `Unit.Wants`, and so on), not
NixOS's top-level convenience keys.

## `nix run` launcher

Build the launcher with `writeShellApplication`, with `podman` as the only
runtime input, and use the shared image/profile defaults. Weight acquisition
stays inside the upstream container through its supported
`HALOGEN_DOWNLOAD` flag; the launcher does not run `hf download` itself.
Upstream `docs/FLAGS.md` defines `HALOGEN_DOWNLOAD` (a Hugging Face repo id
to fetch on first start; off by default) and `HALOGEN_API_PORT` (the
OpenAI-compatible front-end port, default `8731`; the engine port is
upstream's `HALOGEN_PORT`, default `8730`). `HALOGEN_DOWNLOAD` accepts only a
repo id, so the launcher does not honor a profile's pinned `revision` or
`exclude` fields: pinned-weight parity stays a NixOS and Home Manager
versioned-sync feature, and the launcher does not claim it.

Behavior:

- Resolves the selected model profile (default `qwen38-flash-next` or
  `HALOGEN_MODEL_PROFILE`) from a build-time-generated table of built-in
  profile defaults (repo, environment, validation) derived from
  `lib/profiles.nix` and embedded in the shell script, validating the runtime
  `HALOGEN_MODEL_PROFILE` against that table and failing clearly on an unknown
  profile.
- Runs in the foreground via `exec podman run --rm` with `--replace`, using
  the launcher's own container name `halogen-flash-run` (distinct from the
  NixOS module's `halogen-flash-<role>` names, so `--replace` never replaces a
  module-managed container), and the upstream container contract (including
  `--network=host`).
- Mounts the models directory at `/models` read-write so the container's
  `HALOGEN_DOWNLOAD` first-start fetch can populate it (read-only when download
  is disabled).
- Passes the selected profile's environment defaults as `-e` variables, then
  passes `HALOGEN_DOWNLOAD=<repo>` so the container fetches the weights on
  first start (only what the image needs, with the container's own free-space
  check and resumable transfer).
- Passes the configured port to the upstream API as `HALOGEN_API_PORT`
  (default `8731`).
- Defaults:
  - image: the module's pinned digest reference;
  - models directory:
    `${XDG_DATA_HOME:-$HOME/.local/share}/halogen-flash/<selected-profile>/models`,
    profile-scoped so each profile keeps its own weights tree (matching the
    repository's per-profile isolation contract); `HALOGEN_MODELS_DIR`
    overrides it;
  - port: `8731`;
  - download repo: the selected profile's HuggingFace repo (the default
    profile's only when `HALOGEN_MODEL_PROFILE` is unset);
  - model profile: `qwen38-flash-next`.
- Runtime overrides via environment variables:
  - `HALOGEN_IMAGE`
  - `HALOGEN_MODELS_DIR`
  - `HALOGEN_PORT` (the launcher's API-port override, mapped to the
    container's `HALOGEN_API_PORT`; it is not upstream's `HALOGEN_PORT` engine
    port, and the launcher does not forward an engine-port variable, so moving
    the engine port requires extra pass-through arguments such as
    `-e HALOGEN_PORT=...`)
  - `HALOGEN_DOWNLOAD` (overrides the selected profile's HuggingFace repo;
    set empty to disable in-container download and mount the models directory
    read-only)
  - `HALOGEN_MODEL_PROFILE` (selects built-in profile defaults from the
    embedded table)
- Remaining command-line arguments are appended to `podman run` as extra
  options.

The launcher does not install units, manage versioned weights, or run the pull
script. It pulls the image on demand through podman.

## Home Manager module

The module defines `services.halogenFlash` for Home Manager and shares the
common options. NixOS-only options (`user`, `podmanHome`) are not present;
firewall, users, setuid wrappers, and system tmpfiles are not configured.
`enable` defaults to false. `metricsTextfileDir` defaults to empty (disabled).
`modelsBaseDir` keeps the shared default `""` and the same enabled-service
assertion (non-empty absolute path), with effective path
`<modelsBaseDir>/<modelProfile>`; shared profile and `modelsBaseDir`
assertions apply to Home Manager too.

Gating matches NixOS: every generated unit and intent file is gated on
`enable`; the desired-image intent and pull path/timer/service are gated on
`enable && pull.enable`; the target-revision intent and weights path/service
are gated on `enable && download.enable && download.toVersionedDir`. Role
units select the image with `if pull.enable then localImage else cfg.image`,
same as NixOS.

Home Manager's `systemd.user.*` options use the section-based schema (`Unit`,
`Install`, `Service`, `Path`, `Timer`). All properties below are written in
that schema; there are no NixOS-style top-level `wantedBy`/`after`/`wants`
keys on Home Manager unit options.

### Role service

- Generates `systemd.user.services.halogen-flash` in `all` mode, or
  `halogen-flash-engine` and `halogen-flash-api` in `split` mode. Each role
  service sets `Install.WantedBy = [ "default.target" ]` so it starts with
  the user manager.
- Uses the shared container argv extended for Home Manager with
  `HALOGEN_API_PORT=${toString cfg.port}`: Home Manager has no firewall, and
  the frozen NixOS units do not pass `HALOGEN_API_PORT` (NixOS relies on
  upstream's `8731` default while `port` governs its firewall), so Home
  Manager must pass the configured port to the API itself through this HM-only
  env extension, keeping the NixOS generated units byte-identical and
  unmodified. Also sets `Service.ExecStart`,
  `Service.ExecStop`/`Service.ExecStopPost` podman cleanup,
  `Service.Restart = "on-failure"`, `Service.RestartSec = "30"`, and
  `--replace`. Role units never reach a start limit, matching the NixOS
  unbounded-retry contract: like NixOS they set no `StartLimit*`, and with
  `RestartSec = "30"` the default 5-starts-in-10-s limit is never hit. Only
  the weights unit sets `Unit.StartLimitBurst = 5` /
  `Unit.StartLimitIntervalSec = 3600` (see below). `enginePort` remains the
  split-mode engine port through the shared argv
  (`HALOGEN_ENGINE=127.0.0.1:${enginePort}` on the API role), matching existing
  NixOS wiring.
- Runs as the Home Manager user with rootless podman; no `User=`, no
  `runuser`, and no system paths. Uses the same `HF_HOME=${modelsDir}/.cache`
  environment as NixOS.
- When `pull.enable` is enabled, each role service gets the same soft
  ordering as the NixOS role units: `Unit.After = [
  "halogen-flash-pull.service" ]` and `Unit.Wants = [
  "halogen-flash-pull.service" ]`. In `split` mode the API role additionally
  gets `Unit.After = [ "halogen-flash-engine.service" ]`.
- Sets `Service.TimeoutStartSec = "2d"` when `download.enable` (needed when
  the unversioned `ExecStartPre` fetch runs in the role unit; same condition
  as NixOS).
- Supports `download.enable` with `toVersionedDir = false` by fetching in the
  unit's `ExecStartPre` and `toVersionedDir = true` by using the user weights
  sync unit.

### Weight pull automation

- Gated on `enable && download.enable && download.toVersionedDir`. Home
  Manager activation writes `~/.config/halogen-flash/target-revision` using
  the same line format as NixOS (`profile=<name>\nrevision=<rev>\n`). The
  file changes when either value changes.
- `systemd.user.paths.halogen-flash-weights` sets `Install.WantedBy = [
  "default.target" ]`, `Path.PathChanged` to the resolved absolute path of
  that file, and `Path.Unit = "halogen-flash-weights.service"`, and starts
  `systemd.user.services.halogen-flash-weights`.
- `systemd.user.services.halogen-flash-weights` also sets `Install.WantedBy = [
  "default.target" ]` so it reconciles at login/boot even when the intent
  file already existed before the path unit started (`PathChanged` does not
  fire on an existing file).
- The shared sync script:
  - validates the intent profile and revision;
  - uses the versioned layout under
    `<modelsBaseDir>/<modelProfile>/versions/<revision>` with the existing
    migration guards, completion marker, pruning, and atomic `current` flip;
  - runs `hf download` as the user;
  - restarts the user role units with `systemctl --user try-restart`
    (blocking, with no `--no-block`, so the shared script's post-restart
    `is-active` verification remains valid; `--no-block` stays only in the
    pull script as in NixOS).
- The weights unit is `Service.Type = "oneshot"` with no `RemainAfterExit`,
  `Service.Environment = [ "HF_HOME=${modelsDir}/.cache" ]` (same hub cache
  location as the NixOS weights unit, under the base dir so pruning versions
  keeps resumable metadata), `Unit.StartLimitBurst = 5` and
  `Unit.StartLimitIntervalSec = 3600` (as NixOS),
  `Service.Restart = "on-failure"`, `Service.RestartSec = "60"`, and
  `Service.TimeoutStartSec = "2d"`.

### Image pull automation

- Gated on `enable && pull.enable`. Home Manager activation writes
  `~/.config/halogen-flash/desired-image` using the same line format as NixOS
  (`image=<ref>\ndigest=<digest>\n`).
- `systemd.user.paths.halogen-flash-image` (`Install.WantedBy = [
  "default.target" ]`, `Path.PathChanged` on the resolved absolute path of
  that file, `Path.Unit = "halogen-flash-pull.service"`),
  `systemd.user.timers.halogen-flash-pull` (`Install.WantedBy = [
  "timers.target" ]`, `Timer.Unit = "halogen-flash-pull.service"`,
  `Timer.OnBootSec = "5min"`, `Timer.OnUnitActiveSec = "5min"`,
  `Timer.AccuracySec = "30s"`), and `systemd.user.services.halogen-flash-pull`
  (`Install.WantedBy = [ "default.target" ]`, so it runs once at boot even
  when the intent file already exists) drive image pulls.
- The pull service is a oneshot with no `RemainAfterExit`,
  `Service.TimeoutStartSec = "30min"` (the backstop above the shared script's
  three bounded attempts plus retry sleeps), and no `Restart=`/start limit
  (the script exits 0 and the timer retries, as in NixOS).
- The shared pull script pulls into the user's rootless podman storage, tags
  `localhost/halogen-flash-server:pinned`, maintains the hand-off marker under
  `~/.local/state/halogen-flash`, and restarts the user role units through
  `systemctl --user`. Its non-fatal exit behavior and metric states match the
  NixOS module.

### Host prerequisites and constraints

Document that Home Manager cannot set host-level prerequisites:

- the user needs `video`/`render` access for `/dev/kfd` and `/dev/dri`;
- rootless podman needs subuid/subgid configuration;
- rootless podman also needs working setuid `newuidmap`/`newgidmap` helpers
  discoverable by the user service; because Home Manager does not install
  security wrappers, the host must provide them (for example via host
  `virtualisation.podman`, `programs.shadow`, or host `security.wrappers`);
- the host must make the hard `RLIMIT_MEMLOCK` unlimited for the user
  manager/session: `--ulimit memlock=-1:-1` needs to raise the hard limit, and
  rootless user units cannot do that themselves; the same prerequisite applies
  to `nix run`, which inherits the shell's hard limit;
- linger is recommended so the user manager keeps running after logout;
- the host firewall must allow the configured port (`port`, passed as
  `HALOGEN_API_PORT`) if remote access is wanted, since Home Manager cannot
  open it.

## Compatibility

- Existing NixOS option names, defaults, and generated unit contents stay
  unchanged. Existing tests and their assertions stay unchanged; the only
  allowed test edits are mechanical path/fixture updates where shared files
  moved (`tests/test-bump-profiles.sh` fixture copies plus its real-file `cmp`
  guard and message/diff paths moving from `nixos/module.nix` to
  `lib/options.nix`, and the CI image-literal grep target). The
  `lib/container.nix` `localImage` definition-site assertion lives in the new
  flake checks, not in an existing test.
- Existing NixOS users are unaffected by the new outputs: no new NixOS options
  or generated units. The only closure change is the added `home-manager` flake
  input (`github:nix-community/home-manager/release-26.05`, matching this
  flake's `nixos-26.05` nixpkgs pin, with
  `home-manager.inputs.nixpkgs.follows = "nixpkgs"`) and its regenerated,
  committed `flake.lock` node; the input is referenced only by checks/tests.
- The bump-image workflow and `scripts/bump-image.sh` are updated in the same
  change to read/patch the pin in `lib/options.nix`; the `bump` job stages
  `lib/options.nix` instead of `nixos/module.nix`, and the workflow verify step
  checks the literal there, not in `nixos/module.nix`.
- README gains `nix run` and Home Manager sections, including the rootless
  differences. README's “container never dials out”/read-only design-goal
  wording and the `nixos/module.nix` header comment are scoped to the NixOS
  module, while documenting the launcher's in-container download exception.
  CHANGELOG records the new outputs.

## Testing

- Do not add or wire the stale `tests/test-pull-script.sh` from the main
  checkout: it targets an older pull contract (`HALOGEN_IMAGE`/`HALOGEN_DIGEST`
  env, fatal exit-1 expectations) and would fail CI against this branch's
  non-fatal intent-file pull script. Keep `tests/test-pull-nonfatal.sh` as the
  pull-script execution test (it already asserts the rendered local tag
  `localhost/halogen-flash-server:pinned` and stays unchanged), and cover the
  `localImage` definition literal in `lib/container.nix` with a small new
  flake check that greps that file instead.
- Keep the existing tests passing unchanged:
  `test-unit-invariance.sh`, `test-weights-guard.sh`,
  `test-pull-nonfatal.sh`, `test-bump-profiles.sh` (mechanical fixture and
  `cmp`-path updates only), and `test-no-mentions.sh`.
- Add flake-output checks:
  - small check that `lib/container.nix` defines the constant
    `localImage = "localhost/halogen-flash-server:pinned"`;
  - evaluate `packages.x86_64-linux.default`,
    `packages.x86_64-linux.halogen-flash-server`,
    `apps.x86_64-linux.default`, `apps.x86_64-linux.halogen-flash-server`,
    `nixosModules.default`, `nixosModules.halogenFlash`, and
    `homeModules.default`/`homeModules.halogenFlash`;
  - run the built launcher against a stub `podman`. Because
    `writeShellApplication` prepends `runtimeInputs` (podman) to `PATH` (and is
    implemented on `writeTextFile`, so a `writeShellScript` overlay cannot
    intercept it), a test that only prepends a stub directory would execute
    real podman: either rewrite the store podman path in the built launcher
    text to a stub before executing it (the proven stubify approach), or make
    the launcher builder accept the `podman` package so checks can build a
    stub-podman variant. Assert the pinned image, selected
    profile env, profile-scoped default models dir, `HALOGEN_DOWNLOAD` repo and
    override, `HALOGEN_API_PORT`, writable/read-only mount selection, contract
    flags, and pass-through arguments;
  - evaluate the Home Manager module with the `home-manager` flake input
    (`github:nix-community/home-manager/release-26.05`,
    `nixpkgs.follows = "nixpkgs"`, used only for checks/tests) and assert the
    generated user services, path/timer units, intent files (and their
    `profile=`/`revision=` and `image=`/`digest=` line formats), gating,
    unit properties under the Home Manager section schema (`Install.WantedBy`,
    `Unit.After`/`Unit.Wants`, `Unit.StartLimit*` on the weights unit only and
    absent from role units,
    `Service.Restart`/`Service.RestartSec`/`Service.TimeoutStartSec`,
    `Service.Environment` on the weights unit,
    `Path.PathChanged`/`Path.Unit`,
    `Timer.Unit`/`Timer.OnBootSec`/`Timer.OnUnitActiveSec`/`Timer.AccuracySec`),
    role-to-pull ordering, role image selection, `HALOGEN_API_PORT`, and
    `Install.WantedBy` wiring (`default.target` for role/weights/path/pull
    service units, `timers.target` for the pull timer);
  - render and execute the Home Manager weights/pull scripts against stubs to
    cover `systemctl --user` and rootless paths, including the blocking
    `try-restart` verification.
- Wire new checks into `nix flake check` and the CI `verify` job. The current
  CI `nix flake check --no-build` only evaluates check derivations, so the
  `verify` job must also explicitly build/run the new checks (for example
  `nix build .#checks.x86_64-linux.<name>`) or drop `--no-build`; they must
  actually execute in CI.
