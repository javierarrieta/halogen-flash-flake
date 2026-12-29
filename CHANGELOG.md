# Changelog

## Unreleased

- Added the launcher outputs `packages.x86_64-linux.default`,
  `packages.x86_64-linux.halogen-flash-server`,
  `apps.x86_64-linux.default`, and `apps.x86_64-linux.halogen-flash-server`;
  added `homeModules.default` and `homeModules.halogenFlash`; and added
  `nixosModules.halogenFlash` as an alias of `nixosModules.default`.

## Breaking changes — model profiles (2026-12-20, PR #79)

- `services.halogenFlash.modelsDir` was removed and replaced by the required
  `services.halogenFlash.modelsBaseDir`.
  - The effective weights directory is now `<modelsBaseDir>/<modelProfile>`.
  - Existing hosts must move the old weights tree under the profile
    subdirectory, then set `services.halogenFlash.modelsBaseDir` to the old
    base path.
  - With `download.enable = true` and `download.toVersionedDir = true`, the
    weights sync unit refuses to fetch over an unmigrated legacy tree and
    prints exact migration commands. With `download.toVersionedDir = false`
    or `download.enable = false` there is no runtime guard, so migrate before
    switching.
  - Setting the removed `modelsDir` option now fails evaluation with the
    migration instructions. See `README.md` “Migrating from `modelsDir`” for
    the full recipes.
- Hosts can select a model with `services.halogenFlash.modelProfile`
  (`qwen38-flash-next` default or `qwen4-35b-a3b-ht4`), and add or override
  profiles through `services.halogenFlash.profiles`; built-ins live in
  `nixos/profiles.json`.
- Changing `modelProfile` changes the profile-derived paths/defaults in the
  weights sync unit, so the first switch to a profile can run its initial
  fetch during activation. Revision bumps within an active profile remain
  background/non-blocking.
