#!/usr/bin/env bash
# Prove scripts/bump-image.sh's shared profile helpers target the profile
# identified by repo, patch only that profile, and leave other profiles intact.
#
# Run from the repo root: ./tests/test-bump-profiles.sh
set -euo pipefail
cd "$(dirname "$0")/.."
export PYTHONDONTWRITEBYTECODE=1

python3 - <<'PY'
import json
import shutil
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path("scripts").resolve()))
from bump_profiles import (
    find_profile_by_repo,
    patch_exclude,
    patch_revision,
    read_exclude,
    read_revision,
)

TRACKED_REPO = "peonist-ai/halogen-qwen3.8-flash-next"
OTHER_PROFILE = "qwen4-35b-a3b-ht4"


def check(label, condition, detail=""):
    if not condition:
        raise SystemExit(f"FAIL: {label}: {detail}")
    print(f"ok: {label}")


with tempfile.TemporaryDirectory() as td:
    profiles_path = Path(td) / "profiles.json"
    shutil.copyfile("nixos/profiles.json", profiles_path)
    original_text = profiles_path.read_text(encoding="utf-8")
    original = json.loads(original_text)
    tracked_name, tracked = find_profile_by_repo(original, TRACKED_REPO)
    other_before = json.dumps(original[OTHER_PROFILE], sort_keys=True)

    check(
        "find locates the tracked profile by repo, not profile name",
        tracked_name in original and tracked.get("repo") == TRACKED_REPO,
        tracked_name,
    )
    check(
        "read_exclude matches the tracked profile JSON",
        read_exclude(profiles_path, TRACKED_REPO) == tracked.get("exclude", []),
    )
    check(
        "read_revision reads the tracked profile revision",
        read_revision(profiles_path, TRACKED_REPO) == tracked.get("revision", ""),
    )

    new_patterns = ["fixture-new-a*", "fixture-new-b*"]
    patch_exclude(profiles_path, TRACKED_REPO, new_patterns)
    updated = json.loads(profiles_path.read_text(encoding="utf-8"))
    check(
        "patch_exclude updates only the tracked profile",
        updated[tracked_name]["exclude"] == new_patterns
        and json.dumps(updated[OTHER_PROFILE], sort_keys=True) == other_before
        and {k: v for k, v in updated[tracked_name].items() if k != "exclude"}
        == {k: v for k, v in tracked.items() if k != "exclude"},
        repr(updated),
    )
    check(
        "patch_exclude writes stable formatting ending in a newline",
        profiles_path.read_text(encoding="utf-8").endswith("\n")
        and "\r\n" not in profiles_path.read_text(encoding="utf-8"),
    )

    special = ['fixture-"quote"*', "fixture-\\slash*", "fixture-${HOME}*", "fixture-\nnewline\t*"]
    patch_exclude(profiles_path, TRACKED_REPO, special)
    check(
        "patch_exclude round-trips arbitrary strings through JSON",
        read_exclude(profiles_path, TRACKED_REPO) == special,
        repr(read_exclude(profiles_path, TRACKED_REPO)),
    )

    patch_exclude(profiles_path, TRACKED_REPO, [])
    check(
        "patch_exclude can clear the list",
        read_exclude(profiles_path, TRACKED_REPO) == [],
    )

    new_rev = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    patch_revision(profiles_path, TRACKED_REPO, new_rev)
    updated = json.loads(profiles_path.read_text(encoding="utf-8"))
    check(
        "patch_revision updates only the tracked profile revision",
        updated[tracked_name]["revision"] == new_rev
        and json.dumps(updated[OTHER_PROFILE], sort_keys=True) == other_before,
    )
    check(
        "read_revision sees the patched revision",
        read_revision(profiles_path, TRACKED_REPO) == new_rev,
    )

    missing = Path(td) / "missing.json"
    missing.write_text('{"p": {"repo": "some/other", "revision": "x"}}\n', encoding="utf-8")
    try:
        find_profile_by_repo(json.loads(missing.read_text(encoding="utf-8")), TRACKED_REPO)
    except ValueError:
        print("ok: missing tracked repo raises instead of picking an arbitrary profile")
    else:
        raise SystemExit("FAIL: find_profile_by_repo accepted a missing tracked repo")

    duplicate = Path(td) / "duplicate.json"
    duplicate.write_text(
        json.dumps(
            {
                "a": {"repo": TRACKED_REPO, "revision": "a"},
                "b": {"repo": TRACKED_REPO, "revision": "b"},
            }
        ),
        encoding="utf-8",
    )
    try:
        find_profile_by_repo(json.loads(duplicate.read_text(encoding="utf-8")), TRACKED_REPO)
    except ValueError:
        print("ok: duplicate tracked repo raises instead of silently choosing one")
    else:
        raise SystemExit("FAIL: find_profile_by_repo accepted duplicate tracked repos")

script = Path("scripts/bump-image.sh").read_text(encoding="utf-8")
check(
    "bump script reads revision through the shared helper",
    "from bump_profiles import read_revision" in script,
)
check(
    "bump script reads exclusions through the shared helper",
    "from bump_profiles import read_exclude" in script,
)
check(
    "bump script patches revision through the shared helper",
    "from bump_profiles import patch_revision" in script,
)
check(
    "bump script patches exclusions through the shared helper",
    "from bump_profiles import patch_exclude, read_exclude" in script,
)
check(
    "bump script no longer regexes profile data in module.nix",
    "options.exclude" not in script and "profiles.\"qwen3.8-flash-next\"" not in script,
)
PY
