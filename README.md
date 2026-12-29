# halogen-flash-flake

NixOS deployment module for [peonist-ai/halogen-flash-server](https://github.com/peonist-ai/halogen-flash-server) — the ROCm inference server for Qwen models on AMD Strix Halo, run as a managed Podman container via systemd.

> **Breaking change (model profiles):** `services.halogenFlash.modelsDir` was removed and replaced by the required `services.halogenFlash.modelsBaseDir`. The effective weights path is now `<modelsBaseDir>/<modelProfile>`; existing hosts must move their weights tree under the profile subdirectory. See [Migrating from `modelsDir`](#migrating-from-modelsdir) and [CHANGELOG.md](CHANGELOG.md).

Built-in model profiles live in `nixos/profiles.json` (the daily image/weights bump workflow tracks the revision and exclusions of every built-in profile). Add new profiles or override individual fields through `services.halogenFlash.profiles`:

| modelProfile | HuggingFace repo | effective models directory | notes |
|---|---|---|---|
| `qwen38-flash-next` (default) | `peonist-ai/halogen-qwen3.8-flash-next` | `<modelsBaseDir>/qwen38-flash-next` | Qwen3.8-Flash-Next; skips unused `w4b`/`ht43` checkpoints |
| `qwen4-35b-a3b-ht4` | `peonist-ai/halogen-qwen4-35b-a3b-ht4` | `<modelsBaseDir>/qwen4-35b-a3b-ht4` | Qwen4-35B-A3B-HT4 (~41 GiB weights) |

Design goals (deliberately conservative):

- **One image tag, always** — engine and API never drift apart (an older API in front of a newer engine silently mis-routes requests; upstream issue #26).
- **The NixOS module's container never dials out.** Weights come from `hf download` on the host (`ExecStartPre`, idempotent + resumable) or from a pre-provisioned directory; the models volume is mounted read-only. This describes only the NixOS module, not the launcher or Home Manager: `nix run` uses the upstream container's `HALOGEN_DOWNLOAD` first-start fetch and therefore needs a writable models mount when downloading is enabled.
- **Upstream's container contract, verbatim** — `/dev/kfd` + `/dev/dri`, `--group-add keep-groups`, `--ipc=host`, `--ulimit memlock=-1:-1`. Keep in sync with their `docker-compose.yml` when they change it.

## NixOS usage

Add the flake as an input to your NixOS host config:

```nix
# flake.nix
inputs.halogen-flash = {
  url = "github:javierarrieta/halogen-flash-flake"; # or path:../halogen-flash-flake
  inputs.nixpkgs.follows = "nixpkgs";
};

# host configuration.nix (specialArgs must expose `halogen-flash`)
imports = [ halogen-flash.nixosModules.default ];

services.halogenFlash = {
  enable = true;
  modelProfile = "qwen38-flash-next";       # or "qwen4-35b-a3b-ht4" — toggle models
  mode = "all";                            # or "split" — see below
  modelsBaseDir = "/opt/llm/models";     # required; effective dir is <modelsBaseDir>/<modelProfile>
  download.enable = true;               # weights fetched on the host, not in the container
  pull.enable = true;                   # pull the digest-pinned image and retry in the background
};
```

Then `nixos-rebuild switch`. The **first start of a profile takes hours** (Qwen3.8 ~118 GiB, Qwen4 ~41 GiB, resumable); the OpenAI-compatible endpoint is at `http://<host>:8731/v1`, `/health` reports both versions and supported features. Changing `modelProfile` switches the unit to the selected model profile; the flake builds the effective directory as `<modelsBaseDir>/<modelProfile>`, so each profile keeps its own weight tree automatically. Switching a profile changes the profile-derived paths and defaults baked into the sync unit, so the first switch to a profile may run that profile's initial fetch during activation; revision bumps within an active profile remain background/non-blocking.

### Migrating from `modelsDir`

`modelsDir` was replaced by the required `modelsBaseDir`; the effective weights directory moved from `<modelsDir>` to `<modelsBaseDir>/<modelProfile>`. Existing hosts must rename the option and move/reuse the existing tree under the profile subdirectory. If the old tree is left at the base level, the versioned sync unit (when `download.enable = true` and `download.toVersionedDir = true`) refuses to fetch a duplicate weights copy until it is moved; with `download.toVersionedDir = false` or `download.enable = false` there is no sync-unit guard, so move the old tree before switching.

`<revision>` below is the active profile's pinned `revision` in `nixos/profiles.json` (or your configured `download.revision`). For an existing versioned tree, use the basename of the old `current` symlink target instead, even if it differs from the newly pinned revision, so the moved tree stays live.

**Versioned layout (`download.toVersionedDir = true`, the default):**

```bash
base=/opt/llm/halogen/models   # old modelsDir, now modelsBaseDir
profile=qwen38-flash-next      # active modelProfile
target="$base/$profile"
revision="$(basename "$(readlink "$base/current")")"

mkdir -p "$target/versions"
mv "$base/versions"/* "$target/versions"/
rmdir "$base/versions" 2>/dev/null || true
if [ -d "$base/.cache" ]; then
  mkdir -p "$target/.cache"
  cp -a "$base/.cache/." "$target/.cache/" && rm -rf "$base/.cache"
fi
ln -sfn "$target/versions/$revision" "$target/current"
rm -f "$base/current"
```

**Unversioned layout (`download.toVersionedDir = false`):**

```bash
base=/opt/llm/halogen/models   # old modelsDir, now modelsBaseDir
profile=qwen38-flash-next      # active modelProfile
target="$base/$profile"

mkdir -p "$target"
shopt -s dotglob nullglob
for item in "$base"/*; do
  [ "$item" = "$target" ] || mv "$item" "$target"/
done
shopt -u dotglob nullglob
```

**Pre-versioning flat weights (no old `current` symlink, versioned layout):**

```bash
base=/opt/llm/halogen/models   # old modelsDir, now modelsBaseDir
profile=qwen38-flash-next      # active modelProfile
target="$base/$profile"
revision="<pinned-revision>"    # active profile's revision in nixos/profiles.json or download.revision

mkdir -p "$target/versions/$revision"
mv "$base"/*.hgn "$target/versions/$revision"/
[ ! -d "$base/tokenizer" ] || mv "$base/tokenizer" "$target/versions/$revision"/
if [ -d "$base/.cache" ]; then
  mkdir -p "$target/.cache"
  cp -a "$base/.cache/." "$target/.cache/" && rm -rf "$base/.cache"
fi
ln -sfn "$target/versions/$revision" "$target/current"
# (or set download.toVersionedDir = false and move the flat files/tokenizer
# directly into "$target" as in the unversioned layout above)
```

When `download.enable = true` and `download.toVersionedDir = true` and the profile's `current` symlink does not exist yet, the weights sync unit refuses to fetch a duplicate weights copy if it finds flat `.hgn` files in the base directory or a base-level `current`/`versions` layout. With `download.toVersionedDir = false` there is no versioned sync unit or guard; with `download.enable = false` the role units mount `<modelsBaseDir>/<modelProfile>` directly and there is no guard either. Move the old tree before switching in both cases.

### Modes

| mode | shape | restart cost |
|---|---|---|
| `all` (default) | one container, engine on internal loopback + published API port (upstream quickstart) | weight reload (~minutes) |
| `split` | two systemd units on host networking: `halogen-flash-engine` (loopback only, never published) and `halogen-flash-api` | API restarts are free; the API unit waits for the engine service and crash-loops harmlessly until it is ready |

### Options (`services.halogenFlash.*`)

- `profiles` — attrset of profile definitions keyed by profile name, merged over the built-ins in `nixos/profiles.json`. Fields are `label`, `repo`, `revision`, `exclude`, and `environment`; entries add profiles or override individual built-in fields.
- `modelProfile` — profile name (`qwen38-flash-next` default, or `qwen4-35b-a3b-ht4`, or a profile from `profiles`). Selects `download.repo`, `download.revision`, `download.exclude`, the profile's `environment` defaults, and the weights directory `<modelsBaseDir>/<modelProfile>`. Explicit `download.*` and `environment` settings override the selected profile's defaults.
- `image` — full reference, used as-is; defaults to the current digest-pinned release (bump + `podman pull` to upgrade; with a non-root `user`, pull **as that user** — see below).
- `user` — systemd `User=` for units (default `root`). Non-root means **rootless podman**: the container process runs as that uid and the image lives in that user's own storage (`podmanHome`), so it must be pulled by them — a root `podman pull` does not help. The user needs `video`/`render` group access for `/dev/kfd` + `/dev/dri`; the module handles linger, subuid/subgid allocation and ownership of the effective models directory/`podmanHome` (tmpfiles).
- `podmanHome` — `$HOME` for the unit in rootless mode (default `/var/lib/halogen`): the user's podman storage (image layers — reserve tens of GiB) and stray state. Put it on a big volume; unused for root runs.
- `port` / `enginePort` — 8731 / 8730.
- `modelsBaseDir` — **required** base directory for weights. The effective directory where the checkpoint, quality sidecar and `tokenizer/` live is `<modelsBaseDir>/<modelProfile>`; a trailing slash is normalized away. Downloads, mounts, ExecStartPre checks, and tmpfiles all use that effective directory.
- `download.{enable,repo,revision,exclude}` — host-side weight fetch before each start. Repo/revision/exclude default from `modelProfile`. An empty `revision` (`""`) falls back to the active model profile's pinned revision with `toVersionedDir = true` (the default); with `toVersionedDir = false`, it omits `--revision` and floats on the repo's default branch.
- `enableVision` — sets `HALOGEN_VISION_TOWER=1` (vision sidecar must be in `<modelsBaseDir>/<modelProfile>`).
- `environment` — extra `HALOGEN_*` overrides, merged over the active model profile's `environment` defaults. Do **not** mirror shipped defaults here: when the image changes, a stale override silently wins (upstream's own words on their compose file). See upstream `docs/FLAGS.md`.
- `extraRunArgs` — raw `podman run` pass-through, appended last.

### Operations

```bash
systemctl status halogen-flash            # or -engine / -api in split mode
journalctl -u halogen-flash -f            # weight load takes minutes on first boot
curl http://localhost:8731/health         # engine + api versions, feature list
podman ps                                 # container is `--rm` + explicit stop cleanup; gone after stop
```

Stopping is podman-mediated on purpose. Under rootless podman the container is not in the unit's cgroup (see the module header), so `systemctl stop` alone would kill the `podman run` client and leave the container running under conmon, holding ~29 GB of GTT while reporting `Up`. The role units therefore run `podman stop -t 30` on `ExecStop` and `podman rm -f --ignore` on `ExecStopPost`.

With a non-root `user`, pull the image into their storage once (and after every image bump):

```bash
sudo -u ollama env HOME=<podmanHome> XDG_RUNTIME_DIR=/run/user/<uid> \
  nix shell nixpkgs#podman -c podman pull ghcr.io/peonist-ai/halogen-flash-server:<tag>
```

The first rootless start also pulls podman's tiny pause/infra image — one outbound fetch, then cached.

If the HuggingFace repo is gated, the weight fetch needs a token: put `HUGGING_FACE_HUB_TOKEN` (or `HF_TOKEN`) in the unit's environment (`systemd.services."halogen-flash".serviceConfig.EnvironmentFile` or an override module).

### Rootless mode — what the module does, and troubleshooting

Setting `user` to a non-root user means rootless podman. The module self-configures everything this needs — **linger**, subuid/subgid range allocation, setuid `newuidmap`/`newgidmap` wrappers, unit `$HOME` (`podmanHome`) + `XDG_RUNTIME_DIR`, and ownership of the effective models directory/`podmanHome` (tmpfiles) — and runs `virtualisation.podman.package` (which finds the setuid helpers in `/run/wrappers`) instead of plain `pkgs.podman`. You only supply: the user, device-group membership (`video`/`render`), and the image pull (above).

Failure signatures seen in the wild, all fixed in this module but useful to recognize:

- `Failed to obtain podman configuration: lstat /run/user/<uid>: ...` — runtime dir raced the unit; fixed by a tmpfiles rule (needs a switch/reboot to apply).
- `unknown flag: --name ...` (one merged argument) — systemd splits `ExecStart` itself, no shell; flag/value pairs must be separate argv elements.
- `setting ulimit ... Operation not permitted` — raising the hard memlock limit needs `LimitMEMLOCK=infinity` on the unit (systemd applies limits as root before switching to `User=`).
- `newuidmap: executable file not found in $PATH` — rootless runs with a subuid range need the setuid uid-mapping helpers on podman's lookup path.
- `the container name "halogen-flash-all" is already in use` + `Falling back to --cgroup-manager=cgroupfs` — the unit was restarted and the previous container survived it, because it lives outside the unit's cgroup. Recovered by `--replace` on start and by the `ExecStop`/`ExecStopPost` cleanup; do not replace those with a larger `TimeoutStopSec`, which cannot reach that container either.

Caveats:

- **GTT memory is host-wide.** On Strix Halo the iGPU and CPU share one pool (~128 GiB). This server needs most of that for the active checkpoint, so it is mutually exclusive with anything else living in GTT (e.g. a multi-model `llama-cpp-server` preset) — run one or the other at a time. Only one Halogen model profile is instantiated, so port 8731 and GTT are never shared between profiles.
- There is no systemd-level health gating; if the engine wedges (`podman ps`, `/health`), restart the unit. Upstream ships an in-container `halogen-healthcheck` that only their compose topology uses.
- Podman storage depends on `user`: the root system store (default, matching upstream's docker-compose), or the unit user's own rootless store under `podmanHome` — unrelated to any other user/rootless podman setup on the same host.

## Launcher (`nix run`)

On `x86_64-linux`, run the pinned upstream image in the foreground:

```bash
nix run .#halogen-flash-server
```

The launcher runs in the foreground through `exec podman run --rm --replace`, uses the container name `halogen-flash-run`, and uses host networking. Remaining command-line arguments are appended to `podman run` as extra options.

Defaults:

- image: the module's shared pinned digest reference (defined in `lib/options.nix`);
- model profile: `qwen38-flash-next`;
- models directory: `${XDG_DATA_HOME:-$HOME/.local/share}/halogen-flash/<selected-profile>/models`;
- OpenAI-compatible API port: `8731`, passed to the container as `HALOGEN_API_PORT`;
- upstream engine port: `8730` (upstream's `HALOGEN_PORT` default).

All five runtime overrides are:

| variable | effect |
|---|---|
| `HALOGEN_IMAGE` | override the pinned image reference |
| `HALOGEN_MODELS_DIR` | override the profile-scoped models directory |
| `HALOGEN_PORT` | override the launcher's API port and pass it as the container's `HALOGEN_API_PORT`; this does not set upstream's engine `HALOGEN_PORT` |
| `HALOGEN_DOWNLOAD` | override the selected profile's Hugging Face repo; set it empty to disable the in-container download and mount the models directory read-only |
| `HALOGEN_MODEL_PROFILE` | select the built-in profile defaults, including the default download repo |

The launcher does not forward an engine-port variable. To move the upstream engine port, pass extra arguments such as `-e HALOGEN_PORT=...`.

By default, the selected profile's Hugging Face repo is passed as `HALOGEN_DOWNLOAD`. `nix run` uses the upstream container's first-start fetch, so downloading requires a writable models mount at `/models`; the tokenizer mount remains read-only. Disabling `HALOGEN_DOWNLOAD` makes the models mount read-only. `HALOGEN_DOWNLOAD` accepts a repo id, not a revision or exclusion set, so the launcher does not honor a profile's pinned `revision` or `exclude` fields and does not provide the NixOS/Home Manager versioned-sync behavior.

The container contract includes `--ulimit memlock=-1:-1`. The shell running `nix run` must have a hard `RLIMIT_MEMLOCK` limit of unlimited, and the launcher inherits the shell's hard limit.

## Home Manager

Import either `homeModules.default` or `homeModules.halogenFlash` (they are equivalent):

```nix
# flake.nix / home-manager configuration
{
  imports = [
    halogen-flash.homeModules.default
    # Use halogen-flash.homeModules.halogenFlash instead if preferred.
  ];

  services.halogenFlash = {
    enable = true;
    modelProfile = "qwen38-flash-next";
    modelsBaseDir = "/home/alice/.local/share/halogen-flash";
    download.enable = true;
    pull.enable = true;
  };
}
```

`modelsBaseDir` must be a non-empty absolute path when the service is enabled; the effective models directory is `<modelsBaseDir>/<modelProfile>`. The module runs rootless Podman as the Home Manager user with `systemd --user` units.

Generated units depend on the configuration:

- role service `halogen-flash.service` in `all` mode, or `halogen-flash-engine.service` and `halogen-flash-api.service` in `split` mode;
- `halogen-flash-weights.path` and `halogen-flash-weights.service` when `download.enable` and `download.toVersionedDir` are enabled;
- `halogen-flash-image.path`, `halogen-flash-pull.timer`, and `halogen-flash-pull.service` when `pull.enable` is enabled.

Home Manager cannot configure these host-level prerequisites:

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
