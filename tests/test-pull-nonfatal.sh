#!/usr/bin/env bash
# Regression proof for issue #84 plus the constant-local-tag indirection:
# - an image bump changes neither the role units nor the pull unit text, so
#   switch-to-configuration does not restart the server while the image pulls;
# - a pull failure during/around a switch never fails the switch: the pull
#   script exits 0 for expected failures and reports through its metric, and a
#   timer retries instead of systemd Restart= leaving the unit failed.
#
# Run from the repo root: ./tests/test-pull-nonfatal.sh
set -uo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/logs" "$work/state" "$work/textfiles"

status=0
ok() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; status=1; }

IMAGE_A="ghcr.io/example/halogen-flash-server:1.0.0@sha256:$(printf 'a%.0s' $(seq 64))"
IMAGE_B="ghcr.io/example/halogen-flash-server:2.0.0@sha256:$(printf 'b%.0s' $(seq 64))"
DIGEST_A="sha256:$(printf 'a%.0s' $(seq 64))"
LOCAL_IMAGE="localhost/halogen-flash-server:pinned"
INTENT_FILE="$work/intent"

# --- unit generation invariants ---------------------------------------------
render_units() { # image -> stdout
  nix-instantiate --eval --raw \
    --expr "import ./tests/pull-units.nix { image = \"$1\"; }" 2>"$work/units.err"
}

UNITS_A="$(render_units "$IMAGE_A")"
UNITS_B="$(render_units "$IMAGE_B")"
if [ -z "$UNITS_A" ] || [ -z "$UNITS_B" ]; then
  fail "could not render pull-related units"
  sed 's/^/    /' "$work/units.err"
  exit 1
fi

strip_etc() { printf '%s\n' "$1" | grep -v '^ETC_DESIRED='; }
if [ "$(strip_etc "$UNITS_A")" = "$(strip_etc "$UNITS_B")" ]; then
  ok "pull, role, path and timer unit text is invariant across image bumps"
else
  fail "some unit text changes with the image; switch would restart it"
  diff <(strip_etc "$UNITS_A") <(strip_etc "$UNITS_B") || true
fi

if printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_pull_CFG_Restart="; then
  fail "pull service still sets Restart=; a failure can enter failed/auto-restart during switch"
else
  ok "pull service has no Restart= (timer owns retries)"
fi
if printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_pull_CFG_RemainAfterExit=1"; then
  fail "pull service sets RemainAfterExit=1; PathUnit reactivation would be a no-op"
else
  ok "pull service has no RemainAfterExit=1"
fi
if printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_pull_CFG_Type=oneshot$"; then
  ok "pull service is a oneshot"
else
  fail "pull service is not Type=oneshot"
fi
if printf '%s\n' "$UNITS_A" | grep -qx 'EXISTS_PATH=1'; then
  ok "image intent path unit exists"
else
  fail "image intent path unit is missing"
fi
if printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_image_CFG_PathChanged=/etc/halogen-flash/desired-image$" \
   && printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_image_CFG_Unit=halogen-flash-pull.service$"; then
  ok "path unit watches the desired-image intent file"
else
  fail "path unit is not wired to /etc/halogen-flash/desired-image -> halogen-flash-pull.service"
  printf '%s\n' "$UNITS_A" | grep '^halogen_flash_image_' || true
fi
if printf '%s\n' "$UNITS_A" | grep -qx 'EXISTS_TIMER=1'; then
  ok "pull retry timer exists"
else
  fail "pull retry timer is missing"
fi
if printf '%s\n' "$UNITS_A" | grep -q "halogen_flash_pull_CFG_OnUnitActiveSec=" \
   || printf '%s\n' "$UNITS_A" | grep -q "halogen_flash_pull_CFG_OnCalendar="; then
  ok "pull timer has a recurring schedule"
else
  fail "pull timer has no recurring schedule"
  printf '%s\n' "$UNITS_A" | grep '^halogen_flash_pull_CFG_' || true
fi
if printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_after=.*halogen-flash-pull.service" \
   && printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_wants=.*halogen-flash-pull.service"; then
  ok "role unit keeps soft ordering/wants on pull (cannot fail on it)"
else
  fail "role unit lost its soft pull ordering; fresh/image-bump starts race the pull"
fi
if printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_requires=.*halogen-flash-pull.service"; then
  fail "role unit hard-Requires the pull unit"
else
  ok "role unit does not hard-Require the pull unit"
fi
if printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_CFG_ExecStart=.*$LOCAL_IMAGE"; then
  ok "role unit runs the constant local image tag"
else
  fail "role unit does not run the constant local image tag"
  printf '%s\n' "$UNITS_A" | grep '^halogen_flash_CFG_ExecStart=' || true
fi
if printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_pull_CFG_User=root$" \
   && printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_pull_CFG_Environment=.*HALOGEN_LOCAL_IMAGE=$LOCAL_IMAGE"; then
  ok "pull unit runs as root and knows the local tag"
else
  fail "pull unit is not root or does not export HALOGEN_LOCAL_IMAGE"
fi
if printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_pull_CFG_Environment=.*HALOGEN_SERVICE_USER=root"; then
  ok "pull unit exports the service user for the podman drop"
else
  fail "pull unit does not export HALOGEN_SERVICE_USER"
fi
ETC_A="$(printf '%s\n' "$UNITS_A" | sed -n 's/^ETC_DESIRED=//p')"
ETC_B="$(printf '%s\n' "$UNITS_B" | sed -n 's/^ETC_DESIRED=//p')"
if [ "$ETC_A" != "$ETC_B" ] && printf '%s\n' "$ETC_A" | grep -qF "$IMAGE_A"; then
  ok "desired-image intent changes with the image"
else
  fail "desired-image intent does not change with the image"
  printf '    A=%s\n    B=%s\n' "$ETC_A" "$ETC_B"
fi
if printf '%s\n' "$UNITS_A" | grep -q "^halogen_flash_pull_CFG_Environment=.*HALOGEN_IMAGE_FILE=/etc/halogen-flash/desired-image"; then
  ok "pull unit names the intent file path"
else
  fail "pull unit does not export HALOGEN_IMAGE_FILE=/etc/halogen-flash/desired-image"
fi

# --- render and execute the real pull script with stubs ---------------------
render_script() { # out-file [extra nix args]
  local out="$1"; shift
  nix-instantiate --eval --raw \
    --expr "import ./tests/pull-script-render.nix { metricsDir = \"$work/textfiles\"; $* }" \
    > "$out.raw" 2>"$work/script.err" || {
      fail "could not render pull script"
      sed 's/^/    /' "$work/script.err"
      exit 1
    }
}

cat > "$work/bin/podman" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PODMAN_LOG"
case "${1:-}" in
  pull)
    [ "${PULL_OK:-1}" = 1 ] || exit 1
    : > "$PULL_SUCCESS_MARKER"
    ;;
  images)
    if [ "${2:-} ${3:-} ${4:-}" != "--digests --format {{.Digest}}" ]; then
      printf 'unexpected images args: %s\n' "$*" >> "$PODMAN_LOG"
      exit 1
    fi
    printf '%s\n' "${LOCAL_DIGESTS:-}"
    ;;
  image)
    ref="${*: -1}"
    case "${2:-}" in
      exists)
        if   [ "$ref" = "$EXPECTED_IMAGE" ]; then
          { [ "${IMAGE_PRESENT:-1}" = 1 ] || [ -f "$PULL_SUCCESS_MARKER" ]; } || exit 1
        elif [ "$ref" = "$HALOGEN_LOCAL_IMAGE" ]; then [ "${TAG_PRESENT:-1}" = 1 ] || exit 1
        else exit 1; fi
        ;;
      inspect)
        if   [ "$ref" = "$EXPECTED_IMAGE" ]; then printf '%s\n' "${PINNED_ID:-img-new}"
        elif [ "$ref" = "$HALOGEN_LOCAL_IMAGE" ]; then printf '%s\n' "${TAG_ID:-img-old}"
        else printf '\n'; fi
        ;;
    esac
    ;;
  tag)
    [ "${TAG_OK:-1}" = 1 ] || exit 1
    ;;
esac
exit 0
EOF

cat > "$work/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'argc=%d' "$#" >> "$STUB_LOG"
for _a in "$@"; do printf ' [%s]' "$_a" >> "$STUB_LOG"; done
printf '\n' >> "$STUB_LOG"
[ "${RESTART_OK:-1}" = 1 ] || exit 1
EOF

cat > "$work/bin/runuser" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$RUNUSER_LOG"
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--" ]; then shift; break; fi
  shift
done
exec "$@"
EOF

cat > "$work/bin/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$work/bin/podman" "$work/bin/systemctl" "$work/bin/runuser" "$work/bin/sleep"

stubify() { # raw-script out-script
  sed -E \
    -e "s|/nix/store/[^ \"']*/bin/podman|$work/bin/podman|g" \
    -e "s|/nix/store/[^ \"']*/bin/systemctl|$work/bin/systemctl|g" \
    -e "s|/nix/store/[^ \"']*/bin/runuser|$work/bin/runuser|g" \
    -e "s|/nix/store/[^ \"']*/bin/sleep|$work/bin/sleep|g" \
    -e "s|/nix/store/[^ \"']*/bin/timeout|$(command -v timeout)|g" \
    -e "s|/nix/store/[^ \"']*/bin/grep|$(command -v grep)|g" \
    -e "s|/nix/store/[^ \"']*/bin/env|$(command -v env)|g" \
    "$1" > "$2"
  chmod +x "$2"
  if grep -nE '/nix/store/[^ "'\'' ]*/bin/' "$2" >/dev/null; then
    fail "an unexpected absolute store path survived the test rewrite in $2"
    grep -nE '/nix/store/[^ "'\'' ]*/bin/' "$2" || true
  fi
}

render_and_stub() { # prefix [extra nix args]
  local prefix="$1"; shift
  render_script "$work/$prefix" "$@"
  stubify "$work/$prefix.raw" "$work/$prefix.sh"
}
render_and_stub pull
render_and_stub pull-split "mode = \"split\";"
render_and_stub pull-ollama "user = \"ollama\";"

reset() {
  # IMAGE_PRESENT is the exact desired reference's presence before any pull;
  # a successful stubbed pull makes it present through PULL_SUCCESS_MARKER.
  PULL_OK=1; IMAGE_PRESENT=1; TAG_PRESENT=1; TAG_ID=img-old; PINNED_ID=img-new
  TAG_OK=1; RESTART_OK=1; LOCAL_DIGESTS=""; MARKER=""; PULLED=""
  NO_INTENT=0; EXPECTED_IMAGE="$IMAGE_A"; SERVICE_USER=root
  INTENT="image=$IMAGE_A
digest=$DIGEST_A
"
}

run_script() { # [script]
  local script="${1:-$work/pull.sh}"
  : > "$work/logs/podman.log"; : > "$work/logs/systemctl.log"; : > "$work/logs/runuser.log"
  rm -rf "$work/state" "$work/textfiles" "$work/pull-success"
  mkdir -p "$work/state" "$work/textfiles"
  if [ "$NO_INTENT" = 1 ]; then rm -f "$INTENT_FILE"; else printf '%s' "$INTENT" > "$INTENT_FILE"; fi
  if [ -n "$MARKER" ]; then printf '%s\n' "$MARKER" > "$work/state/published-image-id"; fi
  if [ -n "$PULLED" ]; then printf '%s\n' "$PULLED" > "$work/state/pulled-image"; fi
  HOME="$work/home" XDG_RUNTIME_DIR="$work/xdg" \
  PODMAN_LOG="$work/logs/podman.log" STUB_LOG="$work/logs/systemctl.log" RUNUSER_LOG="$work/logs/runuser.log" \
  PULL_SUCCESS_MARKER="$work/pull-success" \
  HALOGEN_STATE_DIR="$work/state" HALOGEN_IMAGE_FILE="$INTENT_FILE" \
  HALOGEN_LOCAL_IMAGE="$LOCAL_IMAGE" HALOGEN_SERVICE_USER="$SERVICE_USER" \
  PULL_OK="$PULL_OK" IMAGE_PRESENT="$IMAGE_PRESENT" TAG_PRESENT="$TAG_PRESENT" \
  TAG_ID="$TAG_ID" PINNED_ID="$PINNED_ID" TAG_OK="$TAG_OK" RESTART_OK="$RESTART_OK" \
  LOCAL_DIGESTS="$LOCAL_DIGESTS" EXPECTED_IMAGE="$EXPECTED_IMAGE" \
  bash "$script" >"$work/out" 2>"$work/err"
  RC=$?
  if [ -n "${VERBOSE:-}" ]; then
    sed 's/^/  | /' "$work/out"
    sed 's/^/  ! /' "$work/err"
  fi
}

count_log() { grep -c . "$work/logs/$1.log" 2>/dev/null || true; }
metric_state() {
  if [ -r "$work/textfiles/halogen-image.prom" ]; then
    sed -n 's/.*halogen_image_state{state="\([^"]*\)".*/\1/p' "$work/textfiles/halogen-image.prom"
  else
    echo "<absent>"
  fi
}
pull_attempts() { grep -c '^pull ' "$work/logs/podman.log" 2>/dev/null || true; }
tag_calls() { grep -c '^tag ' "$work/logs/podman.log" 2>/dev/null || true; }
systemctl_argv() {
  if [ -s "$work/logs/systemctl.log" ]; then cat "$work/logs/systemctl.log"; else echo "<none>"; fi
}
marker_content() {
  if [ -r "$work/state/published-image-id" ]; then cat "$work/state/published-image-id"; else echo "<absent>"; fi
}
pulled_content() {
  if [ -r "$work/state/pulled-image" ]; then cat "$work/state/pulled-image"; else echo "<absent>"; fi
}

echo "--- missing intent file: exit 0, config_failed ---"
reset; NO_INTENT=1
run_script
if [ "$RC" -eq 0 ] && [ "$(metric_state)" = "config_failed" ]; then
  ok "missing intent exits 0 with config_failed (does not fail switch)"
else
  fail "missing intent: rc=$RC metric=$(metric_state)"
fi

echo "--- registry unreachable, digest not local: exit 0, pull_failed ---"
reset; PULL_OK=0; LOCAL_DIGESTS=""; IMAGE_PRESENT=0
run_script
if [ "$RC" -eq 0 ] && [ "$(metric_state)" = "pull_failed" ] \
   && [ "$(pull_attempts)" = "3" ] && [ "$(tag_calls)" = "0" ] \
   && [ "$(count_log systemctl)" = "0" ] \
   && [ "$(marker_content)" = "<absent>" ] && [ "$(pulled_content)" = "<absent>" ]; then
  ok "pull failure is non-fatal, 3 attempts, metric pull_failed, no tag/restart"
else
  fail "pull failure: rc=$RC metric=$(metric_state) attempts=$(pull_attempts) tags=$(tag_calls) restarts=$(count_log systemctl)"
fi

echo "--- registry unreachable, digest already local: tag + restart, exit 0 ---"
reset; PULL_OK=0; LOCAL_DIGESTS="$DIGEST_A"
run_script
if [ "$RC" -eq 0 ] && [ "$(metric_state)" = "ok" ] \
   && [ "$(pull_attempts)" = "0" ] && [ "$(tag_calls)" = "1" ] \
   && [ "$(marker_content)" = "img-new" ] \
   && [ "$(systemctl_argv)" = "argc=3 [try-restart] [--no-block] [halogen-flash.service]" ]; then
  ok "local digest is published under the local tag and restarts the role unit"
else
  fail "local digest fallback: rc=$RC metric=$(metric_state) attempts=$(pull_attempts) tags=$(tag_calls) marker=$(marker_content)"
fi

echo "--- digest listed globally but exact desired image absent: must attempt pull ---"
reset; PULL_OK=0; LOCAL_DIGESTS="$DIGEST_A"; IMAGE_PRESENT=0
run_script
if [ "$RC" -eq 0 ] && [ "$(metric_state)" = "pull_failed" ] \
   && [ "$(pull_attempts)" = "3" ] && [ "$(tag_calls)" = "0" ] \
   && [ "$(count_log systemctl)" = "0" ]; then
  ok "digest elsewhere in storage does not skip pull; exact missing image fails non-fatally"
else
  fail "global digest with exact image absent: rc=$RC metric=$(metric_state) attempts=$(pull_attempts) tags=$(tag_calls) restarts=$(count_log systemctl)"
fi

echo "--- pull succeeds: publish local tag, restart, marker, digest metric ---"
reset; PULL_OK=1; LOCAL_DIGESTS=""; IMAGE_PRESENT=0
run_script
if [ "$RC" -eq 0 ] && [ "$(metric_state)" = "ok" ] \
   && [ "$(pull_attempts)" = "1" ] && [ "$(tag_calls)" = "1" ] \
   && [ "$(marker_content)" = "img-new" ] \
   && [ "$(pulled_content)" = "$IMAGE_A" ] \
   && grep -qF "halogen_image_desired_digest_info{digest=\"$DIGEST_A\"}" "$work/textfiles/halogen-image.prom"; then
  ok "successful pull publishes local tag, records marker and desired digest"
else
  fail "pull success: rc=$RC metric=$(metric_state) attempts=$(pull_attempts) tags=$(tag_calls) marker=$(marker_content)"
fi

echo "--- tag current and marker current: zero restarts, zero pulls ---"
reset; LOCAL_DIGESTS="$DIGEST_A"
TAG_ID=img-new; PINNED_ID=img-new; MARKER=img-new
run_script
if [ "$RC" -eq 0 ] && [ "$(metric_state)" = "ok" ] \
   && [ "$(pull_attempts)" = "0" ] && [ "$(tag_calls)" = "0" ] \
   && [ "$(count_log systemctl)" = "0" ]; then
  ok "idle timer tick is a no-op when digest/tag/marker are current"
else
  fail "idle timer: rc=$RC metric=$(metric_state) attempts=$(pull_attempts) tags=$(tag_calls) restarts=$(count_log systemctl)"
fi

echo "--- tag current, marker pending: restart anyway, clear marker ---"
reset; LOCAL_DIGESTS="$DIGEST_A"
TAG_ID=img-new; PINNED_ID=img-new; MARKER="pending:img-new"
run_script
if [ "$RC" -eq 0 ] && [ "$(count_log systemctl)" = "1" ] && [ "$(marker_content)" = "img-new" ]; then
  ok "pending hand-off marker forces the restart and is cleared"
else
  fail "pending marker: rc=$RC restarts=$(count_log systemctl) marker=$(marker_content)"
fi

echo "--- tag current, marker stale: restart anyway ---"
reset; LOCAL_DIGESTS="$DIGEST_A"
TAG_ID=img-new; PINNED_ID=img-new; MARKER=img-old
run_script
if [ "$RC" -eq 0 ] && [ "$(count_log systemctl)" = "1" ]; then
  ok "stale completed marker forces a restart"
else
  fail "stale marker: rc=$RC restarts=$(count_log systemctl)"
fi

echo "--- tag current, marker absent: adoption does not restart ---"
reset; LOCAL_DIGESTS="$DIGEST_A"
TAG_ID=img-new; PINNED_ID=img-new; MARKER=""
run_script
if [ "$RC" -eq 0 ] && [ "$(count_log systemctl)" = "0" ]; then
  ok "absent marker is adopted as handed-off (no weight-load outage)"
else
  fail "adoption: rc=$RC restarts=$(count_log systemctl)"
fi

echo "--- restart enqueue fails: exit 0, pending marker, metric restart_failed ---"
reset; RESTART_OK=0
run_script
if [ "$RC" -eq 0 ] && [ "$(metric_state)" = "restart_failed" ] \
   && [ "$(marker_content)" = "pending:img-new" ]; then
  ok "restart enqueue failure is non-fatal and leaves a retryable pending marker"
else
  fail "restart failure: rc=$RC metric=$(metric_state) marker=$(marker_content)"
fi
echo "--- retry after pending marker succeeds ---"
reset; LOCAL_DIGESTS="$DIGEST_A"
TAG_ID=img-new; PINNED_ID=img-new; MARKER="pending:img-new"; RESTART_OK=1
run_script
if [ "$RC" -eq 0 ] && [ "$(count_log systemctl)" = "1" ] && [ "$(marker_content)" = "img-new" ]; then
  ok "timer retry completes the pending hand-off"
else
  fail "pending retry: rc=$RC restarts=$(count_log systemctl) marker=$(marker_content)"
fi

echo "--- tag fails: exit 0, pull_failed, no restart ---"
reset; TAG_OK=0
run_script
if [ "$RC" -eq 0 ] && [ "$(metric_state)" = "pull_failed" ] \
   && [ "$(count_log systemctl)" = "0" ]; then
  ok "tag failure is non-fatal to the switch"
else
  fail "tag failure: rc=$RC metric=$(metric_state) restarts=$(count_log systemctl)"
fi

echo "--- bare tag, registry down, local present: tag + restart, exit 0 ---"
reset
BARE="ghcr.io/example/halogen-flash-server:latest"
EXPECTED_IMAGE="$BARE"; INTENT="image=$BARE
digest=
"; PULL_OK=0; IMAGE_PRESENT=1; LOCAL_DIGESTS=""
run_script
if [ "$RC" -eq 0 ] && [ "$(metric_state)" = "ok" ] \
   && [ "$(pull_attempts)" = "3" ] && [ "$(tag_calls)" = "1" ] \
   && [ "$(count_log systemctl)" = "1" ]; then
  ok "bare tag local fallback publishes local tag and exits 0"
else
  fail "bare tag fallback: rc=$RC metric=$(metric_state) attempts=$(pull_attempts) tags=$(tag_calls)"
fi

echo "--- bare tag pulled marker current: timer fast path skips network ---"
reset
EXPECTED_IMAGE="$BARE"; INTENT="image=$BARE
digest=
"; PULLED="$BARE"; TAG_ID=img-new; PINNED_ID=img-new; MARKER=img-new; PULL_OK=0
run_script
if [ "$RC" -eq 0 ] && [ "$(metric_state)" = "ok" ] \
   && [ "$(pull_attempts)" = "0" ] && [ "$(tag_calls)" = "0" ] \
   && [ "$(count_log systemctl)" = "0" ]; then
  ok "bare tag marker + local presence skips pull/tag/restart"
else
  fail "bare tag idle timer: rc=$RC metric=$(metric_state) attempts=$(pull_attempts) tags=$(tag_calls) restarts=$(count_log systemctl)"
fi

echo "--- split mode: restart target is word-split into separate units ---"
reset
run_script "$work/pull-split.sh"
if [ "$(systemctl_argv)" = "argc=4 [try-restart] [--no-block] [halogen-flash-engine.service] [halogen-flash-api.service]" ]; then
  ok "split mode passes both role unit names as separate argv elements"
else
  fail "split restart command: $(systemctl_argv)"
fi

echo "--- rootless shape drops to the service user via runuser ---"
reset; SERVICE_USER=ollama
run_script "$work/pull-ollama.sh"
if [ "$RC" -eq 0 ] && [ "$(metric_state)" = "ok" ] \
   && grep -q -- '-u ollama --' "$work/logs/runuser.log"; then
  ok "rootless pull drops privileges through runuser"
else
  fail "rootless drop: rc=$RC metric=$(metric_state) runuser=$(count_log runuser)"
fi

exit "$status"
