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
  *"/tree/"*)
    tree_repo="${url#*huggingface.co/api/models/}"
    tree_repo="${tree_repo%%/tree/*}"
    tree_rev="${url#*/tree/}"
    tree_rev="${tree_rev%%\?*}"
    if [ "$tree_repo" = "peonist-ai/halogen-qwen3.8-flash-next" ] \
       && { [ -n "${STUB_QWEN38_NEW_TREE_FILE:-}" ] || [ -n "${STUB_QWEN38_OLD_TREE_FILE:-}" ]; }; then
      if [ -n "${STUB_QWEN38_NEW_TREE_REV:-}" ] && [ "$tree_rev" = "$STUB_QWEN38_NEW_TREE_REV" ]; then
        payload="$(cat "$STUB_QWEN38_NEW_TREE_FILE")"
      elif [ -n "${STUB_QWEN38_OLD_TREE_FILE:-}" ]; then
        payload="$(cat "$STUB_QWEN38_OLD_TREE_FILE")"
      else
        payload='[]'
      fi
    elif [ "$tree_repo" = "peonist-ai/halogen-qwen4-35b-a3b-ht4" ] \
         && { [ -n "${STUB_QWEN4_NEW_TREE_FILE:-}" ] || [ -n "${STUB_QWEN4_OLD_TREE_FILE:-}" ]; }; then
      if [ -n "${STUB_QWEN4_NEW_TREE_REV:-}" ] && [ "$tree_rev" = "$STUB_QWEN4_NEW_TREE_REV" ]; then
        payload="$(cat "$STUB_QWEN4_NEW_TREE_FILE")"
      elif [ -n "${STUB_QWEN4_OLD_TREE_FILE:-}" ]; then
        payload="$(cat "$STUB_QWEN4_OLD_TREE_FILE")"
      else
        payload='[]'
      fi
    elif [ -n "${STUB_NEW_TREE_REV:-}" ] && [[ "$url" == *"/tree/${STUB_NEW_TREE_REV}"* ]]; then
      payload="$(cat "${STUB_NEW_TREE_FILE}")"
    elif [ -n "${STUB_OLD_TREE_FILE:-}" ]; then
      payload="$(cat "${STUB_OLD_TREE_FILE}")"
    elif [ -n "${STUB_TREE_FILE:-}" ]; then
      payload="$(cat "${STUB_TREE_FILE}")"
    else
      payload='[]'
    fi
    ;;
  *"huggingface.co/api/models/peonist-ai/halogen-qwen3.8-flash-next"*)
    payload="{\"sha\":\"${STUB_QWEN38_SHA:-${STUB_NEW_REV:-}}\",\"lastModified\":\"2026-01-01T00:00:00Z\"}" ;;
  *"huggingface.co/api/models/peonist-ai/halogen-qwen4-35b-a3b-ht4"*)
    payload="{\"sha\":\"${STUB_QWEN4_SHA:-${STUB_NEW_REV:-}}\",\"lastModified\":\"2026-01-02T00:00:00Z\"}" ;;
  *"huggingface.co/api/models/"*) payload="{\"sha\":\"${STUB_NEW_REV:-}\",\"lastModified\":\"2026-01-01T00:00:00Z\"}" ;;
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

# The default tracked set covers both built-in profiles. Prove qwen4-only
# changes are detected, patched, and exclusion-re-derived without touching
# qwen3.8.
cp nixos/profiles.json "$tmp/profiles.json"
qwen38_cur="$(python3 - "$tmp/profiles.json" <<'PY'
import json
import sys

profiles = json.load(open(sys.argv[1], encoding="utf-8"))
print(profiles["qwen38-flash-next"]["revision"])
PY
)"
qwen4_cur="$(python3 - "$tmp/profiles.json" <<'PY'
import json
import sys

profiles = json.load(open(sys.argv[1], encoding="utf-8"))
print(profiles["qwen4-35b-a3b-ht4"]["revision"])
PY
)"
qwen4_new="dddddddddddddddddddddddddddddddddddddddd"
python3 - "$tmp/old-tree.json" "$tmp/new-tree.json" <<'PY'
import json
import sys

old_path, new_path = sys.argv[1], sys.argv[2]
model = {
    "type": "file",
    "path": "model.hgn",
    "size": 1024 ** 3,
    "lfs": {"oid": "a" * 64, "size": 1024 ** 3},
}
checkpoint = {
    "type": "file",
    "path": "newcheckpoint.hgn",
    "size": 3 * 1024 ** 3,
    "lfs": {"oid": "b" * 64, "size": 3 * 1024 ** 3},
}
json.dump([model], open(old_path, "w", encoding="utf-8"))
json.dump([model, checkpoint], open(new_path, "w", encoding="utf-8"))
PY
set +e
qwen4_out="$(env -u WEIGHTS_REPO -u WEIGHTS_REPOS \
  PATH="$tmp/bin:$PATH" \
  MODULE="$tmp/module.nix" \
  PROFILES_FILE="$tmp/profiles.json" \
  BODY_FILE="$tmp/body-qwen4.md" \
  TARGET=0.23.6 \
  STUB_QWEN38_SHA="$qwen38_cur" \
  STUB_QWEN4_SHA="$qwen4_new" \
  STUB_NEW_TREE_REV="$qwen4_new" \
  STUB_NEW_TREE_FILE="$tmp/new-tree.json" \
  STUB_OLD_TREE_FILE="$tmp/old-tree.json" \
  ./scripts/bump-image.sh 2>&1)"
qwen4_rc=$?
set -e
if [ "$qwen4_rc" -eq 0 ] \
   && printf '%s\n' "$qwen4_out" | grep -qF 'weights_changed=true' \
   && printf '%s\n' "$qwen4_out" | grep -qF 'exclude_changed=true' \
   && printf '%s\n' "$qwen4_out" | grep -qF 'qwen4-35b-a3b-ht4' \
   && printf '%s\n' "$qwen4_out" | grep -qF 'download.exclude re-derived for `qwen4-35b-a3b-ht4`' \
   && grep -qF '#### `qwen4-35b-a3b-ht4`' "$tmp/body-qwen4.md" \
   && grep -qF 'peonist-ai/halogen-qwen4-35b-a3b-ht4' "$tmp/body-qwen4.md" \
   && ! grep -qF '#### `qwen38-flash-next`' "$tmp/body-qwen4.md"; then
  echo "ok: default tracked set detects and patches a qwen4-only weights bump"
else
  echo "FAIL: qwen4-only default bump (rc=$qwen4_rc): $qwen4_out" >&2
  [ -s "$tmp/body-qwen4.md" ] && cat "$tmp/body-qwen4.md" >&2
  exit 1
fi
python3 - "$tmp/profiles.json" "$qwen38_cur" "$qwen4_new" <<'PY'
import json
import sys

path, qwen38_cur, qwen4_new = sys.argv[1], sys.argv[2], sys.argv[3]
profiles = json.load(open(path, encoding="utf-8"))
base = json.load(open("nixos/profiles.json", encoding="utf-8"))
if profiles["qwen38-flash-next"]["revision"] != qwen38_cur:
    raise SystemExit("FAIL: qwen3.8 revision changed on a qwen4-only bump")
if profiles["qwen38-flash-next"]["exclude"] != base["qwen38-flash-next"]["exclude"]:
    raise SystemExit("FAIL: qwen3.8 excludes changed on a qwen4-only bump")
if profiles["qwen4-35b-a3b-ht4"]["revision"] != qwen4_new:
    raise SystemExit(
        f"FAIL: qwen4 revision not patched: {profiles['qwen4-35b-a3b-ht4']['revision']}"
    )
if profiles["qwen4-35b-a3b-ht4"]["exclude"] != ["newcheckpoint.hgn"]:
    raise SystemExit(
        f"FAIL: qwen4 exclude not re-derived: {profiles['qwen4-35b-a3b-ht4']['exclude']}"
    )
print("ok: qwen4-only bump patched qwen4 revision and exclusion only")
PY

# Both profiles moving in one run patch both revisions and produce one PR body
# with a section for each profile.
cp nixos/profiles.json "$tmp/profiles.json"
qwen38_new="eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
qwen4_new_b="ffffffffffffffffffffffffffffffffffffffff"
python3 - "$tmp/qwen38-old-tree.json" "$tmp/qwen38-new-tree.json" \
  "$tmp/qwen4-old-tree.json" "$tmp/qwen4-new-tree.json" <<'PY'
import json
import sys

q38_old, q38_new, q4_old, q4_new = sys.argv[1:5]


def entry(path, size, oid):
    return {
        "type": "file",
        "path": path,
        "size": size,
        "lfs": {"oid": oid * 64, "size": size},
    }


# qwen3.8: one exclusion pattern stays active, one goes stale, and a new
# large checkpoint is auto-excluded.
json.dump(
    [
        entry("qwen38-model.hgn", 1024**3, "1"),
        entry("qwen38-flash-next-w4b-old.hgn", 2 * 1024**3, "2"),
        entry("qwen38-flash-next-ht43-old.hgn", 2 * 1024**3, "3"),
    ],
    open(q38_old, "w", encoding="utf-8"),
)
json.dump(
    [
        entry("qwen38-model.hgn", 1024**3, "1"),
        entry("qwen38-flash-next-w4b-shard.hgn", 2 * 1024**3, "4"),
        entry("qwen38-newcheckpoint.hgn", 3 * 1024**3, "5"),
    ],
    open(q38_new, "w", encoding="utf-8"),
)

# qwen4: empty initial exclude list, one new large checkpoint appears.
json.dump(
    [entry("qwen4-model.hgn", 1024**3, "6")],
    open(q4_old, "w", encoding="utf-8"),
)
json.dump(
    [
        entry("qwen4-model.hgn", 1024**3, "6"),
        entry("qwen4-newcheckpoint.hgn", 4 * 1024**3, "7"),
    ],
    open(q4_new, "w", encoding="utf-8"),
)
PY
set +e
both_out="$(env -u WEIGHTS_REPO -u WEIGHTS_REPOS \
  PATH="$tmp/bin:$PATH" \
  MODULE="$tmp/module.nix" \
  PROFILES_FILE="$tmp/profiles.json" \
  BODY_FILE="$tmp/body-both.md" \
  TARGET=0.23.6 \
  STUB_QWEN38_SHA="$qwen38_new" \
  STUB_QWEN4_SHA="$qwen4_new_b" \
  STUB_QWEN38_NEW_TREE_REV="$qwen38_new" \
  STUB_QWEN38_NEW_TREE_FILE="$tmp/qwen38-new-tree.json" \
  STUB_QWEN38_OLD_TREE_FILE="$tmp/qwen38-old-tree.json" \
  STUB_QWEN4_NEW_TREE_REV="$qwen4_new_b" \
  STUB_QWEN4_NEW_TREE_FILE="$tmp/qwen4-new-tree.json" \
  STUB_QWEN4_OLD_TREE_FILE="$tmp/qwen4-old-tree.json" \
  ./scripts/bump-image.sh 2>&1)"
both_rc=$?
set -e
if [ "$both_rc" -eq 0 ] \
   && printf '%s\n' "$both_out" | grep -qF 'weights_changed=true' \
   && printf '%s\n' "$both_out" | grep -qF 'branch=bump/halogen-weights-eeeeeee-fffffff' \
   && printf '%s\n' "$both_out" | grep -qF 'download_gib=2.0' \
   && printf '%s\n' "$both_out" | grep -qF 'exclude_added=2' \
   && printf '%s\n' "$both_out" | grep -qF 'exclude_dropped=1' \
   && grep -qF '#### `qwen38-flash-next`' "$tmp/body-both.md" \
   && grep -qF '#### `qwen4-35b-a3b-ht4`' "$tmp/body-both.md" \
   && [ "$(grep -cF '#### Download exclusions (re-derived for the new tree)' "$tmp/body-both.md")" -eq 2 ] \
   && grep -qF 'qwen38-newcheckpoint.hgn' "$tmp/body-both.md" \
   && grep -qF 'qwen4-newcheckpoint.hgn' "$tmp/body-both.md"; then
  echo "ok: both-profiles bump writes one PR body with both sections"
else
  echo "FAIL: both-profiles bump (rc=$both_rc): $both_out" >&2
  [ -s "$tmp/body-both.md" ] && cat "$tmp/body-both.md" >&2
  exit 1
fi
python3 - "$tmp/profiles.json" "$qwen38_new" "$qwen4_new_b" <<'PY'
import json
import sys

path, qwen38_new, qwen4_new = sys.argv[1], sys.argv[2], sys.argv[3]
profiles = json.load(open(path, encoding="utf-8"))
if profiles["qwen38-flash-next"]["revision"] != qwen38_new:
    raise SystemExit("FAIL: qwen3.8 revision not patched when both profiles moved")
if profiles["qwen4-35b-a3b-ht4"]["revision"] != qwen4_new:
    raise SystemExit("FAIL: qwen4 revision not patched when both profiles moved")
if profiles["qwen38-flash-next"]["exclude"] != [
    "qwen38-flash-next-w4b*",
    "qwen38-newcheckpoint.hgn",
]:
    raise SystemExit(
        f"FAIL: qwen3.8 exclude not re-derived when both moved: {profiles['qwen38-flash-next']['exclude']}"
    )
if profiles["qwen4-35b-a3b-ht4"]["exclude"] != ["qwen4-newcheckpoint.hgn"]:
    raise SystemExit(
        f"FAIL: qwen4 exclude not re-derived when both moved: {profiles['qwen4-35b-a3b-ht4']['exclude']}"
    )
print("ok: both-profiles bump patched both revisions and exclusions")
PY

# A docs-only commit on qwen4 is skipped without patching qwen4 or qwen3.8.
cp nixos/profiles.json "$tmp/profiles.json"
rm -f "$tmp/body-docs.md"
qwen4_new_c="9999999999999999999999999999999999999999"
python3 - "$tmp/same-tree.json" <<'PY'
import json
import sys

json.dump(
    [
        {
            "type": "file",
            "path": "model.hgn",
            "size": 1024 ** 3,
            "lfs": {"oid": "c" * 64, "size": 1024 ** 3},
        },
        {"type": "file", "path": "README.md", "size": 100, "blobId": "d" * 40},
    ],
    open(sys.argv[1], "w", encoding="utf-8"),
)
PY
set +e
docs_out="$(env -u WEIGHTS_REPO -u WEIGHTS_REPOS \
  PATH="$tmp/bin:$PATH" \
  MODULE="$tmp/module.nix" \
  PROFILES_FILE="$tmp/profiles.json" \
  BODY_FILE="$tmp/body-docs.md" \
  TARGET=0.23.6 \
  STUB_QWEN38_SHA="$qwen38_cur" \
  STUB_QWEN4_SHA="$qwen4_new_c" \
  STUB_TREE_FILE="$tmp/same-tree.json" \
  ./scripts/bump-image.sh 2>&1)"
docs_rc=$?
set -e
if [ "$docs_rc" -eq 0 ] \
   && printf '%s\n' "$docs_out" | grep -qF 'changed=false' \
   && printf '%s\n' "$docs_out" | grep -qF 'weights_changed=false' \
   && printf '%s\n' "$docs_out" | grep -qF 'weights_noop=true' \
   && printf '%s\n' "$docs_out" | grep -qF 'qwen4-35b-a3b-ht4' \
   && printf '%s\n' "$docs_out" | grep -qF 'skipped (docs-only)' \
   && [ ! -e "$tmp/body-docs.md" ]; then
  echo "ok: qwen4 docs-only commit is skipped"
else
  echo "FAIL: qwen4 docs-only commit (rc=$docs_rc): $docs_out" >&2
  exit 1
fi
python3 - "$tmp/profiles.json" "$qwen4_cur" "$qwen38_cur" <<'PY'
import json
import sys

path, qwen4_cur, qwen38_cur = sys.argv[1], sys.argv[2], sys.argv[3]
profiles = json.load(open(path, encoding="utf-8"))
if profiles["qwen4-35b-a3b-ht4"]["revision"] != qwen4_cur:
    raise SystemExit("FAIL: docs-only qwen4 commit changed the pin")
if profiles["qwen38-flash-next"]["revision"] != qwen38_cur:
    raise SystemExit("FAIL: docs-only qwen4 commit changed qwen3.8 pin")
print("ok: docs-only qwen4 commit left both pins untouched")
PY

if cmp -s nixos/module.nix "$tmp/module.before"; then
  echo "ok: real nixos/module.nix untouched by multi-profile fixtures"
else
  echo "FAIL: multi-profile fixture rewrote real nixos/module.nix" >&2
  exit 1
fi
if cmp -s nixos/profiles.json "$tmp/profiles.before"; then
  echo "ok: real nixos/profiles.json untouched by multi-profile fixtures"
else
  echo "FAIL: multi-profile fixture rewrote real nixos/profiles.json" >&2
  exit 1
fi
