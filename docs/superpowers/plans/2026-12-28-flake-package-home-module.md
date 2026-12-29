# Flake package and Home Manager module Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Expose a podman launcher through flake `packages`/`apps` and a rootless Home Manager module through `homeModules`, while preserving the existing NixOS module interface and generated units.

**Architecture:** Extract profile, option, container, and script construction into small `lib/` functions, then keep `nixos/module.nix` responsible only for NixOS wiring. Add a separate launcher and Home Manager module on top of those shared functions; add executable flake checks so both new interfaces are tested rather than merely evaluated.

**Tech Stack:** Nix flakes, NixOS module system, Home Manager 26.05, systemd user units, Podman, Bash, and the repository's existing Bash/Nix test harnesses.

**Spec:** `docs/superpowers/specs/2026-12-28-flake-package-home-module-design.md`

## Global Constraints

- Packages and apps are per-system outputs for `x86_64-linux`, built from `inputs.nixpkgs`; `homeModules.default` and `homeModules.halogenFlash` are top-level outputs.
- `nixosModules.default` remains the existing module and `nixosModules.halogenFlash` is an alias.
- Existing NixOS option names, defaults, generated unit contents, and test semantics stay unchanged. Only the mechanical path/fixture updates named in the spec are allowed in existing tests.
- The shared image default is exactly `ghcr.io/peonist-ai/halogen-flash-server:0.23.12@sha256:e5ed3f95d1ce493d781e028fb04af706e2f13f1c2a73291efc854c4c29d0b36f`.
- The constant local tag is exactly `localhost/halogen-flash-server:pinned`; the default profile is `qwen38-flash-next`; API/engine ports default to `8731`/`8730`.
- The launcher uses `halogen-flash-run`, never the NixOS `halogen-flash-<role>` container names. It does not run `hf download` or install units.
- Home Manager uses section-based `systemd.user.*` keys (`Unit`, `Install`, `Service`, `Path`, `Timer`), never NixOS top-level `wantedBy`/`after`/`wants` keys.
- Home Manager does not manage firewall rules, users, setuid wrappers, tmpfiles, linger, subuid/subgid, or memlock hard limits. Its host prerequisites must be documented.
- Add `home-manager` as `github:nix-community/home-manager/release-26.05` with `home-manager.inputs.nixpkgs.follows = "nixpkgs"`; commit the regenerated lock file. The input is used only by checks/tests.
- Do not add or wire the stale `tests/test-pull-script.sh` from the main checkout. Keep `tests/test-pull-nonfatal.sh` unchanged as the pull execution test.
- New flake checks must actually build and execute in CI; `nix flake check --no-build` alone is insufficient.

## File Map

| File | Responsibility |
|---|---|
| `lib/profiles.nix` | Pure built-in/user profile merging, active-profile resolution, paths, and launcher profile table |
| `lib/options.nix` | Shared option definitions and the single pinned image literal, with per-platform defaults |
| `lib/container.nix` | Podman argv, local image tag, image parsing, and podman-mediated stop commands |
| `lib/scripts.nix` | Parameterized weights-sync and image-pull shell text |
| `nixos/module.nix` | NixOS-only units, `/etc` intents, firewall, users, wrappers, tmpfiles, and privilege drop |
| `launcher.nix` | `writeShellApplication` launcher package, with an injectable podman package for tests |
| `home/module.nix` | Home Manager options, user units, user-owned intents, and activation files |
| `flake.nix` / `flake.lock` | Public outputs and the check-only Home Manager input |
| `tests/shared-profiles-render.nix`, `tests/test-shared-profiles.sh` | Pure profile/library regression checks |
| `tests/test-container-contract.sh` | Shared podman contract argument assertions |
| `tests/launcher-build.nix`, `tests/test-launcher.sh` | Injectable stub-podman launcher build and execution checks |
| `tests/test-flake-outputs.sh` | Evaluation assertions for every public flake output alias |
| `tests/home-module.nix`, `tests/test-home-module.sh` | Home Manager evaluation and unit/intent assertions |
| `tests/home-scripts-render.nix`, `tests/test-home-scripts.sh` | Home Manager script rendering and stubbed execution |
| `tests/checks.nix` | Flake check derivations that run the new test suites |
| `scripts/bump-image.sh`, `.github/workflows/bump-image.yml`, `tests/test-bump-profiles.sh` | Pin location and staging updates after the shared option extraction |
| `README.md`, `CHANGELOG.md` | User-facing launcher, Home Manager, prerequisites, and output documentation |

## Review Focus

- **NixOS refactor drift:** existing `test-unit-invariance.sh`, `test-weights-guard.sh`, and `test-pull-nonfatal.sh` must remain green and their render comparisons must not change semantics.
- **Profile selection and overrides:** unknown profiles, per-field built-in overrides, explicit environment overrides, trailing slashes, and an explicitly empty `HALOGEN_DOWNLOAD` must produce the specified paths, repo, and mount mode; `tests/test-shared-profiles.sh` and `tests/test-launcher.sh` own these cases.
- **Home Manager schema and gating:** disabled/default configurations must generate no units or intents, while enabled configurations must use `Install.WantedBy`, `Unit.StartLimit*`, and the correct gating conditions; `tests/test-home-module.sh` owns these cases.
- **Rootless restart behavior:** weights sync must use blocking `systemctl --user try-restart` followed by `is-active`, while pull uses `systemctl --user try-restart --no-block`; `tests/test-home-scripts.sh` owns the stub logs.
- **CI and stub validity:** checks must execute the launcher with the injected stub, not real podman, and CI must build each check; `tests/test-launcher.sh`, `tests/checks.nix`, and the CI `verify` step own this gate.

## Task 1: Extract profile resolution without changing NixOS behavior

**Files:**
- Create: `lib/profiles.nix`
- Create: `tests/shared-profiles-render.nix`
- Create: `tests/test-shared-profiles.sh`
- Modify: `nixos/module.nix`

**Interfaces:**
- Consumes: `nixos/profiles.json`, the existing `services.halogenFlash` configuration, and `pkgs.lib`.
- Produces: `profiles.defaultModelProfile`, `profiles.load`, `profiles.merge`, `profiles.resolve`, and `profiles.launcherTable`.
- `profiles.resolve { lib, cfg, builtInProfiles }` returns `allProfiles`, `activeProfile`, `effectiveEnvironment`, `modelsBaseDir`, `modelsDir`, `versionedActive`, `versionsDir`, `currentLink`, `targetRevision`, `mountSource`, and `roleUnitNames`.
- `profiles.launcherTable { lib, builtInProfiles }` returns a list of `{ name, repo, environment }` attrsets for the launcher.

- [ ] **Step 1: Write the failing profile test**

Create `tests/shared-profiles-render.nix` with this shape and concrete fixture values:

```nix
let
  lib = import (toString <nixpkgs> + "/lib");
  profiles = import ../lib/profiles.nix;
  builtInProfiles = builtins.fromJSON (builtins.readFile ../nixos/profiles.json);
  cfg = {
    modelProfile = "qwen4-35b-a3b-ht4";
    profiles = {
      qwen4-35b-a3b-ht4 = { revision = "override-revision"; };
    };
    modelsBaseDir = "/srv/models/";
    environment = { HOST_ENV = "yes"; };
    download = { enable = true; toVersionedDir = true; revision = ""; };
    mode = "split";
  };
  resolved = profiles.resolve { inherit lib cfg builtInProfiles; };
in
{
  inherit (resolved) modelsBaseDir modelsDir targetRevision mountSource roleUnitNames;
  repo = resolved.activeProfile.repo;
  revision = resolved.activeProfile.revision;
  environment = resolved.effectiveEnvironment;
  table = profiles.launcherTable { inherit lib builtInProfiles; };
}
```

Create `tests/test-shared-profiles.sh` that runs `nix-instantiate --eval --json --expr 'import ./tests/shared-profiles-render.nix'` and uses Python assertions for:

```python
assert data["modelsBaseDir"] == "/srv/models"
assert data["modelsDir"] == "/srv/models/qwen4-35b-a3b-ht4"
assert data["repo"] == "peonist-ai/halogen-qwen4-35b-a3b-ht4"
assert data["revision"] == "override-revision"
assert data["targetRevision"] == "override-revision"
assert data["mountSource"] == "/srv/models/qwen4-35b-a3b-ht4/current"
assert data["roleUnitNames"] == ["halogen-flash-engine", "halogen-flash-api"]
assert data["environment"] == {"HOST_ENV": "yes"}
assert any(row["name"] == "qwen38-flash-next" for row in data["table"])
```

- [ ] **Step 2: Run the test and confirm the missing-library failure**

Run: `./tests/test-shared-profiles.sh`
Expected: FAIL because `lib/profiles.nix` does not exist yet.

- [ ] **Step 3: Implement the pure profile library**

Create `lib/profiles.nix` with this concrete implementation shape:

```nix
{
  defaultModelProfile = "qwen38-flash-next";
  load = path: builtins.fromJSON (builtins.readFile path);
  merge = { lib, builtInProfiles, overrides }: lib.recursiveUpdate builtInProfiles overrides;
  resolve = { lib, cfg, builtInProfiles }:
    let
      allProfiles = merge { inherit lib builtInProfiles; overrides = cfg.profiles or { }; };
      modelProfile = cfg.modelProfile or defaultModelProfile;
      unknownProfileMessage = "services.halogenFlash.modelProfile: unknown profile `${modelProfile}`; available: ${lib.concatStringsSep ", " (builtins.attrNames allProfiles)}.";
      activeProfile =
        if allProfiles ? ${modelProfile} then allProfiles.${modelProfile}
        else throw unknownProfileMessage;
      normalizeBase = s:
        if s == "" || s == "/" then ""
        else if lib.hasSuffix "/" s then normalizeBase (lib.removeSuffix "/" s)
        else s;
      modelsBaseDir = normalizeBase (cfg.modelsBaseDir or "");
      modelsDir = "${modelsBaseDir}/${modelProfile}";
      download = cfg.download or { };
      versionedActive = (download.enable or false) && (download.toVersionedDir or true);
      versionsDir = "${modelsDir}/versions";
      currentLink = "${modelsDir}/current";
      targetRevision = if (download.revision or "") != "" then download.revision else activeProfile.revision;
      mountSource = if versionedActive then currentLink else modelsDir;
      roleUnitNames =
        if (cfg.mode or "all") == "all" then [ "halogen-flash" ]
        else [ "halogen-flash-engine" "halogen-flash-api" ];
    in
    {
      inherit allProfiles activeProfile modelsBaseDir modelsDir versionedActive versionsDir currentLink targetRevision mountSource roleUnitNames;
      effectiveEnvironment = (activeProfile.environment or { }) // (cfg.environment or { });
    };
  launcherTable = { lib, builtInProfiles }:
    lib.mapAttrsToList (name: profile: {
      inherit name;
      repo = profile.repo;
      environment = profile.environment or { };
    }) builtInProfiles;
}
```

This preserves the existing normalization rules: `""` and `/` become an empty base, trailing slashes are removed, and an unknown profile throws the existing `unknown profile` message listing available names.

- [ ] **Step 4: Rewire the NixOS module to the library**

In `nixos/module.nix`, replace the duplicated profile/path `let` expressions with `p = profiles.resolve { inherit lib cfg builtInProfiles; }` and aliases for the existing names. Keep the existing `mkDefault` built-in profile block, option declarations, assertions, and all unit construction unchanged.

- [ ] **Step 5: Run the profile and existing NixOS tests**

Run:

```bash
./tests/test-shared-profiles.sh
./tests/test-unit-invariance.sh
./tests/test-weights-guard.sh
./tests/test-pull-nonfatal.sh
```

Expected: all PASS; the existing render assertions remain unchanged.

- [ ] **Step 6: Commit**

```bash
git add lib/profiles.nix tests/shared-profiles-render.nix tests/test-shared-profiles.sh nixos/module.nix
git commit -m "refactor: extract shared profile resolution"
```

## Task 2: Extract shared options and move the image-pin tooling

**Files:**
- Create: `lib/options.nix`
- Modify: `nixos/module.nix`
- Modify: `scripts/bump-image.sh`
- Modify: `.github/workflows/bump-image.yml`
- Modify: `tests/test-bump-profiles.sh`

**Interfaces:**
- Consumes: the profile values produced by Task 1 and the existing options block in `nixos/module.nix`.
- Produces: `options.imageDefault` and `options.options { lib, activeProfile, builtInProfiles, defaultModelProfile, metricsTextfileDir }`.
- The returned value is a module containing `options.services.halogenFlash`; `metricsTextfileDir` is a parameter so NixOS passes `/var/lib/node-exporter/textfiles` and Home Manager passes `""`.

- [ ] **Step 1: Record the current tooling baseline**

Run: `./tests/test-bump-profiles.sh`
Expected: PASS before the path move.

- [ ] **Step 2: Create the shared option module**

Create `lib/options.nix` as a `rec` attrset with `imageDefault` set to the exact pinned image in Global Constraints and an `options` function accepting the four arguments listed above. Move the existing `options.services.halogenFlash` block into that function verbatim, changing only:

```nix
image.default = imageDefault;
metricsTextfileDir.default = metricsTextfileDir;
```

Keep `modelsDir` removal in `nixos/module.nix`, not in the shared options module, because it is NixOS migration wiring.

- [ ] **Step 3: Rewire NixOS and move every pin consumer**

Import `lib/options.nix` in `nixos/module.nix`, call `sharedOptions.options` with `lib`, `activeProfile`, `builtInProfiles`, `defaultModelProfile`, and `metricsTextfileDir = "/var/lib/node-exporter/textfiles"`, and remove the old inline options block; the `rec` attrset supplies `imageDefault` without a second image value. In `scripts/bump-image.sh`, change the default to `MODULE="${MODULE:-lib/options.nix}"` and update header/pin text. In `.github/workflows/bump-image.yml`, change the bump staging to:

```yaml
git add lib/options.nix nixos/profiles.json
```

Change the verify grep and its error text to `lib/options.nix`, and update the step name and run summary. In `tests/test-bump-profiles.sh`, copy `lib/options.nix` to the fixture module paths and change real-file `cmp`, mismatch messages, and diff paths from `nixos/module.nix` to `lib/options.nix`; do not change any other assertion.

- [ ] **Step 4: Run the tooling and NixOS regressions**

Run:

```bash
./tests/test-bump-profiles.sh
./tests/test-unit-invariance.sh
./tests/test-pull-nonfatal.sh
```

Expected: all PASS. Confirm `grep -nF 'ghcr.io/peonist-ai/halogen-flash-server:0.23.12@sha256:e5ed3f95d1ce493d781e028fb04af706e2f13f1c2a73291efc854c4c29d0b36f' lib/options.nix` returns the single pin.

- [ ] **Step 5: Commit**

```bash
git add lib/options.nix nixos/module.nix scripts/bump-image.sh .github/workflows/bump-image.yml tests/test-bump-profiles.sh
git commit -m "refactor: share options and move image pin tooling"
```

## Task 3: Extract container argv and platform-parameterized scripts

**Files:**
- Create: `lib/container.nix`
- Create: `lib/scripts.nix`
- Modify: `nixos/module.nix`
- Modify: `scripts/bump-image.sh` (only the container-contract PR-body path text)

**Interfaces:**
- Consumes: profile resolution from Task 1 and option values from Task 2.
- Produces: `container.localImage`, `container.contractArgs`, `container.imageParts`, `container.sysdArg`, `container.podmanArgs`, `container.stopCommands`, `scripts.weightsPreCheck`, `scripts.weightsSyncScript`, and `scripts.pullScript`.
- `container.podmanArgs` accepts `{ lib, mountSource, environment, extraRunArgs, containerName, role, mode, enginePort, apiPort, mountReadOnly, includeTokenizer }` and returns the argument list before the image and role arguments.
- `scripts.weightsPreCheck { lib, pkgs, cfg, profiles }` returns the role `ExecStartPre` command for versioned, unversioned, and pre-provisioned layouts.
- `scripts.weightsSyncScript` accepts `{ lib, pkgs, cfg, profiles, roleUnitNames, targetRevisionFile, systemctlBin, systemctlUser }` and returns shell text.
- `scripts.pullScript` accepts `{ lib, pkgs, cfg, profiles, roleUnitNames, podmanPkg, imageFile, stateDir, systemctlBin, systemctlUser, serviceUser, home, runtimeDir, dropPrivileges }` and returns shell text.

- [ ] **Step 1: Add a failing container contract test**

Create `tests/test-container-contract.sh` with a Nix expression that imports `lib/container.nix`, calls `container.podmanArgs` with `mountSource = "/srv/models/qwen38-flash-next/current"`, `environment = { }`, `extraRunArgs = [ ]`, `containerName = "halogen-flash-all"`, `role = "all"`, `mode = "all"`, `enginePort = 8730`, `apiPort = null`, `mountReadOnly = true`, and `includeTokenizer = true`, and asserts the resulting argument list contains, in order, `--name`, `halogen-flash-all`, `--rm`, `--replace`, both device flags, `--group-add keep-groups`, `--security-opt seccomp=unconfined`, `--ipc=host`, `--ulimit memlock=-1:-1`, the read-only models mount, `--network=host`, and no `-p`.

Run: `./tests/test-container-contract.sh`
Expected: FAIL because `lib/container.nix` does not exist.

- [ ] **Step 2: Implement the container library**

Create `lib/container.nix` as a `rec` attrset with this concrete structure:

```nix
rec {
  localImage = "localhost/halogen-flash-server:pinned";
  containerName = roleName: "halogen-flash-${roleName}";
  contractArgs = [
    "--device" "/dev/kfd" "--device" "/dev/dri"
    "--group-add" "keep-groups" "--security-opt" "seccomp=unconfined"
    "--ipc=host" "--ulimit" "memlock=-1:-1"
  ];
  imageParts = image:
    let
      parts = builtins.match "(.*)@(sha256:[0-9a-f]{64})" image;
    in
    if parts == null then { ref = image; digest = ""; }
    else { ref = builtins.elemAt parts 0; digest = builtins.elemAt parts 1; };
  sysdArg = lib: a:
    if builtins.match "[A-Za-z0-9_@+=:,./-]*" a != null then a
    else "\"${lib.replaceStrings [ "\\" "\"" "%" ] [ "\\\\" "\\\"" "%%" ] a}\"";
  podmanArgs = { lib, mountSource, environment, extraRunArgs, containerName, role, mode, enginePort, apiPort, mountReadOnly, includeTokenizer }:
    [ "--name" containerName "--rm" "--replace" ]
    ++ contractArgs
    ++ [ "-v" "${mountSource}:/models:${if mountReadOnly then "ro" else "rw"}" ]
    ++ lib.optionals includeTokenizer [ "-v" "${mountSource}/tokenizer:/tokenizer:ro" ]
    ++ [ "--network=host" ]
    ++ lib.optionals (mode == "split" && role == "api") [
      "-e" "HALOGEN_ENGINE=127.0.0.1:${toString enginePort}"
    ]
    ++ lib.optionals (apiPort != null) [ "-e" "HALOGEN_API_PORT=${toString apiPort}" ]
    ++ lib.concatMap (key: [ "-e" "${key}=${environment.${key}}" ]) (lib.attrNames environment)
    ++ extraRunArgs;
  stopCommands = { podman, containerName }:
    {
      ExecStop = "-${podman}/bin/podman stop -t 30 --ignore ${containerName}";
      ExecStopPost = "-${podman}/bin/podman rm -f --ignore ${containerName}";
      TimeoutStopSec = "60";
    };
}
```

Call `container.sysdArg lib a`; do not duplicate the flag list in either module.

- [ ] **Step 3: Move the two script bodies behind context parameters**

Create `lib/scripts.nix` and move the existing `weightsPreCheck`, `weightsSyncScript`, and `pullScript` bodies into their three functions. In each function's `let`, bind `systemctl = systemctlBin` and use the `targetRevisionFile`, `imageFile`, and `stateDir` arguments directly. Emit `"$systemctl" try-restart` for NixOS and `"$systemctl" --user try-restart` for Home Manager, with the corresponding `is-active` prefix. Use conditional command prefixes so NixOS emits the existing text byte-for-byte. For pull, preserve the existing `try-restart --no-block` order and the `runuser` branch only when `dropPrivileges` is true. Keep all migration guards, markers, metrics, retry loops, and exit-0 behavior unchanged.

- [ ] **Step 4: Rewire NixOS and verify byte-level behavior**

Make `nixos/module.nix` call `container.podmanArgs` with `apiPort = null`, `mountReadOnly = true`, `includeTokenizer = true`, the existing `mountSource`, sorted `extraEnv`, `cfg.extraRunArgs`, role/mode/enginePort, and `containerName = container.containerName roleName`; call `scripts.weightsPreCheck`, `container.stopCommands`, `scripts.weightsSyncScript`, and `scripts.pullScript` with the existing NixOS values. Use `container.sysdArg lib a` for each ExecStart argument. Keep `mkRoleUnit`, `User=`, `LimitMEMLOCK`, `/etc` paths, `/var/lib/halogen-flash`, and the root `runuser` drop in `nixos/module.nix`. Update the bump script's container-contract PR-body sentence to point at `lib/container.nix` rather than `nixos/module.nix`.

Run:

```bash
./tests/test-container-contract.sh
./tests/test-unit-invariance.sh
./tests/test-weights-guard.sh
./tests/test-pull-nonfatal.sh
```

Expected: all PASS, including the existing script stub rewrites and unit invariance checks.

- [ ] **Step 5: Commit**

```bash
git add lib/container.nix lib/scripts.nix nixos/module.nix scripts/bump-image.sh tests/test-container-contract.sh
git commit -m "refactor: share container and script construction"
```

## Task 4: Add the launcher package and per-system outputs

**Files:**
- Create: `launcher.nix`
- Create: `tests/test-launcher.sh`
- Create: `tests/launcher-build.nix`
- Modify: `flake.nix`

**Interfaces:**
- Consumes: `profiles.launcherTable`, `options.imageDefault`, and `container.contractArgs` from Tasks 1–3.
- Produces: `import ./launcher.nix { inherit pkgs; podman ? pkgs.podman; }`, a derivation containing `bin/halogen-flash-server`.
- The optional `podman` argument defaults to `pkgs.podman`; tests inject a `pkgs.writeShellScriptBin "podman"` derivation so `runtimeInputs = [ podman ]` contains only the stub.

- [ ] **Step 1: Write the failing launcher test**

Create `tests/launcher-build.nix` with this injected stub:

```nix
let
  pkgs = import <nixpkgs> { system = "x86_64-linux"; };
  stub = pkgs.writeShellScriptBin "podman" ''
    printf '%s\n' "$*" >> "$PODMAN_LOG"
  '';
in import ./launcher.nix { inherit pkgs; podman = stub; }
```

Create `tests/test-launcher.sh` to run `nix build --impure --expr 'import ./tests/launcher-build.nix' -o "$work/launcher"`, then execute `bin/halogen-flash-server` with `PODMAN_LOG` set. Before implementation, the build must fail because `launcher.nix` is absent.

- [ ] **Step 2: Implement the launcher**

Create `launcher.nix` using `pkgs.writeShellApplication` with `name = "halogen-flash-server"` and `runtimeInputs = [ podman ]`. Generate a shell `case` from `profiles.launcherTable` for `qwen38-flash-next` and `qwen4-35b-a3b-ht4`; unknown `HALOGEN_MODEL_PROFILE` values must print the available names and exit `2`.

Use these exact runtime rules:

```bash
profile="${HALOGEN_MODEL_PROFILE:-qwen38-flash-next}"
image="${HALOGEN_IMAGE:-$default_image}"
models_dir="${HALOGEN_MODELS_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/halogen-flash/$profile/models}"
port="${HALOGEN_PORT:-8731}"
if [ "${HALOGEN_DOWNLOAD+x}" = x ]; then
  download_repo="$HALOGEN_DOWNLOAD"
else
  download_repo="$selected_profile_repo"
fi
```

Bind `default_image` in the generated script to the Nix value `options.imageDefault`; do not duplicate the literal in the shell body. Generate these concrete case branches (the built-in profile environment maps are currently empty):

```bash
qwen38-flash-next)
  selected_profile_repo='peonist-ai/halogen-qwen3.8-flash-next'
  profile_env=( )
  ;;
qwen4-35b-a3b-ht4)
  selected_profile_repo='peonist-ai/halogen-qwen4-35b-a3b-ht4'
  profile_env=( )
  ;;
```

For a profile with `HALOGEN_VISION_TOWER=1`, generate `profile_env=( "HALOGEN_VISION_TOWER=1" )` and append each entry with `args+=( -e "$entry" )`. Call `container.contractArgs` for the static device/security/IPC/memlock flags; runtime values cannot be Nix-time `podmanArgs` inputs. Build the shell argv as `--name halogen-flash-run --rm --replace`, the contract args, `-v "$models_dir:/models:$mount_mode"`, a read-only tokenizer mount, `--network=host`, profile env, `-e HALOGEN_API_PORT="$port"`, and `-e HALOGEN_DOWNLOAD="$download_repo"` only when non-empty. Set `mount_mode=rw` when the repo is non-empty and `ro` when it is empty. Append user arguments before the image and final `all` role argument. Finish with `exec podman run "${args[@]}"` and do not invoke `hf`.

- [ ] **Step 3: Run the launcher scenarios**

Run: `./tests/test-launcher.sh`
Expected: PASS for all of these assertions against the stub log:

- default run uses the pinned image, `halogen-flash-run`, `qwen38-flash-next` repo, `/models:rw`, and `HALOGEN_API_PORT=8731`;
- with `HOME=/home/test` and `XDG_DATA_HOME` unset, `HALOGEN_MODEL_PROFILE=qwen4-35b-a3b-ht4` selects the Qwen4 repo and `/home/test/.local/share/halogen-flash/qwen4-35b-a3b-ht4/models`;
- `HALOGEN_DOWNLOAD=` produces `:ro` and no `HALOGEN_DOWNLOAD` `-e` entry;
- `HALOGEN_IMAGE`, `HALOGEN_MODELS_DIR`, and `HALOGEN_PORT` override their defaults;
- extra arguments appear before the image and final `all` argument;
- an unknown profile exits `2` and never calls podman.

- [ ] **Step 4: Add package and app aliases**

Change the flake outputs function to accept `nixpkgs`, create `pkgs = import nixpkgs { system = "x86_64-linux"; }`, and add:

```nix
packages.x86_64-linux.default = launcher;
packages.x86_64-linux.halogen-flash-server = launcher;
apps.x86_64-linux.default = { program = "${launcher}/bin/halogen-flash-server"; };
apps.x86_64-linux.halogen-flash-server = { program = "${launcher}/bin/halogen-flash-server"; };
```

Keep `nixosModules.default` unchanged. Run:

```bash
nix eval --raw .#packages.x86_64-linux.default.outPath
nix eval --raw .#packages.x86_64-linux.halogen-flash-server.outPath
nix eval --raw .#apps.x86_64-linux.default.program
nix eval --raw .#apps.x86_64-linux.halogen-flash-server.program
```

Expected: all PASS without running the container.

- [ ] **Step 5: Commit**

```bash
git add launcher.nix tests/launcher-build.nix tests/test-launcher.sh flake.nix
git commit -m "feat: add podman launcher flake outputs"
```

## Task 5: Add the Home Manager module and evaluation checks

**Files:**
- Create: `home/module.nix`
- Create: `tests/home-module.nix`
- Create: `tests/test-home-module.sh`
- Modify: `flake.nix`
- Modify: `flake.lock` (generated)

**Interfaces:**
- Consumes: the shared libraries from Tasks 1–3 and the `home-manager` flake input.
- Produces: the `home/module.nix` module with `services.halogenFlash`, `home.file` intent files, and `systemd.user.services`, `systemd.user.paths`, and `systemd.user.timers`.
- The module has no `user` or `podmanHome` options and no NixOS firewall/user/wrapper/tmpfiles config.

- [ ] **Step 1: Add the check-only Home Manager input**

Add to `flake.nix`:

```nix
home-manager = {
  url = "github:nix-community/home-manager/release-26.05";
  inputs.nixpkgs.follows = "nixpkgs";
};
```

Run: `nix flake lock --update-input home-manager`
Expected: PASS; inspect `flake.lock` and confirm the new node uses `release-26.05` and follows the existing `nixpkgs` node.

- [ ] **Step 2: Write the failing Home Manager evaluation test**

Create `tests/home-module.nix` with `let self = builtins.getFlake (toString ./.);` and use `self.inputs.home-manager` plus `hm.lib.homeManagerConfiguration` with `home.username = "test"`, `home.homeDirectory = "/home/test"`, `services.halogenFlash.enable = true`, `modelsBaseDir = "/home/test/models"`, `download.enable = true`, and `pull.enable = true`.

Create `tests/test-home-module.sh` to evaluate that module and assert:

```text
systemd.user.services.halogen-flash.Install.WantedBy = [ "default.target" ]
systemd.user.services.halogen-flash.Service.RestartSec = "30"
systemd.user.services.halogen-flash.Service.TimeoutStartSec = "2d"
systemd.user.services.halogen-flash-weights.Unit.StartLimitBurst = 5
systemd.user.services.halogen-flash-weights.Unit.StartLimitIntervalSec = 3600
systemd.user.services.halogen-flash-weights.Service.RestartSec = "60"
systemd.user.paths.halogen-flash-weights.Path.Unit = "halogen-flash-weights.service"
systemd.user.timers.halogen-flash-pull.Timer.Unit = "halogen-flash-pull.service"
systemd.user.timers.halogen-flash-pull.Install.WantedBy = [ "timers.target" ]
```

Also assert the role `ExecStart` contains `HALOGEN_API_PORT=8731`, the selected image is `localhost/halogen-flash-server:pinned`, and the intent texts are exactly `profile=qwen38-flash-next\nrevision=3842e1096091b74d1e62c1651bc6cf88dd6e063b\n` and `image=ghcr.io/peonist-ai/halogen-flash-server:0.23.12@sha256:e5ed3f95d1ce493d781e028fb04af706e2f13f1c2a73291efc854c4c29d0b36f\ndigest=sha256:e5ed3f95d1ce493d781e028fb04af706e2f13f1c2a73291efc854c4c29d0b36f\n`.

Run: `./tests/test-home-module.sh`
Expected: FAIL because `home/module.nix` does not exist.

- [ ] **Step 3: Implement shared options, role units, and intents**

Create `home/module.nix` with the shared options function called with `lib`, `activeProfile`, `builtInProfiles`, `defaultModelProfile`, and `metricsTextfileDir = ""`. Resolve profiles with `modelsBaseDir` default `""` and the same enabled-service absolute-path and profile-slug assertions. Define `enable = false` through the shared `mkEnableOption` behavior.

For `enable && mode == "all"`, generate `systemd.user.services.halogen-flash`; for split mode, generate `halogen-flash-engine` and `halogen-flash-api`. Use `Install.WantedBy = [ "default.target" ]`, `Service.Restart = "on-failure"`, `Service.RestartSec = "30"`, no role `Unit.StartLimit*`, `Service.TimeoutStartSec = "2d"` when `download.enable`, and `scripts.weightsPreCheck` for `Service.ExecStartPre`: versioned layouts test `currentLink`, unversioned downloads run `hf download` with the selected repo/revision/exclusions into `modelsDir`, and disabled downloads test `modelsDir`. Call `container.podmanArgs` with `apiPort = cfg.port`, `mountReadOnly = true`, `includeTokenizer = true`, the resolved mount source, profile/environment values, and the role/mode/enginePort; append the selected image and role name to `Service.ExecStart`. Use `if cfg.pull.enable then container.localImage else cfg.image`, the same `HF_HOME=${modelsDir}/.cache` in `Service.Environment`, and no `User=`, `runuser`, or system paths. Add the pull soft ordering and split API-after-engine edge exactly as specified.

Write intents through `home.file` with `force = true`:

```nix
home.file.".config/halogen-flash/target-revision".text =
  "profile=${cfg.modelProfile}\nrevision=${targetRevision}\n";
home.file.".config/halogen-flash/desired-image".text =
  "image=${cfg.image}\ndigest=${imageParts.digest}\n";
```

Gate the first on `enable && download.enable && download.toVersionedDir` and the second on `enable && pull.enable`.

- [ ] **Step 4: Add weights and pull units**

Under the same gates, add:

- `halogen-flash-weights`: `Service.Type = "oneshot"`, no `RemainAfterExit`, `Service.Environment = [ "HF_HOME=${modelsDir}/.cache" ]`, `Service.ExecStart` set to the rendered weights script, `Unit.StartLimitBurst = 5`, `Unit.StartLimitIntervalSec = 3600`, `Service.Restart = "on-failure"`, `Service.RestartSec = "60"`, `Service.TimeoutStartSec = "2d"`, `Install.WantedBy = [ "default.target" ]`, and the user weights path with `Install.WantedBy = [ "default.target" ]`, `Path.PathChanged = "${config.home.homeDirectory}/.config/halogen-flash/target-revision"`, and `Path.Unit = "halogen-flash-weights.service"`.
- `halogen-flash-pull`: `Service.Type = "oneshot"`, no `RemainAfterExit`, `Service.TimeoutStartSec = "30min"`, no `Restart=` or start limit, `Service.Environment` containing `HALOGEN_IMAGE_FILE=${config.home.homeDirectory}/.config/halogen-flash/desired-image`, `HALOGEN_LOCAL_IMAGE=${container.localImage}`, and `HALOGEN_STATE_DIR=${config.home.homeDirectory}/.local/state/halogen-flash`, `Install.WantedBy = [ "default.target" ]`, user state under `~/.local/state/halogen-flash`, `Service.ExecStart` set to the rendered pull script, and the image path with `Install.WantedBy = [ "default.target" ]`, `Path.PathChanged = "${config.home.homeDirectory}/.config/halogen-flash/desired-image"`, and `Path.Unit = "halogen-flash-pull.service"`, and the timer with `Timer.Unit = "halogen-flash-pull.service"`, `Timer.OnBootSec = "5min"`, `Timer.OnUnitActiveSec = "5min"`, `Timer.AccuracySec = "30s"`, and `Install.WantedBy = [ "timers.target" ]`.

Use `scripts.weightsSyncScript` and `scripts.pullScript` with `systemctlUser = true`, `dropPrivileges = false`, user intent/state paths, and rootless `pkgs.podman`.

- [ ] **Step 5: Run evaluation and disabled/gating checks**

Run: `./tests/test-home-module.sh`
Expected: PASS for the assertions above. Also evaluate a default configuration with `enable = false` and assert that no `halogen-flash*` user services, paths, timers, or intent files are present. Evaluate `enable = true` with `pull.enable = false` and assert that only the role unit and weights units (when versioned download is enabled) exist.

- [ ] **Step 6: Expose the module outputs**

Add to `flake.nix` using local bindings rather than self-references:

```nix
let
  homeModule = import ./home/module.nix;
  nixosModule = import ./nixos/module.nix;
in
{
  homeModules.default = homeModule;
  homeModules.halogenFlash = homeModule;
  nixosModules.default = nixosModule;
  nixosModules.halogenFlash = nixosModule;
}
```

Evaluate `homeModules.default` and `homeModules.halogenFlash`; expected: PASS.

- [ ] **Step 7: Commit**

```bash
git add home/module.nix tests/home-module.nix tests/test-home-module.sh flake.nix flake.lock
git commit -m "feat: add Home Manager module and flake outputs"
```

## Task 6: Execute Home Manager scripts against stubs

**Files:**
- Create: `tests/home-scripts-render.nix`
- Create: `tests/test-home-scripts.sh`

**Interfaces:**
- Consumes: the Home Manager module and shared script builders from Tasks 3 and 5.
- Produces: rendered weights/pull shell text with `systemctl --user`, user intent/state paths, and direct rootless podman.

- [ ] **Step 1: Write the failing render/execution test**

Create `tests/home-scripts-render.nix` using the same Home Manager evaluation as `tests/home-module.nix`, with a `writeShellScript` overlay that returns script text for inspection. Create `tests/test-home-scripts.sh` with temporary intent/state directories and stub `hf`, `podman`, and `systemctl` executables; the harness writes the rendered files as `$work/weights.sh` and `$work/pull.sh`, and the systemctl stub logs `systemctl $*`.

Run: `./tests/test-home-scripts.sh`
Expected: FAIL because the new harness does not exist.

- [ ] **Step 2: Assert weights-sync behavior**

The test sets `BASE="$work/base"`, writes `profile=qwen38-flash-next\nrevision=revtest\n` to a temporary intent file, renders the weights script with that path, and runs it with stubs. Assert:

```text
hf download peonist-ai/halogen-qwen3.8-flash-next --revision revtest --local-dir "$BASE/qwen38-flash-next/versions/revtest"
systemctl --user try-restart halogen-flash.service
systemctl --user is-active --quiet halogen-flash.service
```

Assert the `current` symlink points at the new revision and that the systemctl log contains no `--no-block` for the weights restart.

- [ ] **Step 3: Assert pull behavior**

Set `IMAGE` to the exact pinned image from Global Constraints and `DIGEST` to `sha256:e5ed3f95d1ce493d781e028fb04af706e2f13f1c2a73291efc854c4c29d0b36f`; write `image=$IMAGE\ndigest=$DIGEST\n` to a temporary intent file, render the pull script with a temporary state directory, and run it with a successful stub podman whose `PINNED_ID=img-new`. Assert the direct stub receives `tag img-new localhost/halogen-flash-server:pinned`, the systemctl log contains `systemctl --user try-restart --no-block`, and the script exits `0`. Repeat with registry failure and assert exit `0`, metric `pull_failed`, and no restart.

- [ ] **Step 4: Run syntax and execution checks**

Run:

```bash
bash -n "$work/weights.sh"
bash -n "$work/pull.sh"
./tests/test-home-scripts.sh
```

Expected: all PASS.

- [ ] **Step 5: Commit**

```bash
git add tests/home-scripts-render.nix tests/test-home-scripts.sh
git commit -m "test: execute Home Manager scripts with user stubs"
```

## Task 7: Add executable flake checks and CI execution

**Files:**
- Create: `tests/checks.nix`
- Create: `tests/test-flake-outputs.sh`
- Modify: `flake.nix`
- Modify: `.github/workflows/bump-image.yml`

**Interfaces:**
- Consumes: the test scripts and rendered fixtures from Tasks 1, 4, 5, and 6.
- Produces: `checks.x86_64-linux.shared`, `checks.x86_64-linux.launcher`, `checks.x86_64-linux.home-module`, `checks.x86_64-linux.home-scripts`, and `checks.x86_64-linux.flake-outputs`.

- [ ] **Step 1: Define check derivations**

Create `tests/checks.nix` as a function `{ pkgs, self }:` with a `runTest` helper that sets `NIX_PATH="nixpkgs=${pkgs.path}"` and includes Bash, coreutils, grep, sed, Python, jq, and Nix. Use this exact check-to-test mapping:

```nix
{
  shared = runTest "shared" [ "test-shared-profiles.sh" "test-container-contract.sh" ];
  launcher = runTest "launcher" [ "test-launcher.sh" ];
  home-module = runTest "home-module" [ "test-home-module.sh" ];
  home-scripts = runTest "home-scripts" [ "test-home-scripts.sh" ];
  flake-outputs = runTest "flake-outputs" [ "test-flake-outputs.sh" ];
}
```

Each `runTest` executes every listed script from `${self}` and touches `$out` only after all succeed. The launcher check builds `tests/launcher-build.nix` with the injected stub; it must not call the real podman.

Create `tests/test-flake-outputs.sh` to run the four `nix eval --raw` commands from Task 4 Step 4 and evaluate each module alias with `nix eval --impure --expr 'let self = builtins.getFlake (toString ./.); in builtins.seq self.nixosModules.default "ok"'`, substituting `nixosModules.halogenFlash` and both `homeModules` names in separate invocations. Finish with `grep -qF 'localImage = "localhost/halogen-flash-server:pinned";' lib/container.nix`.

- [ ] **Step 2: Wire checks into the flake**

Import `tests/checks.nix` with the flake's `pkgs` and `self`, and merge its result into `checks.x86_64-linux`. Run:

```bash
nix flake check --no-build
```

Expected: PASS evaluation; then run each check explicitly:

```bash
for check in shared launcher home-module home-scripts flake-outputs; do
  nix build ".#checks.x86_64-linux.$check"
done
```

Expected: every build executes its test and exits `0`.

- [ ] **Step 3: Make CI execute the checks**

Add a `verify` step after the Nix installer and existing test steps:

```yaml
- name: Build and run flake checks
  run: |
    set -euo pipefail
    for check in shared launcher home-module home-scripts flake-outputs; do
      nix build ".#checks.x86_64-linux.$check"
    done
```

Keep the existing `nix flake check --no-build` step for evaluation, but do not rely on it as the execution gate.

- [ ] **Step 4: Run the complete local gate**

Run:

```bash
./tests/test-no-mentions.sh
./tests/test-bump-profiles.sh
./tests/test-unit-invariance.sh
./tests/test-weights-guard.sh
./tests/test-pull-nonfatal.sh
./tests/test-shared-profiles.sh
./tests/test-container-contract.sh
./tests/test-launcher.sh
./tests/test-home-module.sh
./tests/test-home-scripts.sh
./tests/test-flake-outputs.sh
nix flake check --no-build
```

Expected: all commands PASS.

- [ ] **Step 5: Commit**

```bash
git add tests/checks.nix tests/test-flake-outputs.sh flake.nix .github/workflows/bump-image.yml
git commit -m "ci: execute new flake checks"
```

## Task 8: Document launcher and Home Manager usage

**Files:**
- Modify: `README.md`
- Modify: `CHANGELOG.md`
- Modify: `nixos/module.nix` header comments only

- [ ] **Step 1: Add the `nix run` section**

Document `nix run .#halogen-flash-server`, the default profile/image/models directory/port, all five runtime overrides, the writable/read-only download mount behavior, the fact that `HALOGEN_DOWNLOAD` accepts a repo id rather than a revision/exclusion set, and the `halogen-flash-run` container name. Include the hard `RLIMIT_MEMLOCK` prerequisite and the fact that the launcher inherits the shell's limit.

- [ ] **Step 2: Add the Home Manager section**

Show a Home Manager configuration using `homeModules.default` or `homeModules.halogenFlash`, `services.halogenFlash.enable = true`, and `modelsBaseDir`. List the generated role/weights/pull units and the host prerequisites verbatim from the spec: `video`/`render` groups, subuid/subgid, setuid `newuidmap`/`newgidmap`, hard memlock limit, linger recommendation, and host firewall for remote access.

- [ ] **Step 3: Scope the outbound-connection wording**

Change the README design-goal sentence and the `nixos/module.nix` header comment so “the container never dials out” and read-only models mounts describe the NixOS module only. State explicitly that `nix run` uses the upstream container's `HALOGEN_DOWNLOAD` first-start fetch and therefore needs a writable models mount.

- [ ] **Step 4: Record the outputs**

Add an unreleased changelog entry listing `packages`, `apps`, `homeModules`, and the `nixosModules.halogenFlash` alias. Run `./tests/test-no-mentions.sh`; expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add README.md CHANGELOG.md nixos/module.nix
git commit -m "docs: document launcher and Home Manager outputs"
```

## Task 9: Final verification and diff review

**Files:** No new files; review the complete branch diff.

- [ ] **Step 1: Run the full test suite and check builds**

Run every command in Task 7 Step 4, plus:

```bash
for check in shared launcher home-module home-scripts flake-outputs; do
  nix build ".#checks.x86_64-linux.$check"
done
git diff --check
```

Expected: all PASS and no whitespace errors.

- [ ] **Step 2: Review the final diff against the spec**

Confirm the diff contains only the files in the File Map, no `tests/test-pull-script.sh`, no NixOS option/default/unit changes outside the mechanical extraction, and no host-prerequisite management in `home/module.nix`. Confirm the final CI step builds the checks rather than only evaluating them.

- [ ] **Step 3: Report residual validation limits**

Record that stub tests prove generated argv and script behavior, not a real ROCm container launch. Do not claim a hardware or registry integration test was run unless one was actually executed.
