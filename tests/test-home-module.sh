#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

render() {
  nix eval --impure --json --expr \
    "import ./tests/home-module.nix { scenario = \"$1\"; }"
}

for scenario in enabled disabled noPull split unversioned whitespace; do
  render "$scenario" > "$work/$scenario.json"
done

python3 - "$work" <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])

def load(name):
    return json.loads((root / (name + ".json")).read_text())

def halogen_units(mapping):
    return {k: v for k, v in mapping.items() if k.startswith("halogen-flash")}

def commands(value):
    if isinstance(value, str):
        return [value]
    return value

def quoted(value):
    return '"' + value + '"'

def require(condition, message):
    if not condition:
        raise AssertionError(message)

enabled = load("enabled")
services = halogen_units(enabled["services"])
paths = halogen_units(enabled["paths"])
timers = halogen_units(enabled["timers"])
require(enabled["enable"] is True, "enabled scenario did not enable the service")
require(set(services) == {"halogen-flash", "halogen-flash-weights", "halogen-flash-pull"}, "enabled services")
require(set(paths) == {"halogen-flash-weights", "halogen-flash-image"}, "enabled paths")
require(set(timers) == {"halogen-flash-pull"}, "enabled timers")

role = services["halogen-flash"]
require(role["Install"]["WantedBy"] == ["default.target"], "role Install.WantedBy")
require(role["Service"]["Restart"] == "on-failure", "role Restart")
require(role["Service"]["RestartSec"] == "30", "role RestartSec")
require(role["Service"]["TimeoutStartSec"] == "2d", "role TimeoutStartSec")
require(not any(k.startswith("StartLimit") for k in role.get("Unit", {})), "role must not have start limits")
require("halogen-flash-pull.service" in role["Unit"].get("After", []), "role After pull")
require("halogen-flash-pull.service" in role["Unit"].get("Wants", []), "role Wants pull")
role_start = commands(role["Service"]["ExecStart"])
require(any("HALOGEN_API_PORT=8731" in command for command in role_start), "HALOGEN_API_PORT")
require(any("localhost/halogen-flash-server:pinned" in command for command in role_start), "local role image")
require(not any("User=" in command or "runuser" in command for command in role_start), "role must run as the user")

weights = services["halogen-flash-weights"]
require(weights["Install"]["WantedBy"] == ["default.target"], "weights Install.WantedBy")
require(weights["Service"]["Type"] == "oneshot", "weights Type")
require(not weights["Service"].get("RemainAfterExit"), "weights RemainAfterExit")
require(weights["Service"]["Environment"] == ["HF_HOME=/home/test/models/qwen38-flash-next/.cache"], "weights HF_HOME")
require(weights["Unit"]["StartLimitBurst"] == 5, "weights StartLimitBurst")
require(weights["Unit"]["StartLimitIntervalSec"] == 3600, "weights StartLimitIntervalSec")
require(weights["Service"]["Restart"] == "on-failure", "weights Restart")
require(weights["Service"]["RestartSec"] == "60", "weights RestartSec")
require(weights["Service"]["TimeoutStartSec"] == "2d", "weights TimeoutStartSec")
require(paths["halogen-flash-weights"]["Install"]["WantedBy"] == ["default.target"], "weights path install")
require(paths["halogen-flash-weights"]["Path"]["PathChanged"] == "/home/test/.config/halogen-flash/target-revision", "weights PathChanged")
require(paths["halogen-flash-weights"]["Path"]["Unit"] == "halogen-flash-weights.service", "weights Path.Unit")

pull = services["halogen-flash-pull"]
require(pull["Install"]["WantedBy"] == ["default.target"], "pull Install.WantedBy")
require(pull["Service"]["Type"] == "oneshot", "pull Type")
require(not pull["Service"].get("RemainAfterExit"), "pull RemainAfterExit")
require(pull["Service"]["TimeoutStartSec"] == "30min", "pull TimeoutStartSec")
require("Restart" not in pull["Service"], "pull must not restart")
require(not any(k.startswith("StartLimit") for k in pull.get("Unit", {})), "pull start limits")
pull_env = pull["Service"]["Environment"]
for entry in [
    "HALOGEN_IMAGE_FILE=/home/test/.config/halogen-flash/desired-image",
    "HALOGEN_LOCAL_IMAGE=localhost/halogen-flash-server:pinned",
    "HALOGEN_STATE_DIR=/home/test/.local/state/halogen-flash",
]:
    require(entry in pull_env, "pull environment " + entry)
require(paths["halogen-flash-image"]["Install"]["WantedBy"] == ["default.target"], "image path install")
require(paths["halogen-flash-image"]["Path"]["PathChanged"] == "/home/test/.config/halogen-flash/desired-image", "image PathChanged")
require(paths["halogen-flash-image"]["Path"]["Unit"] == "halogen-flash-pull.service", "image Path.Unit")
timer = timers["halogen-flash-pull"]
require(timer["Install"]["WantedBy"] == ["timers.target"], "timer Install.WantedBy")
require(timer["Timer"]["Unit"] == "halogen-flash-pull.service", "timer Unit")
require(timer["Timer"]["OnBootSec"] == "5min", "timer OnBootSec")
require(timer["Timer"]["OnUnitActiveSec"] == "5min", "timer OnUnitActiveSec")
require(timer["Timer"]["AccuracySec"] == "30s", "timer AccuracySec")

expected_target = "profile=qwen38-flash-next\nrevision=3842e1096091b74d1e62c1651bc6cf88dd6e063b\n"
expected_image = "image=ghcr.io/peonist-ai/halogen-flash-server:0.23.12@sha256:e5ed3f95d1ce493d781e028fb04af706e2f13f1c2a73291efc854c4c29d0b36f\ndigest=sha256:e5ed3f95d1ce493d781e028fb04af706e2f13f1c2a73291efc854c4c29d0b36f\n"
require(enabled["intents"][".config/halogen-flash/target-revision"]["text"] == expected_target, "target intent")
require(enabled["intents"][".config/halogen-flash/desired-image"]["text"] == expected_image, "image intent")
require(all(item["force"] for item in enabled["intents"].values()), "intent force")
require("user" not in enabled["options"] and "podmanHome" not in enabled["options"], "NixOS-only options")
require(not any(enabled["hostConfig"].values()), "NixOS host config leaked")

# Disabled configuration is completely inert for all Halogen units and intents.
disabled = load("disabled")
require(disabled["enable"] is False, "default enable must be false")
require(not halogen_units(disabled["services"]), "disabled services")
require(not halogen_units(disabled["paths"]), "disabled paths")
require(not halogen_units(disabled["timers"]), "disabled timers")
require(not disabled["intents"], "disabled intents")

# Without pull, only the role and versioned weights machinery remain.
no_pull = load("noPull")
require(set(halogen_units(no_pull["services"])) == {"halogen-flash", "halogen-flash-weights"}, "noPull services")
require(set(halogen_units(no_pull["paths"])) == {"halogen-flash-weights"}, "noPull paths")
require(not halogen_units(no_pull["timers"]), "noPull timers")
require(set(no_pull["intents"]) == {".config/halogen-flash/target-revision"}, "noPull intents")
no_pull_role = halogen_units(no_pull["services"])["halogen-flash"]
require(any("ghcr.io/peonist-ai/halogen-flash-server:0.23.12@sha256:" in command for command in commands(no_pull_role["Service"]["ExecStart"])), "noPull role image")

# Split mode creates both roles and orders only the API after the engine.
split = load("split")
split_services = halogen_units(split["services"])
require(set(split_services) == {"halogen-flash-engine", "halogen-flash-api", "halogen-flash-weights", "halogen-flash-pull"}, "split services")
engine = split_services["halogen-flash-engine"]
api = split_services["halogen-flash-api"]
require("halogen-flash-engine.service" not in engine["Unit"].get("After", []), "engine must not order after itself")
require("halogen-flash-engine.service" in api["Unit"].get("After", []), "API After engine")
require(any("HALOGEN_ENGINE=127.0.0.1:8730" in command for command in commands(api["Service"]["ExecStart"])), "split engine port")

# Unversioned downloads stay in ExecStartPre and do not create weights units.
unversioned = load("unversioned")
unversioned_services = halogen_units(unversioned["services"])
require(set(unversioned_services) == {"halogen-flash", "halogen-flash-pull"}, "unversioned services")
require(not halogen_units(unversioned["paths"]) or set(halogen_units(unversioned["paths"])) == {"halogen-flash-image"}, "unversioned paths")
unversioned_pre = commands(unversioned_services["halogen-flash"]["Service"]["ExecStartPre"])
require(any("hf download peonist-ai/halogen-qwen3.8-flash-next" in command for command in unversioned_pre), "unversioned hf download")
require(any("--local-dir '/home/test/models/qwen38-flash-next'" in command for command in unversioned_pre), "unversioned models dir")

# Whitespace in both home and model paths must remain inside one systemd
# argument. Safe values (the local image) stay unquoted.
whitespace = load("whitespace")
whitespace_services = halogen_units(whitespace["services"])
whitespace_paths = halogen_units(whitespace["paths"])
whitespace_hf = quoted("HF_HOME=/home/test models/base/qwen38-flash-next/.cache")
require(whitespace_services["halogen-flash"]["Service"]["Environment"] == [whitespace_hf], "whitespace role HF_HOME")
require(whitespace_services["halogen-flash-weights"]["Service"]["Environment"] == [whitespace_hf], "whitespace weights HF_HOME")
require(
    whitespace_services["halogen-flash-pull"]["Service"]["Environment"] == [
        whitespace_hf,
        quoted("HALOGEN_IMAGE_FILE=/home/test home/.config/halogen-flash/desired-image"),
        "HALOGEN_LOCAL_IMAGE=localhost/halogen-flash-server:pinned",
        quoted("HALOGEN_STATE_DIR=/home/test home/.local/state/halogen-flash"),
    ],
    "whitespace pull environment",
)
require(
    whitespace_paths["halogen-flash-weights"]["Path"]["PathChanged"]
    == quoted("/home/test home/.config/halogen-flash/target-revision"),
    "whitespace weights PathChanged",
)
require(
    whitespace_paths["halogen-flash-image"]["Path"]["PathChanged"]
    == quoted("/home/test home/.config/halogen-flash/desired-image"),
    "whitespace image PathChanged",
)

print("ok: Home Manager units, intents, schema, image selection, gating, and systemd quoting")
PY

# Evaluate both public module aliases without trying to serialize functions.
for output in homeModules.default homeModules.halogenFlash nixosModules.default nixosModules.halogenFlash; do
  nix eval --impure --raw --expr \
    "let self = builtins.getFlake (toString ./.); in builtins.seq self.$output \"ok\"" >/dev/null
done
echo "ok: Home Manager and NixOS module flake aliases evaluate"
