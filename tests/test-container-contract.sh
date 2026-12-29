#!/usr/bin/env bash
# Assert lib/container.nix builds the shared podman argv, and lib/scripts.nix
# quotes user-owned paths for Home Manager while preserving NixOS script text.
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

if ! nix-instantiate --eval --json --strict --expr '
  let
    lib = import (toString <nixpkgs> + "/lib");
    scripts = import ./lib/scripts.nix;
    pkgs = {
      coreutils = "/pkgs/coreutils";
      systemd = "/pkgs/systemd";
      gnugrep = "/pkgs/gnugrep";
      util-linux = "/pkgs/util-linux";
      podman = "/pkgs/podman";
      python3Packages = {
        huggingface-hub = "/pkgs/huggingface-hub";
      };
    };
    cfg = {
      modelProfile = "qwen38-flash-next";
      download = {
        repo = "fixture/repo";
        exclude = [ ];
      };
      metricsTextfileDir = "";
    };
    profiles = {
      modelsBaseDir = "/home/test user/models";
      modelsDir = "/home/test user/models/qwen38-flash-next";
      versionsDir = "/home/test user/models/qwen38-flash-next/versions";
      currentLink = "/home/test user/models/qwen38-flash-next/current";
      versionedActive = true;
    };
    roleUnitNames = [ "halogen-flash" ];
    systemctlBin = "${pkgs.systemd}/bin/systemctl";
  in
  {
    hmWeights = scripts.weightsSyncScript {
      inherit lib pkgs cfg profiles roleUnitNames systemctlBin;
      targetRevisionFile = "/home/test user/.config/halogen-flash/target-revision";
      systemctlUser = true;
    };
    hmPull = scripts.pullScript {
      inherit lib pkgs cfg profiles roleUnitNames systemctlBin;
      podmanPkg = pkgs.podman;
      imageFile = "/home/test user/.config/halogen-flash/desired-image";
      stateDir = "/home/test user/.local/state/halogen-flash";
      systemctlUser = true;
      serviceUser = "test user";
      home = "/home/test user";
      runtimeDir = "/run/user/1000";
      dropPrivileges = false;
    };
    nixosWeights = scripts.weightsSyncScript {
      inherit lib pkgs cfg profiles roleUnitNames systemctlBin;
      targetRevisionFile = "/etc/halogen-flash/target-revision";
      systemctlUser = false;
    };
    nixosPull = scripts.pullScript {
      inherit lib pkgs cfg profiles roleUnitNames systemctlBin;
      podmanPkg = pkgs.podman;
      imageFile = "/etc/halogen-flash/desired-image";
      stateDir = "/var/lib/halogen-flash";
      systemctlUser = false;
      serviceUser = "$HALOGEN_SERVICE_USER";
      home = "$HOME";
      runtimeDir = "$XDG_RUNTIME_DIR";
      dropPrivileges = true;
    };
  }
' > "$work/scripts.json"; then
  echo "FAIL: could not evaluate shared script builders" >&2
  exit 1
fi

python3 - "$work/argv.json" "$work/scripts.json" <<'PY'
import json
import os
import subprocess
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

scripts = json.loads(Path(sys.argv[2]).read_text())
hm_weights = scripts["hmWeights"]
hm_pull = scripts["hmPull"]
nixos_weights = scripts["nixosWeights"]
nixos_pull = scripts["nixosPull"]

hm_target = "/home/test user/.config/halogen-flash/target-revision"
hm_image = "/home/test user/.config/halogen-flash/desired-image"
hm_state = "/home/test user/.local/state/halogen-flash"

assert f"targetRevisionFile={hm_target}\n" not in hm_weights, "HM target path is raw"
assert f"targetRevisionFile='{hm_target}'\n" in hm_weights, "HM target path is not quoted"
assert f"imageFile=${{HALOGEN_IMAGE_FILE:-'{hm_image}'}}\n" in hm_pull, "HM image default is not quoted"
assert f"stateDir=${{HALOGEN_STATE_DIR:-'{hm_state}'}}\n" in hm_pull, "HM state default is not quoted"

assert "targetRevisionFile=/etc/halogen-flash/target-revision\n" in nixos_weights
assert "imageFile=${HALOGEN_IMAGE_FILE:-/etc/halogen-flash/desired-image}\n" in nixos_pull
assert "stateDir=${HALOGEN_STATE_DIR:-/var/lib/halogen-flash}\n" in nixos_pull

def eval_assignment(script, variable, extra_env=None):
    line = next(l for l in script.splitlines() if l.strip().startswith(f"{variable}="))
    env = {**os.environ, **(extra_env or {})}
    if extra_env is None:
        env.pop("HALOGEN_IMAGE_FILE", None)
        env.pop("HALOGEN_STATE_DIR", None)
    result = subprocess.run(
        ["bash", "-c", f'set -u\n{line}\nprintf "%s" "${variable}"'],
        env=env,
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, (line, result.stderr)
    return result.stdout

assert eval_assignment(hm_weights, "targetRevisionFile") == hm_target
assert eval_assignment(hm_pull, "imageFile") == hm_image
assert eval_assignment(hm_pull, "stateDir") == hm_state
assert eval_assignment(hm_pull, "imageFile", {"HALOGEN_IMAGE_FILE": "/override dir/image"}) == "/override dir/image"
assert eval_assignment(hm_pull, "stateDir", {"HALOGEN_STATE_DIR": "/override dir/state"}) == "/override dir/state"
assert eval_assignment(nixos_pull, "imageFile") == "/etc/halogen-flash/desired-image"
assert eval_assignment(nixos_pull, "stateDir") == "/var/lib/halogen-flash"

print("ok: lib/scripts.nix quotes Home Manager paths and preserves NixOS text")
PY
