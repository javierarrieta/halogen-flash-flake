#!/usr/bin/env bash
# Evaluate the public package, app, and module outputs without running the
# launcher or requiring a container runtime.
set -euo pipefail
cd "$(dirname "$0")/.."

nix eval --raw .#packages.x86_64-linux.default.outPath >/dev/null
nix eval --raw .#packages.x86_64-linux.halogen-flash-server.outPath >/dev/null
nix eval --raw .#apps.x86_64-linux.default.program >/dev/null
nix eval --raw .#apps.x86_64-linux.halogen-flash-server.program >/dev/null

for app in default halogen-flash-server; do
  app_type="$(nix eval --raw ".#apps.x86_64-linux.$app.type")"
  if [ "$app_type" != "app" ]; then
    printf 'FAIL: apps.x86_64-linux.%s.type is %s, expected app\n' "$app" "$app_type" >&2
    exit 1
  fi
done

for output in nixosModules.default nixosModules.halogenFlash homeModules.default homeModules.halogenFlash; do
  nix eval --impure --expr \
    "let self = builtins.getFlake (toString ./.); in builtins.seq self.$output \"ok\"" >/dev/null
done

grep -qF 'localImage = "localhost/halogen-flash-server:pinned";' lib/container.nix
