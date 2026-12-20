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
    dump_profiles,
    find_profile_by_repo,
    load_profiles,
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

    roundtrip = Path(td) / "profiles-roundtrip.json"
    shutil.copyfile("nixos/profiles.json", roundtrip)
    dump_profiles(roundtrip, load_profiles(roundtrip))
    check(
        "dump_profiles reproduces committed nixos/profiles.json byte-for-byte",
        roundtrip.read_bytes() == Path("nixos/profiles.json").read_bytes(),
    )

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

# Run the real bump script against fixtures with a stub curl in PATH, proving
# the embedded helper invocations wire argv correctly and error paths are loud.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
new_rev="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
export STUB_NEW_REV="$new_rev"
cat > "$tmp/bin/curl" <<'SH'
#!/usr/bin/env bash
url=""
out=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "-o" ]; then
    out="$arg"
  fi
  prev="$arg"
  case "$arg" in
    http://*|https://*) url="$arg" ;;
  esac
done
case "$url" in
  *"/token?scope="*) payload='{"token":"stub"}' ;;
  *"/tags/list"*) payload='{"tags":["0.23.6"]}' ;;
  *"/manifests/"*) payload='' ;;
  *"/tree/"*) payload='[]' ;;
  *"huggingface.co/api/models/"*) payload="{\"sha\":\"${STUB_NEW_REV}\",\"lastModified\":\"2026-01-01T00:00:00Z\"}" ;;
  *) payload='{}' ;;
esac
if [ -n "$out" ]; then
  printf '%s\n' "$payload" > "$out"
else
  printf '%s\n' "$payload"
fi
SH
chmod +x "$tmp/bin/curl"
cp nixos/module.nix "$tmp/module.nix"
cp nixos/module.nix "$tmp/module.before"
cp nixos/profiles.json "$tmp/profiles.json"
cp nixos/profiles.json "$tmp/profiles.before"
other_rev_before="$(python3 - "$tmp/profiles.json" <<'PY'
import json
import sys

profiles = json.load(open(sys.argv[1], encoding="utf-8"))
print(profiles["qwen4-35b-a3b-ht4"]["revision"])
PY
)"

printf '{"p": {"repo": "other/repo", "revision": "x"}}\n' > "$tmp/missing-profiles.json"
set +e
missing_out="$(PATH="$tmp/bin:$PATH" \
  MODULE="$tmp/module.nix" \
  PROFILES_FILE="$tmp/missing-profiles.json" \
  BODY_FILE="$tmp/missing-body.md" \
  TARGET=0.23.6 \
  WEIGHTS_REPO=peonist-ai/halogen-qwen3.8-flash-next \
  ./scripts/bump-image.sh 2>&1)"
missing_rc=$?
set -e
if [ "$missing_rc" -ne 0 ] \
   && printf '%s\n' "$missing_out" | grep -qF '::error::could not read tracked profile revision' \
   && ! printf '%s\n' "$missing_out" | grep -q 'Traceback (most recent call last)'; then
  echo "ok: missing tracked profile exits with a clear error, no traceback"
else
  echo "FAIL: missing tracked profile error path (rc=$missing_rc): $missing_out" >&2
  exit 1
fi

cp nixos/profiles.json "$tmp/profiles.json"
set +e
bump_out="$(PATH="$tmp/bin:$PATH" \
  MODULE="$tmp/module.nix" \
  PROFILES_FILE="$tmp/profiles.json" \
  BODY_FILE="$tmp/body.md" \
  TARGET=0.23.6 \
  WEIGHTS_REPO=peonist-ai/halogen-qwen3.8-flash-next \
  ./scripts/bump-image.sh 2>&1)"
bump_rc=$?
set -e
if [ "$bump_rc" -eq 0 ] \
   && printf '%s\n' "$bump_out" | grep -qF 'weights_changed=true' \
   && printf '%s\n' "$bump_out" | grep -qF 'exclude_changed=true' \
   && [ -s "$tmp/body.md" ]; then
  echo "ok: weights-only fixture bump exits 0 and writes PR body"
else
  echo "FAIL: weights-only fixture bump (rc=$bump_rc): $bump_out" >&2
  exit 1
fi

python3 - "$tmp/profiles.json" "$new_rev" "$other_rev_before" <<'PY'
import json
import sys

path, new_rev, other_rev_before = sys.argv[1], sys.argv[2], sys.argv[3]
profiles = json.load(open(path, encoding="utf-8"))
tracked = profiles["qwen38-flash-next"]
other = profiles["qwen4-35b-a3b-ht4"]
if tracked["revision"] != new_rev:
    raise SystemExit(f"FAIL: tracked revision not patched: {tracked['revision']}")
if tracked["exclude"] != []:
    raise SystemExit(f"FAIL: tracked exclude not re-derived: {tracked['exclude']}")
if other["revision"] != other_rev_before:
    raise SystemExit(
        f"FAIL: other profile revision changed: {other['revision']} (was {other_rev_before})"
    )
print("ok: weights-only bump patched temp profiles copy only")
PY

if cmp -s nixos/module.nix "$tmp/module.before"; then
  echo "ok: real nixos/module.nix untouched by bump fixture"
else
  echo "FAIL: bump fixture rewrote real nixos/module.nix" >&2
  diff -u "$tmp/module.before" nixos/module.nix >&2 || true
  exit 1
fi

if cmp -s nixos/profiles.json "$tmp/profiles.before"; then
  echo "ok: real nixos/profiles.json untouched by bump fixture"
else
  echo "FAIL: bump fixture rewrote real nixos/profiles.json" >&2
  diff -u "$tmp/profiles.before" nixos/profiles.json >&2 || true
  exit 1
fi
