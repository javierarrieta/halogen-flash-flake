#!/usr/bin/env bash
# Bump the pinned halogen-flash-server image and tracked weights revision.
#
# Neither is a flake input: the `image` option default lives in nixos/module.nix
# and the tracked weights pin lives in nixos/profiles.json for the ~118 GiB
# HuggingFace checkpoint. So no Nix-aware bot (Dependabot's nix ecosystem
# included -- it only rewrites flake.lock / input URLs) can see them. This
# script is the missing hop:
#
#   1. resolve the newest semver tag published on GHCR (anonymous pull token)
#   2. read the upstream HEAD sha of the weights repo on HuggingFace
#   3. compare BOTH against what nixos/module.nix pins, independently
#   4. patch whichever moved and write a PR body carrying the upstream
#      contract diff, so a human can review before merging
#
# Why the weights are checked separately: they move on their own schedule.
# A new checkpoint with no new image tag would otherwise go unnoticed until
# some later image bump happened to surface the sha.
#
# Nothing is pulled or run here. This script only opens a PR; merging stays
# a human decision, and the image is pulled on the host at service start.
#
# Outputs (written to $GITHUB_OUTPUT when present):
#   current          image tag pinned before the run
#   current_digest   image digest pinned before the run
#   new              newest upstream image tag
#   digest           manifest digest of the new tag ("" if unavailable)
#   current_weights  summary of every tracked profile's pinned revision
#   new_weights      summary of changed profiles' upstream HEAD shas
#   weights_details  markdown bullet list describing every tracked profile
#   hf_modified      upstream weights lastModified timestamp (last profile probed)
#   image_changed    "true" if the image reference needs patching
#   weights_changed  "true" if any tracked profile's revision needs patching
#   weights_content  "same" | "different" | "unknown": did the bytes the engine
#                        reads actually move between the two revisions
#   weights_noop     "true" if a revision moved but no downloaded byte did
#   changed          "true" if either does (module.nix or profiles.json was patched)
#   reason           "bump" | "tag-moved" | "none" (image-side only)
#   exclude_changed  "true" if any tracked profile's exclude list was re-patched
#   download_gib     projected download (GiB), summed across changed profiles
#   excluded_gib     projected skipped size (GiB), summed across changed profiles
#   exclude_added    count of brand-new large files auto-excluded
#   exclude_dropped  count of stale patterns removed
#   exclude_over_budget "true" if projected download exceeds the budget
#   exclude_review   "true" if a human must confirm the exclude changes
#   branch           branch name to commit the patch to
#   pr_title         commit message / PR title
#
# Environment overrides (all optional):
#   IMAGE, UPSTREAM_REPO, WEIGHTS_REPO, WEIGHTS_REPOS, MODULE, PROFILES_FILE,
#   BODY_FILE, TARGET
#   WEIGHTS_REPOS  whitespace-separated list of HuggingFace repos to track
#                  (default: every built-in profile repo below)
#   WEIGHTS_REPO   single-repo override (kept for manual runs/tests)
#   TARGET  pin to a specific tag instead of the newest on GHCR (used by
#           `workflow_dispatch`); must exist in the registry's tag list.
#   EXCLUDE_MIN_GIB      min size (GiB) for a brand-new file to be auto-excluded
#                        on a weights bump (default 2)
#   DOWNLOAD_BUDGET_GIB  projected-download budget (GiB) above which the PR is
#                        flagged for review (default 200)
set -euo pipefail

IMAGE="${IMAGE:-ghcr.io/peonist-ai/halogen-flash-server}"
UPSTREAM_REPO="${UPSTREAM_REPO:-peonist-ai/halogen-flash-server}"
MODULE="${MODULE:-nixos/module.nix}"
PROFILES_FILE="${PROFILES_FILE:-nixos/profiles.json}"
BODY_FILE="${BODY_FILE:-${RUNNER_TEMP:-/tmp}/halogen-bump-body.md}"
TARGET="${TARGET:-}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# The bump tracks profiles by the repo named in profiles.json, never by a
# fixed profile name. By default both built-in profile repos (qwen3.8 and
# qwen4) are tracked independently; WEIGHTS_REPOS/WEIGHTS_REPO narrow the set.

# Path within GHCR's API namespace (strip the registry host).
GHCR_PATH="${IMAGE#ghcr.io/}"

# `head -n` closes the pipe early and SIGPIPEs the producer, which `set -o
# pipefail` turns into a spurious 141. sed reads everything, so it is safe.
head_n() { sed -n "1,$1p"; }

out() {
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf '%s=%s\n' "$1" "$2" >>"$GITHUB_OUTPUT"
  fi
  printf '%s=%s\n' "$1" "$2"
}

# --- 1. newest semver tag on GHCR -------------------------------------------
# The tag list is paginated by `n`; 1000 covers us for years. `latest` is
# deliberately ignored -- it is not a version we can review a diff against.
pull_token="$(curl -fsSL --retry 3 \
  "https://ghcr.io/token?scope=repository:${GHCR_PATH}:pull" | jq -r '.token')"

tag_list="$(curl -fsSL --retry 3 \
  -H "Authorization: Bearer ${pull_token}" \
  "https://ghcr.io/v2/${GHCR_PATH}/tags/list?n=1000" \
  | jq -r '.tags[]?' \
  | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$')"

if [ -n "${TARGET}" ]; then
  new="${TARGET}"
  if ! printf '%s\n' "${tag_list}" | grep -qxF "${new}"; then
    echo "::error::requested target ${new} is not a published tag for ${IMAGE}" >&2
    exit 1
  fi
else
  new="$(printf '%s\n' "${tag_list}" | sort -V | tail -n1)"
fi

if [ -z "${new}" ]; then
  echo "::error::no semver tags found for ${IMAGE} on GHCR" >&2
  exit 1
fi

# --- 2. current image pin ---------------------------------------------------
# Python rather than grep/sed: the image reference is a literal we must match
# exactly, and re.escape() beats hand-rolled BRE escaping. The existing pin
# may or may not carry a digest; capture both so a tag that moved upstream is
# detectable rather than silently ignored.
read -r cur cur_digest < <(python3 - "${MODULE}" "${IMAGE}" <<'PY'
import re, sys

path, image = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as fh:
    text = fh.read()
match = re.search(
    re.escape(image) + r':(\d+\.\d+\.\d+)(?:@(sha256:[0-9a-f]{64}))?"', text
)
if match:
    print(match.group(1), match.group(2) or "")
else:
    print("")
PY
)

if [ -z "${cur}" ]; then
  echo "::error::could not find a pinned ${IMAGE}:<version> in ${MODULE}" >&2
  exit 1
fi

out current "${cur}"
out current_digest "${cur_digest}"
out new "${new}"

# --- 3. image digest (best effort) ------------------------------------------
# The release is an OCI image manifest; GHCR 404s unless the Accept header
# names that media type explicitly. Fetched BEFORE the up-to-date check: the
# comparison below reads it, and `set -u` would abort on an unset variable.
digest="$(curl -fsSL --retry 3 -o /dev/null -w '%header{docker-content-digest}' \
  -H "Authorization: Bearer ${pull_token}" \
  -H "Accept: application/vnd.oci.image.manifest.v1+json" \
  "https://ghcr.io/v2/${GHCR_PATH}/manifests/${new}" 2>/dev/null || true)"
out digest "${digest}"

# --- 4. weights: tracked profile pins and upstream HEAD ---------------------
# Every tracked profile is checked independently, so one profile moving while
# another stays put opens a PR for the one that moved and leaves the other
# untouched. WEIGHTS_REPO still pins a single repo (manual runs/tests);
# WEIGHTS_REPOS overrides the tracked list; by default every profile in
# profiles.json is tracked (looked up by repo, not by profile name).
weight_repos=()
if [ -n "${WEIGHTS_REPOS:-}" ]; then
  read -r -a weight_repos <<<"${WEIGHTS_REPOS}"
elif [ -n "${WEIGHTS_REPO:-}" ]; then
  weight_repos=("${WEIGHTS_REPO}")
else
  repos_err="$(mktemp)"
  if ! repo_list="$(python3 - "${PROFILES_FILE}" "${SCRIPT_DIR}" 2>"${repos_err}" <<'PY'
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[2])
from bump_profiles import load_profiles

for profile in load_profiles(sys.argv[1]).values():
    if isinstance(profile, dict) and isinstance(profile.get("repo"), str) and profile["repo"]:
        print(profile["repo"])
PY
)"; then
    repos_err_msg="$(awk 'NF { last = $0 } END { print last }' "${repos_err}" 2>/dev/null || true)"
    echo "::error::could not read tracked profile repos from ${PROFILES_FILE}: ${repos_err_msg}" >&2
    rm -f "${repos_err}"
    exit 1
  fi
  rm -f "${repos_err}"
  if [ -z "${repo_list}" ]; then
    echo "::error::no profiles with a repo found in ${PROFILES_FILE}" >&2
    exit 1
  fi
  mapfile -t weight_repos <<<"${repo_list}"
fi

w_profile=()
w_repo=()
w_cur=()
w_new=()
w_modified=()
w_probe=()
w_content=()
w_noop=()
w_changed=()
w_exclude_changed=()
w_exclude_report=()
w_download_gib=()
w_excluded_gib=()
w_exclude_added=()
w_exclude_dropped=()
w_exclude_over_budget=()
w_exclude_review=()

for i in "${!weight_repos[@]}"; do
  repo="${weight_repos[$i]}"
  w_repo[$i]="${repo}"
  w_exclude_changed[$i]="false"
  w_exclude_report[$i]=""
  w_download_gib[$i]=""
  w_excluded_gib[$i]=""
  w_exclude_added[$i]="0"
  w_exclude_dropped[$i]="0"
  w_exclude_over_budget[$i]="false"
  w_exclude_review[$i]="false"

  # Read and validated before any decision, so a missing/duplicate profile for
  # one repo aborts before the other repo is patched.
  w_err="$(mktemp)"
  if ! identity="$(python3 - "${PROFILES_FILE}" "${repo}" "${SCRIPT_DIR}" 2>"${w_err}" <<'PY'
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[3])
from bump_profiles import find_profile_by_repo, load_profiles
from bump_profiles import read_revision

profiles = load_profiles(sys.argv[1])
name, _profile = find_profile_by_repo(profiles, sys.argv[2])
print(name)
print(read_revision(sys.argv[1], sys.argv[2]))
PY
)"; then
    rev_err="$(awk 'NF { last = $0 } END { print last }' "${w_err}" 2>/dev/null || true)"
    echo "::error::could not read tracked profile revision for ${repo}: ${rev_err}" >&2
    rm -f "${w_err}"
    exit 1
  fi
  rm -f "${w_err}"
  w_profile[$i]="$(printf '%s\n' "${identity}" | sed -n '1p')"
  w_cur[$i]="$(printf '%s\n' "${identity}" | sed -n '2p')"

  hf_json="$(curl -fsSL --retry 2 \
    "https://huggingface.co/api/models/${repo}" 2>/dev/null || true)"
  new_weights="$(printf '%s' "${hf_json}" \
    | jq -r '.sha // empty' 2>/dev/null || true)"
  hf_modified="$(printf '%s' "${hf_json}" \
    | jq -r '.lastModified // empty' 2>/dev/null || true)"
  w_new[$i]="${new_weights}"
  w_modified[$i]="${hf_modified}"

  # An unreachable API must be loud even when nothing else changed: without
  # this, a run that could not check the weights looks identical to a run
  # that checked them and found them current. The PR-body note only exists
  # when a PR is opened, so the annotation is what covers the quiet case.
  weights_probe="ok"
  if [ -z "${new_weights}" ]; then
    weights_probe="failed"
    echo "::warning::could not read ${repo} from the HuggingFace API; the weights revision was NOT verified this run." >&2
  fi
  w_probe[$i]="${weights_probe}"

  # --- 4b. did the weights commit move any byte the engine reads? ----------
  # A commit id is not a content hash. Upstream commits the weights repo with
  # huggingface_hub on its own schedule and most of those commits re-upload
  # README.md only: every .hgn and every tokenizer file is untouched and carries
  # the same sha256. Judging the pin on the commit id alone therefore opens a bump
  # PR for a change that downloads nothing new -- and taking such a commit is not
  # free. The module keys its version dir and its fetch-completion marker on the
  # commit id rather than the content, so a new id re-fetches the whole profile
  # set into a second tree to end up with bytes the running server already has,
  # then restarts to load them.
  #
  # So the revision counts as moved only when the bytes that would actually be
  # fetched moved. "Fetched" means the files the engine reads -- *.hgn plus
  # tokenizer/ -- minus what that profile's exclude list skips. Repo documentation
  # (README.md, halogen.jpg, .gitattributes) is left out of the fingerprint: the
  # container never reads it and the server never validates it.
  #
  # "unknown" is deliberately NOT treated as unchanged. If either tree cannot be
  # read the run falls back to the old behaviour and opens the PR: a missed real
  # weights bump is far worse than a spurious one.
  weights_content="unknown"
  if [ -n "${new_weights}" ] && [ "${new_weights}" != "${w_cur[$i]}" ]; then
    wt_old="$(mktemp)"; wt_new="$(mktemp)"; wt_err="$(mktemp)"
    curl -fsSL --retry 2 "https://huggingface.co/api/models/${repo}/tree/${w_cur[$i]}?recursive=true" -o "${wt_old}" 2>/dev/null || true
    curl -fsSL --retry 2 "https://huggingface.co/api/models/${repo}/tree/${new_weights}?recursive=true" -o "${wt_new}" 2>/dev/null || true
    if ! weights_content="$(python3 - "${PROFILES_FILE}" "${repo}" "${wt_old}" "${wt_new}" "${SCRIPT_DIR}" 2>"${wt_err}" <<'PY'
import json, sys, fnmatch, hashlib

profiles_path, weights_repo, old_p, new_p, script_dir = sys.argv[1:6]
sys.dont_write_bytecode = True
sys.path.insert(0, script_dir)
from bump_profiles import read_exclude


def load(p):
    try:
        with open(p) as fh:
            data = json.load(fh)
    except Exception:
        return None
    if not isinstance(data, list):
        return None
    out = {}
    for e in data:
        if e.get("type") != "file":
            continue
        path = e.get("path", "")
        # Only what the engine reads. Repo docs are not part of what the pin
        # means, so a docs-only commit must not move it.
        if not (path.endswith(".hgn") or path.startswith("tokenizer/")):
            continue
        oid = (e.get("lfs") or {}).get("oid") or e.get("blobId") or ""
        size = (e.get("lfs") or {}).get("size") or e.get("size") or 0
        out[path] = f"{oid}:{size}"
    return out


pats = read_exclude(profiles_path, weights_repo)


def fingerprint(files):
    items = sorted(
        f"{p}={v}"
        for p, v in files.items()
        if not any(fnmatch.fnmatch(p, pat) for pat in pats)
    )
    return hashlib.sha256("\n".join(items).encode()).hexdigest(), len(items)


old, new = load(old_p), load(new_p)
if old is None or new is None or not old or not new:
    print("unknown")
    sys.exit(0)
print("same" if fingerprint(old)[0] == fingerprint(new)[0] else "different")
PY
)"; then
      fingerprint_err="$(awk 'NF { last = $0 } END { print last }' "${wt_err}" 2>/dev/null || true)"
      echo "::warning::could not fingerprint weights content for ${repo}: ${fingerprint_err}" >&2
      weights_content="unknown"
    fi
    rm -f "${wt_old}" "${wt_new}" "${wt_err}"
  fi
  [ -n "${weights_content}" ] || weights_content="unknown"
  w_content[$i]="${weights_content}"

  weights_changed="false"
  weights_noop="false"
  if [ -n "${new_weights}" ] && [ "${new_weights}" != "${w_cur[$i]}" ]; then
    if [ "${weights_content}" = "same" ]; then
      # The commit moved; nothing the engine loads did. Say so loudly in the log,
      # because the alternative reading of "no PR opened" is "the bot is broken".
      weights_noop="true"
      echo "weights ${repo} ${w_cur[$i]} -> ${new_weights} moves no byte the engine reads (docs-only upstream commit); leaving the pin at ${w_cur[$i]}."
    else
      weights_changed="true"
    fi
  fi
  w_changed[$i]="${weights_changed}"
  w_noop[$i]="${weights_noop}"
done

# --- 5. what actually changed -----------------------------------------------
# Each artifact is judged on its own, so a weights-only release still opens
# a PR. An unreachable HuggingFace API is NOT counted as a change: we
# cannot claim a sha we could not read, and a false positive would open a PR
# that patches nothing. It is surfaced in the body instead.
image_changed="false"
if [ "${cur}" != "${new}" ] || { [ -n "${digest}" ] && [ "${cur_digest}" != "${digest}" ]; }; then
  image_changed="true"
fi

weights_changed_any="false"
weights_noop_any="false"
weights_probe_any_failed="false"
weights_content_any="unknown"
current_weights_summary=""
new_weights_summary=""
for i in "${!weight_repos[@]}"; do
  if [ "${w_changed[$i]}" = "true" ]; then weights_changed_any="true"; fi
  if [ "${w_noop[$i]}" = "true" ]; then weights_noop_any="true"; fi
  if [ "${w_probe[$i]}" = "failed" ]; then weights_probe_any_failed="true"; fi
  if [ "${w_changed[$i]}" = "true" ]; then
    weights_content_any="different"
  elif [ "${w_content[$i]:-unknown}" != "unknown" ] && [ "${weights_content_any}" != "different" ]; then
    weights_content_any="${w_content[$i]}"
  fi
  cur_item="${w_profile[$i]}@${w_cur[$i]}"
  if [ -z "${current_weights_summary}" ]; then
    current_weights_summary="${cur_item}"
  else
    current_weights_summary="${current_weights_summary}, ${cur_item}"
  fi
  if [ "${w_changed[$i]}" = "true" ]; then
    new_item="${w_profile[$i]}@${w_new[$i]}"
    if [ -z "${new_weights_summary}" ]; then
      new_weights_summary="${new_item}"
    else
      new_weights_summary="${new_weights_summary}, ${new_item}"
    fi
  fi
done

out image_changed "${image_changed}"
out weights_changed "${weights_changed_any}"
out weights_noop "${weights_noop_any}"
out weights_content "${weights_content_any}"
out weights_probe "$([ "${weights_probe_any_failed}" = "true" ] && echo failed || echo ok)"
out current_weights "${current_weights_summary}"
out new_weights "${new_weights_summary}"

build_weights_details() {
  local i repo profile cur new
  for i in "${!weight_repos[@]}"; do
    repo="${w_repo[$i]}"
    profile="${w_profile[$i]}"
    cur="${w_cur[$i]}"
    new="${w_new[$i]}"
    if [ "${w_changed[$i]}" = "true" ]; then
      echo "- weights \`${profile}\` (\`${repo}\`): \`${cur}\` -> \`${new}\` (${w_modified[$i]:-unknown})"
      if [ "${w_exclude_changed[$i]}" = "true" ]; then
        echo "  - download.exclude re-derived for \`${profile}\` (projected download \`${w_download_gib[$i]:-?}\` GiB)"
        if [ "${w_exclude_review[$i]}" = "true" ]; then
          echo "  - **exclude changes need review for \`${profile}\`**"
        fi
      fi
    elif [ "${w_noop[$i]}" = "true" ]; then
      echo "- weights \`${profile}\` (\`${repo}\`): \`${cur}\` -> \`${new}\` skipped (docs-only)"
    elif [ "${w_probe[$i]}" = "failed" ]; then
      echo "- weights \`${profile}\` (\`${repo}\`): **not verified** (HuggingFace API unreachable); pinned \`${cur}\`"
    else
      echo "- weights \`${profile}\` (\`${repo}\`): \`${cur}\` current"
    fi
  done
}

out_block() {
  local key="$1" value="$2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    local delim="EOF_${key}_$$"
    {
      printf '%s<<%s\n' "${key}" "${delim}"
      printf '%s\n' "${value}"
      printf '%s\n' "${delim}"
    } >>"${GITHUB_OUTPUT}"
  fi
  printf '%s<<EOF\n' "${key}"
  printf '%s\n' "${value}"
  printf '%s\n' "EOF"
}

if [ "${image_changed}" = "false" ] && [ "${weights_changed_any}" = "false" ]; then
  echo "already current: image ${cur}, weights ${current_weights_summary:-unpinned}."
  out_block weights_details "$(build_weights_details)"
  out changed "false"
  exit 0
fi

reason="none"
if [ "${image_changed}" = "true" ]; then
  # A tag that moved under us is a change worth a PR even when the version
  # string is unchanged -- the reviewed artifact and the registry's current
  # one are different bytes.
  if [ "${cur}" = "${new}" ]; then
    reason="tag-moved"
  else
    reason="bump"
  fi
fi
out reason "${reason}"

# --- 6. upstream contract diff (image only) ---------------------------------
# GitHub's compare API gives per-file patches without a clone. The git tags
# are `v`-prefixed while the image tags are not.
#
# `patch` is null when a file is too large for the API, and the whole
# compare 404s if a tag is missing (e.g. a pin that predates upstream
# tagging), so every fetch here is optional and degrades to "could not
# fetch". Skipped entirely on a weights-only bump: there is no image diff.
compose_patch=""
flags_patch=""
changelog=""
commit_list=""

if [ "${image_changed}" = "true" ]; then
  compare_json="$(curl -fsSL --retry 3 \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${UPSTREAM_REPO}/compare/v${cur}...v${new}" \
    2>/dev/null || true)"

  file_patch() { # file_patch <filename> <max lines>
    printf '%s' "${compare_json}" | jq -r --arg f "$1" '
      (.files // [] | map(select(.filename == $f)) | .[0].patch // empty)
    ' 2>/dev/null | head_n "$2"
  }

  commit_list="$(printf '%s' "${compare_json}" | jq -r '
    (.commits // [])[] | "- \(.sha[0:7]) \(.commit.message | split("\n")[0])"
  ' 2>/dev/null | head_n 40 || true)"

  compose_patch="$(file_patch docker-compose.yml 120)"
  flags_patch="$(file_patch docs/FLAGS.md 80)"

  # CHANGELOG slice: headings are `## <version>` (unprefixed). Take
  # everything from the new version down to (not including) the currently
  # pinned one.
  changelog="$(curl -fsSL --retry 3 \
    "https://raw.githubusercontent.com/${UPSTREAM_REPO}/v${new}/CHANGELOG.md" \
    2>/dev/null | awk -v new="## ${new}" -v cur="## ${cur}" '
      index($0, new) == 1 { keep = 1 }
      keep && index($0, cur) == 1 { exit }
      keep { print }
    ' | head_n 200 || true)"
fi

# --- 7. patch the module and tracked profiles -------------------------------
# Each artifact is patched only if it moved, so a weights-only PR carries no
# image change and vice versa.

# Rewrite the whole reference (version and any existing digest) so the pin
# never ends up with a stale digest glued onto a new tag.
if [ "${image_changed}" = "true" ]; then
python3 - "${MODULE}" "${IMAGE}" "${new}" "${digest}" <<'PY'
import re, sys

path, image, new, digest = sys.argv[1:5]
pattern = re.escape(image) + r':\d+\.\d+\.\d+(?:@sha256:[0-9a-f]{64})?'
replacement = f"{image}:{new}" + (f"@{digest}" if digest else "")

with open(path, encoding="utf-8") as fh:
    text = fh.read()

new_text, count = re.subn(pattern, replacement, text)
if count == 0:
    sys.exit(f"no pinned reference for {image!r} found in {path}; refusing to patch")

with open(path, "w", encoding="utf-8") as fh:
    fh.write(new_text)
print(f"patched {count} occurrence(s) -> {replacement}")
PY
fi

# Patch each moved profile's revision, then re-derive that profile's download
# exclusions. Every tracked profile was validated in phase 1, so a failure here
# is a real write/parse error rather than an unknown repo. The exclude list is a
# curated denylist of large unused checkpoints; it must be revisited whenever
# the weights revision moves, or a bump silently pulls the whole repo and
# overflows the volume. This automates that hop per profile: it projects the
# download against the new tree, drops patterns that match nothing, and
# auto-excludes brand-new large files. It never auto-excludes a file already
# downloaded at the previous revision (v2/ngram are huge but needed) -- only
# files absent from the old tree, which a human confirms the engine does not
# need before merging. Runs only when the revision moved: on an image-only bump
# the tree is unchanged and re-patching would open a no-op PR.
EXCLUDE_MIN_GIB="${EXCLUDE_MIN_GIB:-2}"
DOWNLOAD_BUDGET_GIB="${DOWNLOAD_BUDGET_GIB:-200}"
for i in "${!weight_repos[@]}"; do
  [ "${w_changed[$i]}" = "true" ] || continue
  repo="${w_repo[$i]}"
  cur_weights="${w_cur[$i]}"
  new_weights="${w_new[$i]}"

  patch_err="$(mktemp)"
  if ! python3 - "${PROFILES_FILE}" "${repo}" "${new_weights}" "${SCRIPT_DIR}" 2>"${patch_err}" <<'PY'
import sys

sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[4])
from bump_profiles import patch_revision

patch_revision(sys.argv[1], sys.argv[2], sys.argv[3])
print(f"patched profile for {sys.argv[2]} -> {sys.argv[3]}")
PY
  then
    rev_err="$(awk 'NF { last = $0 } END { print last }' "${patch_err}" 2>/dev/null || true)"
    echo "::error::could not patch tracked profile revision for ${repo}: ${rev_err}" >&2
    rm -f "${patch_err}"
    exit 1
  fi
  rm -f "${patch_err}"

  old_tree="$(mktemp)"; new_tree="$(mktemp)"; excl_report="$(mktemp)"; excl_vars="$(mktemp)"
  curl -fsSL --retry 2 "https://huggingface.co/api/models/${repo}/tree/${cur_weights}?recursive=true" -o "${old_tree}" 2>/dev/null || true
  curl -fsSL --retry 2 "https://huggingface.co/api/models/${repo}/tree/${new_weights}?recursive=true" -o "${new_tree}" 2>/dev/null || true

  if python3 - "${PROFILES_FILE}" "${repo}" "${old_tree}" "${new_tree}" "${EXCLUDE_MIN_GIB}" "${DOWNLOAD_BUDGET_GIB}" "${excl_report}" "${SCRIPT_DIR}" > "${excl_vars}" 2>"${excl_vars}.err" <<'PY'
import json, sys, fnmatch

# argv: profiles_path weights_repo old_tree new_tree min_gib budget report_path script_dir
profiles_path, weights_repo, old_tree_p, new_tree_p, min_gib, budget, report_p, script_dir = sys.argv[1:9]
min_gib = float(min_gib); budget = float(budget)
sys.dont_write_bytecode = True
sys.path.insert(0, script_dir)
from bump_profiles import patch_exclude, read_exclude
GIB = 1024 ** 3


def load(p):
    try:
        with open(p) as fh:
            data = json.load(fh)
    except Exception:
        return None
    if not isinstance(data, list):
        return None
    out = []
    for e in data:
        if e.get("type") != "file":
            continue
        size = (e.get("lfs") or {}).get("size") or e.get("size") or 0
        out.append((e.get("path", ""), int(size)))
    return out


def matched(path, pats):
    return any(fnmatch.fnmatch(path, p) for p in pats)


def gib(s):
    return f"{s / GIB:.1f} GiB"


new_files = load(new_tree_p)
old_files = load(old_tree_p)

cur_patterns = read_exclude(profiles_path, weights_repo)

if new_files is None:
    print("exclude_changed=false")
    open(report_p, "w").write("")
    sys.exit(0)

# stale: current patterns matching nothing in the new tree
stale = [p for p in cur_patterns if not any(fnmatch.fnmatch(fp, p) for fp, _ in new_files)]

# previously-downloaded names: old tree minus current excludes. If the old tree
# is unavailable, treat every new file as known so nothing is auto-added.
if old_files is not None:
    old_all = {p for p, _ in old_files}
else:
    old_all = {p for p, _ in new_files}

min_bytes = min_gib * GIB
added = [p for p, s in new_files
         if not matched(p, cur_patterns) and s >= min_bytes and p not in old_all]

kept = [p for p in cur_patterns if p not in stale]
final = kept + sorted(set(added))
exclude_changed = "true" if sorted(final) != sorted(cur_patterns) else "false"

dl = [(p, s) for p, s in new_files if not matched(p, final)]
ex = [(p, s) for p, s in new_files if matched(p, final)]
dl_gib = sum(s for _, s in dl) / GIB
ex_gib = sum(s for _, s in ex) / GIB
over = dl_gib > budget
review = "true" if (added or over or stale) else "false"

if exclude_changed == "true":
    try:
        patch_exclude(profiles_path, weights_repo, final)
    except ValueError as exc:
        sys.exit(str(exc))

print(f"exclude_changed={exclude_changed}")
print(f"download_gib={dl_gib:.1f}")
print(f"excluded_gib={ex_gib:.1f}")
print(f"exclude_added={len(added)}")
print(f"exclude_dropped={len(stale)}")
print(f"exclude_over_budget={'true' if over else 'false'}")
print(f"exclude_review={review}")

lines = ["#### Download exclusions (re-derived for the new tree)", "",
         f"Projected download with the final exclude list: **{dl_gib:.1f} GiB** "
         f"(skipped {ex_gib:.1f} GiB). Budget {budget:.0f} GiB."]
if over:
    lines += ["", f"> **Over budget**: projected download {dl_gib:.1f} GiB exceeds "
                  f"{budget:.0f} GiB. Largest non-excluded files are candidates to exclude."]
lines += ["", f"- exclude list: `{', '.join(cur_patterns) or '(empty)'}` -> "
              f"`{', '.join(final) or '(empty)'}`"]
if added:
    lines += ["", f"- **auto-excluded {len(added)} new large file(s)** (in the new tree, "
                  f"absent from the previous one, >= {min_gib:g} GiB). Confirm the engine "
                  f"does NOT need these before merging:"]
    for p, s in sorted([(p, s) for p, s in new_files if p in added], key=lambda x: -x[1]):
        lines.append(f"    - `{p}` ({gib(s)})")
if stale:
    lines += ["", f"- dropped stale pattern(s) matching nothing in the new tree: `{', '.join(stale)}`"]
lines += ["", "<details><summary>per-file projection</summary>", "",
          "| file | size | action |", "|---|---|---|"]
for p, s in sorted(new_files, key=lambda x: -x[1]):
    lines.append(f"| `{p}` | {gib(s)} | {'skip' if matched(p, final) else 'fetch'} |")
lines += ["", "</details>"]
open(report_p, "w").write("\n".join(lines) + "\n")
PY
  then
    while IFS='=' read -r k v; do
      case "${k}" in
        exclude_changed) w_exclude_changed[$i]="${v}" ;;
        download_gib) w_download_gib[$i]="${v}" ;;
        excluded_gib) w_excluded_gib[$i]="${v}" ;;
        exclude_added) w_exclude_added[$i]="${v}" ;;
        exclude_dropped) w_exclude_dropped[$i]="${v}" ;;
        exclude_over_budget) w_exclude_over_budget[$i]="${v}" ;;
        exclude_review) w_exclude_review[$i]="${v}" ;;
      esac
    done < "${excl_vars}"
    if [ -s "${excl_report}" ]; then
      w_exclude_report[$i]="$(cat "${excl_report}")"
    fi
  else
    exclude_err="$(awk 'NF { last = $0 } END { print last }' "${excl_vars}.err" 2>/dev/null || true)"
    echo "::warning::could not re-derive download exclusions for ${repo}: ${exclude_err}" >&2
    w_exclude_changed[$i]="false"
  fi
  rm -f "${old_tree}" "${new_tree}" "${excl_report}" "${excl_vars}" "${excl_vars}.err"
done

exclude_changed_any="false"
exclude_review_any="false"
exclude_over_budget_any="false"
exclude_added_total=0
exclude_dropped_total=0
download_values=""
excluded_values=""
for i in "${!weight_repos[@]}"; do
  if [ "${w_exclude_changed[$i]}" = "true" ]; then exclude_changed_any="true"; fi
  if [ "${w_exclude_review[$i]}" = "true" ]; then exclude_review_any="true"; fi
  if [ "${w_exclude_over_budget[$i]}" = "true" ]; then exclude_over_budget_any="true"; fi
  exclude_added_total=$((exclude_added_total + w_exclude_added[$i]))
  exclude_dropped_total=$((exclude_dropped_total + w_exclude_dropped[$i]))
  if [ -n "${w_download_gib[$i]:-}" ]; then
    download_values="${download_values}${w_download_gib[$i]}
"
  fi
  if [ -n "${w_excluded_gib[$i]:-}" ]; then
    excluded_values="${excluded_values}${w_excluded_gib[$i]}
"
  fi
done
download_gib="$(printf '%s' "${download_values}" | awk 'NF { s += $1 } END { if (NR) printf "%.1f", s }')"
excluded_gib="$(printf '%s' "${excluded_values}" | awk 'NF { s += $1 } END { if (NR) printf "%.1f", s }')"

out exclude_changed "${exclude_changed_any}"
out download_gib "${download_gib}"
out excluded_gib "${excluded_gib}"
out exclude_added "${exclude_added_total}"
out exclude_dropped "${exclude_dropped_total}"
out exclude_over_budget "${exclude_over_budget_any}"
out exclude_review "${exclude_review_any}"

out changed "true"

changed_shorts=""
for i in "${!weight_repos[@]}"; do
  [ "${w_changed[$i]}" = "true" ] || continue
  short="${w_new[$i]:0:7}"
  if [ -z "${changed_shorts}" ]; then
    changed_shorts="${short}"
  else
    changed_shorts="${changed_shorts}-${short}"
  fi
done

if [ "${image_changed}" = "true" ] && [ "${weights_changed_any}" = "true" ]; then
  out branch "bump/halogen-image-${new}-weights-${changed_shorts}"
  out pr_title "bump: halogen-flash-server ${cur} -> ${new}, weights -> ${changed_shorts}"
elif [ "${image_changed}" = "true" ]; then
  out branch "bump/halogen-image-${new}"
  out pr_title "bump: halogen-flash-server ${cur} -> ${new}"
else
  out branch "bump/halogen-weights-${changed_shorts}"
  out pr_title "bump: halogen weights -> ${changed_shorts}"
fi

out_block weights_details "$(build_weights_details)"

# --- 8. PR body -------------------------------------------------------------
{
  echo "## What moved"
  echo
  echo "| artifact | pinned before | upstream now |"
  echo "|---|---|---|"
  if [ "${image_changed}" = "true" ]; then
    echo "| image | \`${IMAGE}:${cur}${cur_digest:+@${cur_digest}}\` | \`${IMAGE}:${new}${digest:+@${digest}}\` |"
  else
    echo "| image | \`${IMAGE}:${cur}${cur_digest:+@${cur_digest}}\` | *unchanged* |"
  fi
  for i in "${!weight_repos[@]}"; do
    label="${w_profile[$i]}"
    if [ "${w_changed[$i]}" = "true" ]; then
      echo "| weights (\`${label}\`) | \`${w_cur[$i]:-unpinned}\` | \`${w_new[$i]}\` (${w_modified[$i]:-unknown}) |"
    elif [ "${w_noop[$i]}" = "true" ]; then
      echo "| weights (\`${label}\`) | \`${w_cur[$i]:-unpinned}\` | \`${w_new[$i]}\` (*docs-only, skipped*) |"
    elif [ "${w_probe[$i]}" = "failed" ]; then
      echo "| weights (\`${label}\`) | \`${w_cur[$i]:-unpinned}\` | *not verified* |"
    else
      echo "| weights (\`${label}\`) | \`${w_cur[$i]:-unpinned}\` | *unchanged* |"
    fi
  done

  if [ "${reason}" = "tag-moved" ]; then
    echo
    echo "> **Upstream moved the \`${new}\` tag** -- same version string, different"
    echo "> bytes. Whatever is running was built from the old manifest, so this"
    echo "> diff is not the one that produced the current deployment."
  fi
  if [ "${image_changed}" = "true" ] && [ -z "${digest}" ]; then
    echo
    echo "> **Digest unavailable** (registry fetch failed): the new pin is tag-only."
    echo "> That is not safe with \`pull.enable\` -- the module warns about it."
    echo "> Re-run once the registry is reachable to get a pinned reference."
  fi
  if [ "${weights_probe_any_failed}" = "true" ]; then
    failed_repos=""
    for i in "${!weight_repos[@]}"; do
      [ "${w_probe[$i]}" = "failed" ] || continue
      if [ -z "${failed_repos}" ]; then
        failed_repos="\`${w_repo[$i]}\`"
      else
        failed_repos="${failed_repos}, \`${w_repo[$i]}\`"
      fi
    done
    echo
    echo "> **Weights probe failed**: the HuggingFace API was unreachable for"
    echo "> ${failed_repos}, so those weights were NOT checked. This PR only"
    echo "> covers what was verified; re-run to verify the failed profile(s)."
  fi
  for i in "${!weight_repos[@]}"; do
    [ "${w_noop[$i]}" = "true" ] || continue
    echo
    echo "> **Weights commit seen and deliberately not taken**: \`${w_repo[$i]}\`"
    echo "> moved to \`${w_new[$i]}\`, but every \`.hgn\` and every tokenizer file"
    echo "> carries the same sha256 as the pinned \`${w_cur[$i]}\` -- the commit is"
    echo "> documentation only. Patching the pin would re-fetch the full weights"
    echo "> tree into a second version dir to end up with bytes the running server"
    echo "> already has, so this PR leaves that pin unchanged."
  done

  weights_heading_printed="false"
  for i in "${!weight_repos[@]}"; do
    [ "${w_changed[$i]}" = "true" ] || continue
    if [ "${weights_heading_printed}" = "false" ]; then
      echo
      echo "### Weights"
      weights_heading_printed="true"
    fi
    echo
    echo "#### \`${w_profile[$i]}\` — \`${w_repo[$i]}\`"
    echo
    echo "Upstream \`${w_repo[$i]}\` moved to \`${w_new[$i]}\`"
    echo "(\`${w_modified[$i]:-unknown}\`); the module pinned \`${w_cur[$i]:-nothing}\`."
    echo
    if [ -n "${w_download_gib[$i]:-}" ]; then
      echo "Merging this changes the model, not just the server. The next service"
      echo "start on a host that has not seen this revision fetches **~${w_download_gib[$i]} GiB** in"
      echo "\`ExecStartPre\`, which can run for hours while the unit sits in"
      echo "\"activating\". The deploy needs a health-gate warmup window that outlasts"
      echo "it (\`cominGitOps.healthGate.halogenWarmupSec\`; llm01 sets 4h) or the"
      echo "gate rolls the deploy back mid-download."
    else
      echo "Merging this changes the model, not just the server. The next service"
      echo "start on a host that has not seen this revision fetches the profile's"
      echo "full weights tree in \`ExecStartPre\`, which can run for hours while"
      echo "the unit sits in \"activating\". The deploy needs a health-gate"
      echo "warmup window that outlasts it (\`cominGitOps.healthGate.halogenWarmupSec\`;"
      echo "llm01 sets 4h) or the gate rolls the deploy back mid-download."
    fi
    echo
    echo "- [ ] New checkpoint is compatible with the pinned image"
    echo "      \`${IMAGE}:${new}\`"
    echo "- [ ] Target host's warmup window covers a full fetch"
    if [ -n "${w_exclude_report[$i]:-}" ]; then
      echo
      printf '%s\n' "${w_exclude_report[$i]}"
    fi
  done

  if [ "${image_changed}" = "true" ]; then
    echo
    echo "### Image"
    echo
    echo "This is a \`${cur}\` -> \`${new}\` jump. The runtime flags in"
    echo "\`nixos/module.nix\` encode the upstream container contract as of 0.6.x"
    echo "(seccomp escape, device passthrough, \`--ipc=host\`, memlock, the tokenizer"
    echo "mount, and which port is published). Check the diff below for changes to any"
    echo "of those, and update the module in the same PR if they moved."
    echo
    echo "- [ ] Contract diff below touches nothing the module hardcodes"
    echo "      (or the module was updated to match)"
    echo "- [ ] Env var names/semantics unchanged (\`docs/FLAGS.md\` diff)"
    echo "- [ ] Engine and API still run the **same** tag (upstream issue #26:"
    echo "      version skew silently mis-routes vision requests)"
    echo "- [ ] Pulled on llm01 before deploy (skip if \`pull.enable\` is set):"
    echo "      \`sudo -u ollama HOME=/opt/llm/halogen XDG_RUNTIME_DIR=/run/user/27002 podman pull ${IMAGE}:${new}${digest:+@${digest}}\`"
    echo "- [ ] GTT budget still fits: a restart reloads ~115 GiB, and the health"
    echo "      gate rolls the deploy back if \`/health\` misses warmup"
  fi

  echo
  echo "Opened automatically by \`.github/workflows/bump-image.yml\`. **Nothing was"
  echo "pulled, deployed, or restarted by this PR** -- merging is the human gate,"
  echo "and with \`pull.enable\` on the host pulls the pinned digest itself at"
  echo "service start."

  if [ "${image_changed}" = "true" ]; then
    if [ -n "${compose_patch}" ]; then
      echo
      echo "<details><summary>docker-compose.yml diff (upstream contract)</summary>"
      echo
      echo '```diff'
      printf '%s\n' "${compose_patch}"
      echo '```'
      echo
      echo "</details>"
    fi
    if [ -n "${flags_patch}" ]; then
      echo
      echo "<details><summary>docs/FLAGS.md diff</summary>"
      echo
      echo '```diff'
      printf '%s\n' "${flags_patch}"
      echo '```'
      echo
      echo "</details>"
    fi
    if [ -n "${changelog}" ]; then
      echo
      echo "<details><summary>upstream CHANGELOG ${cur} -> ${new}</summary>"
      echo
      printf '%s\n' "${changelog}"
      echo
      echo "</details>"
    fi
    if [ -n "${commit_list}" ]; then
      echo
      echo "<details><summary>upstream commits</summary>"
      echo
      printf '%s\n' "${commit_list}"
      echo
      echo "</details>"
    fi
    if [ -z "${compose_patch}${flags_patch}${changelog}${commit_list}" ]; then
      echo
      echo "> Could not fetch the upstream diff (missing \`v${cur}\`/\`v${new}\` git"
      echo "> tags, or the GitHub API was unavailable). Review upstream by hand."
    fi
  fi
} >"${BODY_FILE}"

# --- 9. take the pings out of what was just written ---------------------------
# Everything upstream-sourced above goes in verbatim, and the upstream CHANGELOG
# thanks a reporter by handle on nearly every entry ("Thanks @pugant for the
# report"). A bare @handle in a PR body is a GitHub mention: that person is
# notified and subscribed to the thread. That is issue #50 -- PR #49 alone named
# 18 people who never asked to be here, and the schedule repeats it daily.
#
# scripts/no-mentions wraps each handle in backticks, which GitHub's mention
# filter ignores, so the name still reads and nobody is notified. Where a
# backtick would not pair with itself it substitutes a non-mention @ instead --
# see its docstring for why wrapping alone is not always enough. It runs here,
# once, over the finished body: one choke point, so no section -- this one or one
# added later -- reaches a body without passing through it.
#
# A failure here aborts the run (set -e) rather than sending the body as it was.
# A red bump is an inconvenience; pinging strangers is the complaint.
#
# Resolved to an absolute directory rather than `${BASH_SOURCE[0]%/*}`: that
# strips nothing when the script is invoked without a path component (`bash
# bump-image.sh` from scripts/), so it would look for `bump-image.sh/no-mentions`
# and set -e would take the whole bump down with it.
NO_MENTIONS_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
"${NO_MENTIONS_DIR}/no-mentions" <"${BODY_FILE}" >"${BODY_FILE}.sanitized"
# set -e covers a non-zero exit but not a zero exit with nothing useful written:
# a truncated or empty stdout would replace a good body, and the PR would open
# green carrying nothing. The tool asserts its own line count; this is the same
# assertion from the outside, where a Python bug cannot skip it.
if [ ! -s "${BODY_FILE}.sanitized" ]; then
  echo "no-mentions produced no output; refusing to replace ${BODY_FILE}" >&2
  exit 1
fi
if [ "$(wc -l <"${BODY_FILE}.sanitized")" -ne "$(wc -l <"${BODY_FILE}")" ]; then
  echo "no-mentions changed the line count of ${BODY_FILE}; refusing the body" >&2
  exit 1
fi
mv "${BODY_FILE}.sanitized" "${BODY_FILE}"

echo "PR body written to ${BODY_FILE}"
