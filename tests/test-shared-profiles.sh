#!/usr/bin/env bash
# Assert lib/profiles.nix resolves profile defaults, per-field overrides, base
# path normalization, the split-mode role names, effective environment, and the
# launcher profile table the way the NixOS module does.
#
# Run from the repo root: ./tests/test-shared-profiles.sh
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if ! nix-instantiate --eval --json --strict --expr 'import ./tests/shared-profiles-render.nix' > "$work/profiles.json"; then
  echo "FAIL: could not evaluate tests/shared-profiles-render.nix" >&2
  exit 1
fi

python3 - "$work/profiles.json" <<'PY'
import json
import sys
from pathlib import Path

data = json.loads(Path(sys.argv[1]).read_text())

assert data["modelsBaseDir"] == "/srv/models", data["modelsBaseDir"]
assert data["modelsDir"] == "/srv/models/qwen4-35b-a3b-ht4", data["modelsDir"]
assert data["repo"] == "peonist-ai/halogen-qwen4-35b-a3b-ht4", data["repo"]
assert data["revision"] == "override-revision", data["revision"]
assert data["targetRevision"] == "override-revision", data["targetRevision"]
assert data["mountSource"] == "/srv/models/qwen4-35b-a3b-ht4/current", data["mountSource"]
assert data["roleUnitNames"] == ["halogen-flash-engine", "halogen-flash-api"], data["roleUnitNames"]
assert data["environment"] == {"HOST_ENV": "yes"}, data["environment"]
assert any(row["name"] == "qwen38-flash-next" for row in data["table"]), data["table"]

print("ok: shared profile resolution matches the NixOS module contract")
PY
