#!/usr/bin/env bash
# Evaluate the public package, app, and module outputs without running the
# launcher or requiring a container runtime.
set -euo pipefail
cd "$(dirname "$0")/.."

eval_flake() {
  if [ -n "${HALOGEN_NIXPKGS_PATH:-}" ] && [ -n "${HALOGEN_HOME_MANAGER_PATH:-}" ]; then
    nix eval --no-write-lock-file \
      --override-input nixpkgs "path:${HALOGEN_NIXPKGS_PATH}" \
      --override-input home-manager "path:${HALOGEN_HOME_MANAGER_PATH}" \
      "$@"
  else
    nix eval "$@"
  fi
}

eval_flake --raw .#packages.x86_64-linux.default.outPath >/dev/null
eval_flake --raw .#packages.x86_64-linux.halogen-flash-server.outPath >/dev/null
eval_flake --raw .#apps.x86_64-linux.default.program >/dev/null
eval_flake --raw .#apps.x86_64-linux.halogen-flash-server.program >/dev/null

for app in default halogen-flash-server; do
  app_type="$(eval_flake --raw ".#apps.x86_64-linux.$app.type")"
  if [ "$app_type" != "app" ]; then
    printf 'FAIL: apps.x86_64-linux.%s.type is %s, expected app\n' "$app" "$app_type" >&2
    exit 1
  fi
done

if [ "${HALOGEN_FLAKE_ALIASES_PRECHECKED:-}" != "1" ]; then
  for output in nixosModules.default nixosModules.halogenFlash homeModules.default homeModules.halogenFlash; do
    nix eval --impure --expr \
      "let self = builtins.getFlake (toString ./.); in builtins.seq self.$output \"ok\"" >/dev/null
  done
fi

grep -qF 'localImage = "localhost/halogen-flash-server:pinned";' lib/container.nix
