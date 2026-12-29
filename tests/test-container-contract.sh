#!/usr/bin/env bash
# Assert lib/container.nix builds the shared podman argv: upstream container
# contract flags in order, read-only models mounting, host networking, and no
# published container port.
#
# Run from the repo root: ./tests/test-container-contract.sh
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if ! nix-instantiate --eval --json --strict --expr '
  let
    lib = import (toString <nixpkgs> + "/lib");
    container = import ./lib/container.nix;
  in
  container.podmanArgs {
    inherit lib;
    mountSource = "/srv/models/qwen38-flash-next/current";
    environment = { };
    extraRunArgs = [ ];
    containerName = "halogen-flash-all";
    role = "all";
    mode = "all";
    enginePort = 8730;
    apiPort = null;
    mountReadOnly = true;
    includeTokenizer = true;
  }
' > "$work/argv.json"; then
  echo "FAIL: could not evaluate container.podmanArgs" >&2
  exit 1
fi

python3 - "$work/argv.json" <<'PY'
import json
import sys
from pathlib import Path

argv = json.loads(Path(sys.argv[1]).read_text())

expected_in_order = [
    "--name",
    "halogen-flash-all",
    "--rm",
    "--replace",
    "--device",
    "/dev/kfd",
    "--device",
    "/dev/dri",
    "--group-add",
    "keep-groups",
    "--security-opt",
    "seccomp=unconfined",
    "--ipc=host",
    "--ulimit",
    "memlock=-1:-1",
    "-v",
    "/srv/models/qwen38-flash-next/current:/models:ro",
    "-v",
    "/srv/models/qwen38-flash-next/current/tokenizer:/tokenizer:ro",
    "--network=host",
]

idx = 0
for item in expected_in_order:
    while idx < len(argv) and argv[idx] != item:
        idx += 1
    assert idx < len(argv), f"missing {item!r} in order; argv={argv}"
    idx += 1

assert "-p" not in argv, f"unexpected -p in argv={argv}"
assert not any(arg == "--publish" or arg.startswith("--publish=") for arg in argv), argv

print("ok: container.podmanArgs emits the shared podman contract in order")
PY
