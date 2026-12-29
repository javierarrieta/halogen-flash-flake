#!/usr/bin/env bash
# Execute the real Home Manager weights/pull scripts with temporary intent and
# state trees. Every podman, hf, and systemctl invocation is redirected to a
# stub; no real container or user-manager operation is performed.
set -uo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/logs"
bash_bin="$(command -v bash)"

status=0
ok() { printf 'ok: %s\n' "$*"; }
fail() { printf 'FAIL: %s\n' "$*" >&2; status=1; }

# The primary fixture uses the plan's BASE; the later variant adds whitespace
# to both the model and Home Manager paths.
BASE="$work/base"
HOME_DIR="$work/home with spaces"
METRICS="$work/textfiles"
INTENT_DIR="$HOME_DIR/.config/halogen-flash"
STATE_DIR="$HOME_DIR/.local/state/halogen-flash"
IMAGE="ghcr.io/peonist-ai/halogen-flash-server:0.23.12@sha256:e5ed3f95d1ce493d781e028fb04af706e2f13f1c2a73291efc854c4c29d0b36f"
DIGEST="sha256:e5ed3f95d1ce493d781e028fb04af706e2f13f1c2a73291efc854c4c29d0b36f"
LOCAL_IMAGE="localhost/halogen-flash-server:pinned"
mkdir -p "$INTENT_DIR" "$METRICS"
unset HALOGEN_IMAGE_FILE HALOGEN_STATE_DIR HALOGEN_LOCAL_IMAGE

render() { # weights|pull -> raw script on stdout
  local name="$1"
  nix eval --impure --raw --expr \
    "import ./tests/home-scripts-render.nix { script = \"$name\"; base = \"$BASE\"; homeDirectory = \"$HOME_DIR\"; metricsDir = \"$METRICS\"; }"
}

render_unit() { # weights|pull -> rendered service JSON
  local name="$1"
  nix eval --impure --json --expr \
    "import ./tests/home-scripts-render.nix { script = \"$name\"; base = \"$BASE\"; homeDirectory = \"$HOME_DIR\"; metricsDir = \"$METRICS\"; unit = true; }"
}

stubify() { # raw-script output-script [stub-dir] [use-host-tools]
  local input="$1" output="$2"
  local stub_dir="${3:-$work/bin}"
  local use_host_tools="${4:-true}"
  local timeout_bin="$(command -v timeout)"
  local grep_bin="$(command -v grep)"
  local store_binary_re="/nix/store/[^ \"']*/bin/"
  local grep_rc
  if [ "$use_host_tools" = false ]; then
    # The minimal regression must not silently use host timeout/grep tools.
    timeout_bin="$stub_dir/timeout"
    grep_bin="$stub_dir/grep"
  fi
  if ! sed -E \
    -e "s|/nix/store/[^ \"']*/bin/hf|$stub_dir/hf|g" \
    -e "s|/nix/store/[^ \"']*/bin/podman|$stub_dir/podman|g" \
    -e "s|/nix/store/[^ \"']*/bin/systemctl|$stub_dir/systemctl|g" \
    -e "s|/nix/store/[^ \"']*/bin/sleep|$stub_dir/sleep|g" \
    -e "s|/nix/store/[^ \"']*/bin/timeout|$timeout_bin|g" \
    -e "s|/nix/store/[^ \"']*/bin/grep|$grep_bin|g" \
    "$input" > "$output"; then
    fail "sed failed while stubifying $input"
    return 1
  fi
  if ! chmod +x "$output"; then
    fail "could not make stubified script executable: $output"
    return 1
  fi
  if grep -nE "$store_binary_re" "$output" >&2; then
    fail "an absolute store binary survived stubification in $output"
    return 1
  else
    grep_rc=$?
    if [ "$grep_rc" -ne 1 ]; then
      fail "could not inspect stubified script for store binaries: $output"
      return 1
    fi
  fi
  return 0
}

cat > "$work/bin/hf" <<'EOF'
#!/usr/bin/env bash
set -u
{
  printf 'argc=%d\n' "$#"
  i=0
  for arg in "$@"; do
    printf 'arg[%d]=%s\n' "$i" "$arg"
    i=$((i + 1))
  done
} >> "$HF_LOG"
dir=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--local-dir" ]; then
    dir="$2"
    shift 2
  else
    shift
  fi
done
[ -z "$dir" ] || mkdir -p "$dir"
exit 0
EOF

cat > "$work/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
printf 'systemctl %s\n' "$*" >> "$SYSTEMCTL_LOG"
exit 0
EOF

cat > "$work/bin/podman" <<'EOF'
#!/usr/bin/env bash
set -u
printf 'podman %s\n' "$*" >> "$PODMAN_LOG"
case "${1:-}" in
  pull)
    if [ "${PULL_OK:-1}" = 1 ]; then
      : > "$IMAGE_PRESENT_MARKER"
    else
      exit 1
    fi
    ;;
  image)
    ref="${*: -1}"
    case "${2:-}" in
      exists)
        case "$ref" in
          "$IMAGE") [ -f "$IMAGE_PRESENT_MARKER" ] && exit 0; exit 1 ;;
          "$LOCAL_IMAGE") [ -f "$TAG_PRESENT_MARKER" ] && exit 0; exit 1 ;;
          *) exit 1 ;;
        esac
        ;;
      inspect)
        case "$ref" in
          "$IMAGE")
            if [ -f "$IMAGE_PRESENT_MARKER" ]; then
              printf '%s\n' "${PINNED_ID:-img-new}"
              exit 0
            fi
            exit 1
            ;;
          "$LOCAL_IMAGE")
            if [ -f "$TAG_PRESENT_MARKER" ]; then
              printf '%s\n' "${TAG_ID:-img-old}"
              exit 0
            fi
            exit 1
            ;;
          *) exit 1 ;;
        esac
        ;;
    esac
    ;;
  images)
    printf '%s\n' "${LOCAL_DIGESTS:-}"
    ;;
  tag)
    if [ "${TAG_OK:-1}" = 1 ]; then
      : > "$TAG_PRESENT_MARKER"
    else
      exit 1
    fi
    ;;
  *)
    exit 1
    ;;
esac
exit 0
EOF

cat > "$work/bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$work/bin/hf" "$work/bin/systemctl" "$work/bin/podman" "$work/bin/sleep"
# Use an absolute interpreter so the minimal-PATH runs do not need host bash.
for stub in hf systemctl podman sleep; do
  sed -i "1s|.*|#!$bash_bin|" "$work/bin/$stub"
done

if ! render weights > "$work/weights.raw" 2> "$work/weights.render.err"; then
  fail "could not render Home Manager weights script"
  sed 's/^/    /' "$work/weights.render.err" >&2
  exit 1
fi
if ! render pull > "$work/pull.raw" 2> "$work/pull.render.err"; then
  fail "could not render Home Manager pull script"
  sed 's/^/    /' "$work/pull.render.err" >&2
  exit 1
fi
if ! stubify "$work/weights.raw" "$work/weights.sh"; then
  exit 1
fi
if ! stubify "$work/pull.raw" "$work/pull.sh"; then
  exit 1
fi

# The minimal-PATH fixtures contain only hf, podman, and systemctl stubs.
# Other absolute tools are deliberately left unavailable in these scripts.
mkdir -p "$work/minimal-bin"
for tool in hf podman systemctl; do
  ln -s "$work/bin/$tool" "$work/minimal-bin/$tool" || exit 1
done
if ! stubify "$work/weights.raw" "$work/weights.minimal.sh" "$work/minimal-bin" false; then
  exit 1
fi
if ! stubify "$work/pull.raw" "$work/pull.minimal.sh" "$work/minimal-bin" false; then
  exit 1
fi

if ! render_unit weights > "$work/weights-unit.json" || ! render_unit pull > "$work/pull-unit.json"; then
  fail "could not render Home Manager unit environments"
  exit 1
fi
if ! python3 - "$work" <<'PY'
import json
import pathlib
import re
import sys

root = pathlib.Path(sys.argv[1])
for name in ("weights", "pull"):
    unit = json.loads((root / f"{name}-unit.json").read_text())
    entries = unit["Environment"]
    path_entries = [entry for entry in entries if entry.startswith("PATH=")]
    assert len(path_entries) == 1, (name, entries)
    parts = path_entries[0][len("PATH="):].split(":")
    assert parts[-2:] == ["/usr/bin", "/bin"], (name, parts)
    assert any(re.fullmatch(r"/nix/store/[^/]+-coreutils-[^/]+/bin", part) for part in parts), (name, parts)
    assert any(re.fullmatch(r"/nix/store/[^/]+-gnused-[^/]+/bin", part) for part in parts), (name, parts)
    dependencies = [part for part in parts if part not in ("/usr/bin", "/bin")]
    assert len(dependencies) == 2, (name, parts)
    (root / f"{name}.minimal-path").write_text(":".join(dependencies))
PY
then
  fail "Home Manager units do not declare coreutils and gnused on a minimal PATH"
  exit 1
fi

if bash -n "$work/weights.sh" && bash -n "$work/pull.sh"; then
  ok "rendered weights and pull scripts have valid shell syntax"
else
  fail "rendered script syntax check"
fi

reset_logs() {
  : > "$work/logs/hf.log"
  : > "$work/logs/podman.log"
  : > "$work/logs/systemctl.log"
}

# Compare the complete indexed argv record, rather than flattening arguments
# with `$*`. Each expected argument is passed separately to this function.
assert_hf_argv() {
  local log="$1"
  shift
  local expected="$work/expected-hf.argv"
  local i=0 arg
  {
    printf 'argc=%d\n' "$#"
    for arg in "$@"; do
      printf 'arg[%d]=%s\n' "$i" "$arg"
      i=$((i + 1))
    done
  } > "$expected"
  cmp -s "$expected" "$log"
}

# --- weights: fetch the requested revision, flip current, then verify restart.
reset_logs
rm -rf "$BASE" "$METRICS"
mkdir -p "$METRICS"
printf 'profile=qwen38-flash-next\nrevision=revtest\n' > "$INTENT_DIR/target-revision"
PATH="$work/bin:$PATH" HF_LOG="$work/logs/hf.log" SYSTEMCTL_LOG="$work/logs/systemctl.log" \
  bash "$work/weights.sh" > "$work/weights.out" 2> "$work/weights.err"
weights_rc=$?
expected_systemctl="systemctl --user try-restart halogen-flash.service
systemctl --user is-active --quiet halogen-flash.service"
current_target="$(readlink "$BASE/qwen38-flash-next/current" 2>/dev/null || true)"
if [ "$weights_rc" -eq 0 ] && assert_hf_argv "$work/logs/hf.log" \
  download \
  peonist-ai/halogen-qwen3.8-flash-next \
  --revision revtest \
  --local-dir "$BASE/qwen38-flash-next/versions/revtest"; then
  ok "weights passes repo, revision, and local-dir as separate hf argv entries"
else
  fail "weights hf invocation (rc=$weights_rc): $(cat "$work/logs/hf.log")"
fi
if [ "$(cat "$work/logs/systemctl.log")" = "$expected_systemctl" ]; then
  ok "weights uses blocking --user try-restart followed by is-active"
else
  fail "weights systemctl sequence: $(cat "$work/logs/systemctl.log")"
fi
if ! grep -q -- '--no-block' "$work/logs/systemctl.log"; then
  ok "weights restart has no --no-block"
else
  fail "weights restart unexpectedly used --no-block"
fi
if [ "$current_target" = "$BASE/qwen38-flash-next/versions/revtest" ]; then
  ok "weights flips current to the new revision"
else
  fail "weights current link: $current_target"
fi

# --- minimal-PATH weights: only the declared Nix tools and three stubs.
reset_logs
rm -rf "$BASE" "$METRICS"
mkdir -p "$METRICS"
printf 'profile=qwen38-flash-next\nrevision=revtest\n' > "$INTENT_DIR/target-revision"
minimal_weights_path="$(cat "$work/weights.minimal-path"):$work/minimal-bin"
PATH="$minimal_weights_path" HF_LOG="$work/logs/hf.log" SYSTEMCTL_LOG="$work/logs/systemctl.log" \
  "$bash_bin" "$work/weights.minimal.sh" > "$work/weights-minimal.out" 2> "$work/weights-minimal.err"
minimal_weights_rc=$?
minimal_current_target="$(readlink "$BASE/qwen38-flash-next/current" 2>/dev/null || true)"
if [ "$minimal_weights_rc" -eq 0 ] \
   && [ "$minimal_current_target" = "$BASE/qwen38-flash-next/versions/revtest" ] \
   && [ "$(cat "$work/logs/systemctl.log")" = "$expected_systemctl" ] \
   && ! grep -q 'command not found' "$work/weights-minimal.err"; then
  ok "weights succeeds with only its declared utility PATH and hf/systemctl stubs"
else
  fail "minimal-PATH weights execution (rc=$minimal_weights_rc): $(cat "$work/weights-minimal.err")"
fi

# --- pull success: direct rootless podman, pinned tag, non-blocking restart.
reset_logs
rm -rf "$STATE_DIR" "$METRICS" "$work/image-present" "$work/tag-present"
mkdir -p "$METRICS"
printf 'image=%s\ndigest=%s\n' "$IMAGE" "$DIGEST" > "$INTENT_DIR/desired-image"
PATH="$work/bin:$PATH" \
  HF_LOG="$work/logs/hf.log" PODMAN_LOG="$work/logs/podman.log" SYSTEMCTL_LOG="$work/logs/systemctl.log" \
  IMAGE="$IMAGE" LOCAL_IMAGE="$LOCAL_IMAGE" HALOGEN_LOCAL_IMAGE="$LOCAL_IMAGE" \
  IMAGE_PRESENT_MARKER="$work/image-present" TAG_PRESENT_MARKER="$work/tag-present" \
  PINNED_ID=img-new TAG_ID=img-old LOCAL_DIGESTS= PULL_OK=1 \
  bash "$work/pull.sh" > "$work/pull-success.out" 2> "$work/pull-success.err"
pull_success_rc=$?
if [ "$pull_success_rc" -eq 0 ] && grep -qF "podman tag img-new $LOCAL_IMAGE" "$work/logs/podman.log"; then
  ok "pull success tags img-new as $LOCAL_IMAGE and exits 0"
else
  fail "pull success tag/exit (rc=$pull_success_rc): $(cat "$work/logs/podman.log")"
fi
if [ "$(cat "$work/logs/systemctl.log")" = "systemctl --user try-restart --no-block halogen-flash.service" ]; then
  ok "pull success uses systemctl --user try-restart --no-block"
else
  fail "pull success systemctl sequence: $(cat "$work/logs/systemctl.log")"
fi
if [ "$(cat "$STATE_DIR/published-image-id" 2>/dev/null || true)" = "img-new" ] \
   && grep -qF 'halogen_image_state{state="ok"} 1' "$METRICS/halogen-image.prom"; then
  ok "pull success records the hand-off and ok metric in whitespace-safe state"
else
  fail "pull success state or metric"
fi
if ! grep -qE '(^|[[:space:]])(runuser|/nix/store/[^ ]*/runuser)([[:space:]]|$)' "$work/pull.sh"; then
  ok "pull script invokes podman directly without privilege dropping"
else
  fail "pull script contains a privilege-drop invocation"
fi

# --- minimal-PATH pull: pre-existing images avoid timeout/grep/sleep paths.
# A stale marker makes cat observable: without it, the script would incorrectly
# take the no-restart early exit instead of completing the hand-off.
reset_logs
rm -rf "$STATE_DIR" "$METRICS" "$work/image-present" "$work/tag-present"
mkdir -p "$METRICS" "$STATE_DIR"
printf 'image=%s\ndigest=%s\n' "$IMAGE" "$DIGEST" > "$INTENT_DIR/desired-image"
printf 'img-old\n' > "$STATE_DIR/published-image-id"
: > "$work/image-present"
: > "$work/tag-present"
minimal_pull_path="$(cat "$work/pull.minimal-path"):$work/minimal-bin"
PATH="$minimal_pull_path" \
  PODMAN_LOG="$work/logs/podman.log" SYSTEMCTL_LOG="$work/logs/systemctl.log" \
  IMAGE="$IMAGE" LOCAL_IMAGE="$LOCAL_IMAGE" HALOGEN_LOCAL_IMAGE="$LOCAL_IMAGE" \
  IMAGE_PRESENT_MARKER="$work/image-present" TAG_PRESENT_MARKER="$work/tag-present" \
  PINNED_ID=img-new TAG_ID=img-new LOCAL_DIGESTS= PULL_OK=1 \
  "$bash_bin" "$work/pull.minimal.sh" > "$work/pull-minimal.out" 2> "$work/pull-minimal.err"
minimal_pull_rc=$?
if [ "$minimal_pull_rc" -eq 0 ] \
   && [ "$(cat "$STATE_DIR/published-image-id" 2>/dev/null || true)" = "img-new" ] \
   && [ "$(cat "$work/logs/systemctl.log")" = "systemctl --user try-restart --no-block halogen-flash.service" ] \
   && grep -qF 'halogen_image_state{state="ok"} 1' "$METRICS/halogen-image.prom" \
   && grep -q '^podman image exists ' "$work/logs/podman.log" \
   && ! grep -q 'command not found' "$work/pull-minimal.err"; then
  ok "pull succeeds with only its declared utility PATH and podman/systemctl stubs"
else
  fail "minimal-PATH pull execution (rc=$minimal_pull_rc): $(cat "$work/pull-minimal.err")"
fi

# --- registry failure: bounded retries, non-fatal pull_failed, no restart/tag.
reset_logs
rm -rf "$STATE_DIR" "$METRICS" "$work/image-present" "$work/tag-present"
mkdir -p "$METRICS"
printf 'image=%s\ndigest=%s\n' "$IMAGE" "$DIGEST" > "$INTENT_DIR/desired-image"
PATH="$work/bin:$PATH" \
  HF_LOG="$work/logs/hf.log" PODMAN_LOG="$work/logs/podman.log" SYSTEMCTL_LOG="$work/logs/systemctl.log" \
  IMAGE="$IMAGE" LOCAL_IMAGE="$LOCAL_IMAGE" HALOGEN_LOCAL_IMAGE="$LOCAL_IMAGE" \
  IMAGE_PRESENT_MARKER="$work/image-present" TAG_PRESENT_MARKER="$work/tag-present" \
  PINNED_ID=img-new TAG_ID=img-old LOCAL_DIGESTS= PULL_OK=0 \
  bash "$work/pull.sh" > "$work/pull-failure.out" 2> "$work/pull-failure.err"
pull_failure_rc=$?
pull_attempts="$(grep -c '^podman pull ' "$work/logs/podman.log" || true)"
if [ "$pull_failure_rc" -eq 0 ] \
   && grep -qF 'halogen_image_state{state="pull_failed"} 1' "$METRICS/halogen-image.prom" \
   && [ ! -s "$work/logs/systemctl.log" ] \
   && ! grep -q '^podman tag ' "$work/logs/podman.log"; then
  ok "registry failure exits 0 with pull_failed and no tag/restart"
else
  fail "registry failure behavior (rc=$pull_failure_rc, attempts=$pull_attempts)"
fi
if [ "$pull_attempts" = "3" ]; then
  ok "registry failure uses three bounded pull attempts without sleeping"
else
  fail "registry failure pull attempts: $pull_attempts"
fi

# --- whitespace variant of the weights model path (the plan's primary BASE
# remains "$work/base" above; this case exercises the Task 5 quoting fix too).
BASE="$work/base with spaces"
HOME_DIR="$work/home with spaces"
METRICS="$work/textfiles-whitespace"
INTENT_DIR="$HOME_DIR/.config/halogen-flash"
STATE_DIR="$HOME_DIR/.local/state/halogen-flash"
reset_logs
rm -rf "$BASE" "$METRICS"
mkdir -p "$INTENT_DIR" "$METRICS"
printf 'profile=qwen38-flash-next\nrevision=revtest\n' > "$INTENT_DIR/target-revision"
if ! render weights > "$work/weights-whitespace.raw" 2> "$work/weights-whitespace.render.err"; then
  fail "could not render whitespace weights script"
  sed 's/^/    /' "$work/weights-whitespace.render.err" >&2
else
  if ! stubify "$work/weights-whitespace.raw" "$work/weights.sh"; then
    exit 1
  fi
  if bash -n "$work/weights.sh"; then
    ok "whitespace weights script has valid shell syntax"
  else
    fail "whitespace weights script syntax"
  fi
  PATH="$work/bin:$PATH" HF_LOG="$work/logs/hf.log" SYSTEMCTL_LOG="$work/logs/systemctl.log" \
    bash "$work/weights.sh" > "$work/weights-whitespace.out" 2> "$work/weights-whitespace.err"
  whitespace_rc=$?
  whitespace_target="$(readlink "$BASE/qwen38-flash-next/current" 2>/dev/null || true)"
  if [ "$whitespace_rc" -eq 0 ] \
     && assert_hf_argv "$work/logs/hf.log" \
       download \
       peonist-ai/halogen-qwen3.8-flash-next \
       --revision revtest \
       --local-dir "$BASE/qwen38-flash-next/versions/revtest" \
     && [ "$(cat "$work/logs/systemctl.log")" = "$expected_systemctl" ] \
     && [ "$whitespace_target" = "$BASE/qwen38-flash-next/versions/revtest" ]; then
    ok "whitespace model, intent, restart, and current paths remain intact"
  else
    fail "whitespace weights execution (rc=$whitespace_rc)"
  fi
fi

exit "$status"
