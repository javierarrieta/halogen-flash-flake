#!/usr/bin/env bash
# Assert that no generated unit text depends on the pinned weights revision, and
# that the declared-intent file does.
#
# The first half is what makes a weights bump a non-event for the running
# inference server: switch-to-configuration restarts any unit whose text
# changed, so a single leaked `${targetRevision}` anywhere in a unit costs a
# full weights reload. The second half is the trigger: if the intent file did not
# change, nothing would ever fetch the new weights.
#
# Run from the repo root: ./tests/test-unit-invariance.sh
set -uo pipefail
cd "$(dirname "$0")/.."

REV_A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
REV_B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

status=0
fail() {
  echo "FAIL: $*"
  status=1
}
ok() { echo "ok: $*"; }

render() {
  nix-instantiate --eval --raw \
    --expr "import ./tests/unit-invariance.nix { rev = \"$1\"; mode = \"$2\"; }" 2>/dev/null
}

for mode in all split; do
  echo "--- mode=$mode ---"
  A="$(render "$REV_A" "$mode")"
  B="$(render "$REV_B" "$mode")"

  if [ -z "$A" ] || [ -z "$B" ]; then
    fail "harness failed to evaluate (mode=$mode)"
    nix-instantiate --eval --raw \
      --expr "import ./tests/unit-invariance.nix { rev = \"$REV_A\"; mode = \"$mode\"; }"
    continue
  fi

  # 1. Everything switch-to-configuration could notice must be identical.
  #    Compared as a whole render, not field by field, so a leak through a field
  #    nobody thought to list here still fails.
  a="$(printf '%s\n' "$A" | grep -v '^ETC_TARGET=')"
  b="$(printf '%s\n' "$B" | grep -v '^ETC_TARGET=')"
  if [ "$a" = "$b" ]; then
    ok "all unit text identical across revisions"
  else
    fail "some unit text changes with the revision"
    diff <(printf '%s\n' "$a") <(printf '%s\n' "$b")
  fi

  # 2. Belt for the belt: the revision string may appear on exactly one line.
  #    Catches a leak that happens to be identical at both test revisions.
  hits="$(printf '%s\n' "$A" | grep -F "$REV_A" | grep -v '^ETC_TARGET=' || true)"
  hits2="$(printf '%s\n' "$B" | grep -F "$REV_B" | grep -v '^ETC_TARGET=' || true)"
  if [ -z "$hits" ] && [ -z "$hits2" ]; then
    ok "revision string appears nowhere but the intent file"
  else
    fail "revision string leaked into unit text"
    printf '%s\n' "$hits$hits2"
  fi

  # 3. The intent file is the trigger, so it must change on a bump.
  ea="$(printf '%s\n' "$A" | grep '^ETC_TARGET')"
  eb="$(printf '%s\n' "$B" | grep '^ETC_TARGET')"
  if [ "$ea" != "$eb" ]; then
    ok "target-revision content changes with the revision"
  else
    fail "target-revision content does not change with the revision"
  fi

  # 4. The path unit must exist and be wired, or every check above passes
  #    vacuously on a module that has no trigger at all.
  if printf '%s\n' "$A" | grep -qx 'PATH_CFG_PathChanged=/etc/halogen-flash/target-revision' \
     && printf '%s\n' "$A" | grep -qx 'PATH_CFG_Unit=halogen-flash-weights.service'; then
    ok "path unit watches the intent file and activates the weights service"
  else
    fail "path unit missing or not wired to the intent file"
    printf '%s\n' "$A" | grep '^PATH_' || true
  fi

  # 5. StartLimit* is a [Unit] directive. NixOS renders serviceConfig into
  #    [Service], where systemd ignores these keys with a warning, so putting
  #    them there silently loses the bounded-retry guarantee.
  if printf '%s\n' "$A" | grep -q '^halogen_flash_weights_UNIT_StartLimitBurst=' \
     && printf '%s\n' "$A" | grep -q '^halogen_flash_weights_UNIT_StartLimitIntervalSec=' \
     && ! printf '%s\n' "$A" | grep -q '^halogen_flash_weights_CFG_StartLimit'; then
    ok "start-limit keys are in [Unit], where systemd reads them"
  else
    fail "start-limit keys are not in [Unit]; systemd would ignore them"
    printf '%s\n' "$A" | grep -i 'StartLimit' || true
  fi

  # 6. The role unit must not be ordered behind the fetch, or a bump still
  #    blocks the server.
  if printf '%s\n' "$A" | grep -E '^[a-z_]+_after=' | grep -q 'halogen-flash-weights.service'; then
    fail "a role unit is still ordered after halogen-flash-weights.service"
  else
    ok "role units have no ordering edge on the weights unit"
  fi

  # 7. The role units must mount the constant `current` symlink, not a path that
  #    names the revision.
  if printf '%s\n' "$A" | grep -E '^[a-z_]+_(CFG|UNIT)_' | grep -q '/current'; then
    ok "role units mount the constant current path"
  else
    fail "role units do not reference the constant current mount path"
  fi

  # 8. `podman run` must be able to take over a container left by a crashed or
  #    detached previous run. Without --replace the fixed `--name` makes every
  #    start fail with "container name already in use" and the unit crash-loops
  #    on it forever (llm01 was down ~19 min this way on 2026-10-19).
  if printf '%s\n' "$A" | grep -E '^[a-z_]+_CFG_ExecStart=' | grep -q -- '--replace'; then
    ok "role units pass --replace to podman run"
  else
    fail "role units would fail to start if a previous container survived"
    printf '%s\n' "$A" | grep -E '^[a-z_]+_CFG_ExecStart=' || true
  fi

  # 9. Stopping the unit must remove the container. Rootless podman here falls
  #    back to --cgroup-manager=cgroupfs, so the container is NOT in this unit's
  #    cgroup: KillMode=control-group cannot reach it and `systemctl stop` leaves
  #    it running under conmon, holding ~29 GB of GTT and reporting `Up` while
  #    the server is actually wedged (issue #38). The only directive that reaches
  #    it is an explicit podman stop/rm, which talks to the container through
  #    podman's own state instead of through the cgroup.
  #
  #    ExecStopPost specifically: it runs even when the start failed, so it also
  #    reaps a half-created container, and it runs unconditionally on stop.
  if [ "$mode" = split ]; then
    role_units="halogen-flash-engine halogen-flash-api"
  else
    role_units="halogen-flash"
  fi
  for un in $role_units; do
    pfx="$(printf '%s' "$un" | tr '-' '_')"
    # The container name is derived from the role, not the unit name.
    cname="halogen-flash-$( [ "$mode" = split ] && printf '%s' "${un#halogen-flash-}" || printf all )"

    stop="$(printf '%s\n' "$A" | grep "^${pfx}_CFG_ExecStop=" || true)"
    stpost="$(printf '%s\n' "$A" | grep "^${pfx}_CFG_ExecStopPost=" || true)"
    # systemd's failure-ignore prefix is on the COMMAND, so test the value
    # rather than the `key=` line the harness dumps.
    stop_v="${stop#*=}"
    stpost_v="${stpost#*=}"

    case "$stop_v" in
      +*) fail "$un: ExecStop is +-prefixed (root); rootless podman state is in the service user's store" ;;
      -*) ;;
      *) fail "$un: ExecStop must be --prefixed so a cleanup failure cannot fail the unit" ;;
    esac
    case "$stpost_v" in
      +*) fail "$un: ExecStopPost is +-prefixed (root); rootless podman state is in the service user's store" ;;
      -*) ;;
      *) fail "$un: ExecStopPost must be --prefixed so a cleanup failure cannot fail the unit" ;;
    esac

    if printf '%s\n' "$stop" | grep -q 'podman stop' \
       && printf '%s\n' "$stop" | grep -q -- "-t " \
       && printf '%s\n' "$stop" | grep -q -- "$cname"; then
      ok "$un: ExecStop stops $cname gracefully"
    else
      fail "$un: no graceful 'podman stop -t N $cname'"
      printf '%s\n' "$stop" || true
    fi

    if printf '%s\n' "$stpost" | grep -q -- 'rm -f --ignore' \
       && printf '%s\n' "$stpost" | grep -q -- "$cname"; then
      ok "$un: ExecStopPost force-removes $cname"
    else
      fail "$un: no 'podman rm -f --ignore $cname' cleanup; a survivor leaks GTT (issue #38)"
      printf '%s\n' "$stpost" || true
    fi

    # The stop phase covers ExecStop + ExecStopPost, so it needs an explicit
    # ceiling above the `podman stop -t` drain or it inherits the manager
    # default and the KILL lands before the drain finishes.
    if printf '%s\n' "$A" | grep -q "^${pfx}_CFG_TimeoutStopSec="; then
      ok "$un: TimeoutStopSec is explicit, sized above the stop drain"
    else
      fail "$un: TimeoutStopSec unset; stop inherits the manager default"
    fi
  done
done

# 10. Model profiles: selecting a profile carries its weights identity, env
#     defaults, and profile-specific models directory; explicit host settings
#     win; custom profiles and per-field overrides merge through the option.
render_profile() {
  local out rc=0 err
  err="$(mktemp)"
  out="$(nix-instantiate --eval --raw \
    --expr 'import ./tests/profile-render.nix' "$@" 2>"$err")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    cat "$err" >&2
    rm -f "$err"
    return "$rc"
  fi
  rm -f "$err"
  printf '%s' "$out"
}
profile_value() {
  printf '%s\n' "$2" | sed -n "s/^$1=//p" | head -n1
}
expect_profile_key() {
  local label="$1" out="$2" key="$3"
  if printf '%s\n' "$out" | grep -q "^${key}="; then
    ok "$label: $key is present"
  else
    fail "$label: missing $key"
  fi
}
expect_profile_value() {
  local label="$1" out="$2" key="$3" want="$4"
  local got
  got="$(profile_value "$key" "$out")"
  if [ "$got" = "$want" ]; then
    ok "$label: $key=$got"
  else
    fail "$label: $key expected '$want', got '$got'"
  fi
}
expect_profile_contains() {
  local label="$1" out="$2" needle="$3"
  if printf '%s\n' "$out" | grep -qF -- "$needle"; then
    ok "$label: contains $needle"
  else
    fail "$label: missing '$needle'"
  fi
}
expect_profile_absent() {
  local label="$1" out="$2" needle="$3"
  if printf '%s\n' "$out" | grep -qF -- "$needle"; then
    fail "$label: unexpectedly contains $needle"
  else
    ok "$label: does not contain $needle"
  fi
}

P3="$(render_profile --argstr modelProfile "qwen38-flash-next")"
P4="$(render_profile --argstr modelProfile "qwen4-35b-a3b-ht4")"
POV="$(render_profile --argstr modelProfile "qwen38-flash-next" --argstr modelsBaseDir /srv/custom/models \
  --arg download "{ repo = \"fixture/repo\"; revision = \"$REV_B\"; exclude = [ \"fixture-drop-*\" ]; }" \
  --arg environment '{ HALOGEN_KV_POOL_POSITIONS = "123456"; HALOGEN_CACHE_BRANCHES = "9"; }')"
P4R="$(render_profile --argstr modelProfile "qwen4-35b-a3b-ht4" --argstr modelsBaseDir /srv/alt/models/ --argstr user halogen)"
PEMPTY="$(render_profile --argstr modelProfile "qwen38-flash-next" --arg download '{ revision = ""; }')"
PCUSTOM="$(render_profile --argstr modelProfile "fixture-model" \
  --arg profiles '{ "fixture-model" = { label = "Fixture"; repo = "fixture/repo"; revision = "cccccccccccccccccccccccccccccccccccccccc"; exclude = [ "fixture-drop-*" ]; environment = { HALOGEN_KV_POOL_POSITIONS = "111"; HALOGEN_CACHE_BRANCHES = "2"; }; }; }')"
POVER="$(render_profile --argstr modelProfile "qwen4-35b-a3b-ht4" \
  --arg profiles '{ "qwen4-35b-a3b-ht4" = { revision = "dddddddddddddddddddddddddddddddddddddddd"; }; }')"
PDEFAULT="$(render_profile --argstr modelsBaseDir /var/lib/halogen/models)"
PUNVERSIONED="$(render_profile --argstr modelProfile "qwen38-flash-next" --arg download '{ toVersionedDir = false; }')"
PENV="$(render_profile --argstr modelProfile "fixture-model" \
  --arg profiles '{ "fixture-model" = { label = "Fixture"; repo = "fixture/repo"; revision = "cccccccccccccccccccccccccccccccccccccccc"; environment = { HALOGEN_KV_POOL_POSITIONS = "111"; HALOGEN_CACHE_BRANCHES = "2"; }; }; }' \
  --arg environment '{ HALOGEN_KV_POOL_POSITIONS = "999"; }')"
PSHARED="$(render_profile --argstr modelProfile "fixture-other" \
  --arg profiles '{ "fixture-other" = { label = "Other"; repo = "fixture/repo"; revision = "cccccccccccccccccccccccccccccccccccccccc"; }; }')"
PDOUBLE="$(render_profile --argstr modelProfile "qwen4-35b-a3b-ht4" --argstr modelsBaseDir /srv/alt/models//)"
PBADBASE="$(render_profile --argstr modelsBaseDir "")"
PRELATIVE="$(render_profile --argstr modelsBaseDir relative/models)"
PUNSAFE="$(render_profile --argstr modelProfile "unsafe name" \
  --arg profiles '{ "unsafe name" = { label = "Unsafe"; repo = "fixture/repo"; revision = "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"; }; }')"
if [ -z "$P3" ] || [ -z "$P4" ] || [ -z "$POV" ] || [ -z "$P4R" ] || [ -z "$PEMPTY" ] || [ -z "$PCUSTOM" ] || [ -z "$POVER" ] || [ -z "$PDEFAULT" ] || [ -z "$PUNVERSIONED" ] || [ -z "$PENV" ] || [ -z "$PSHARED" ] || [ -z "$PDOUBLE" ] || [ -z "$PBADBASE" ] || [ -z "$PRELATIVE" ] || [ -z "$PUNSAFE" ]; then
  fail "profile render failed"
else
  p3rev="$(profile_value REVISION "$P3")"
  p4rev="$(profile_value REVISION "$P4")"
  p3builtin_exclude="$(profile_value BUILTIN_EXCLUDE "$P3")"
  p3builtin_exclude_count="$(profile_value BUILTIN_EXCLUDE_COUNT "$P3")"

  expect_profile_value qwen3 "$P3" MODELS_DIR /var/lib/halogen/models/qwen38-flash-next
  expect_profile_value qwen3 "$P3" REPO peonist-ai/halogen-qwen3.8-flash-next
  expect_profile_value qwen3 "$P3" TARGET_PROFILE qwen38-flash-next
  expect_profile_value qwen3 "$P3" ASSERTIONS_OK true
  expect_profile_value qwen3 "$P3" BUILTIN_REPO peonist-ai/halogen-qwen3.8-flash-next
  expect_profile_value qwen3 "$P3" BUILTIN_REVISION "$p3rev"
  expect_profile_key qwen3 "$P3" BUILTIN_EXCLUDE
  expect_profile_value qwen3 "$P3" EXCLUDE "$p3builtin_exclude"
  expect_profile_value qwen3 "$P3" MOUNTS_CURRENT true
  expect_profile_value qwen3 "$P3" PRECHECK_CURRENT true
  expect_profile_value qwen3 "$P3" MOUNTS_TOKENIZER true
  expect_profile_value qwen3 "$P3" WEIGHTS_SYNC_DIR true
  expect_profile_value qwen3 "$P3" VERSIONS_DIR true
  expect_profile_value qwen3 "$P3" CURRENT_LINK true
  expect_profile_value qwen3 "$P3" WEIGHTS_ENV true
  expect_profile_value qwen3 "$P3" RUNTIME_DIR false
  expect_profile_value qwen3 "$P3" HAS_KV_POOL false
  expect_profile_value qwen3 "$P3" HAS_CACHE_BRANCHES false
  expect_profile_value qwen3 "$P3" VISION true
  if [ -n "$p3rev" ]; then
    ok "qwen3: profile revision is set"
  else
    fail "qwen3: profile revision is empty"
  fi
  expect_profile_value qwen3 "$P3" TARGET_REVISION "$p3rev"
  expect_profile_value qwen3 "$P3" EXCLUDE_COUNT "$p3builtin_exclude_count"

  expect_profile_value qwen4 "$P4" MODELS_DIR /var/lib/halogen/models/qwen4-35b-a3b-ht4
  expect_profile_value qwen4 "$P4" REPO peonist-ai/halogen-qwen4-35b-a3b-ht4
  expect_profile_value qwen4 "$P4" TARGET_PROFILE qwen4-35b-a3b-ht4
  expect_profile_value qwen4 "$P4" ASSERTIONS_OK true
  expect_profile_value qwen4 "$P4" BUILTIN_REPO peonist-ai/halogen-qwen4-35b-a3b-ht4
  expect_profile_value qwen4 "$P4" BUILTIN_REVISION "$p4rev"
  expect_profile_value qwen4 "$P4" BUILTIN_EXCLUDE ""
  expect_profile_value qwen4 "$P4" EXCLUDE_COUNT 0
  expect_profile_value qwen4 "$P4" MOUNTS_CURRENT true
  expect_profile_value qwen4 "$P4" PRECHECK_CURRENT true
  expect_profile_value qwen4 "$P4" MOUNTS_TOKENIZER true
  expect_profile_value qwen4 "$P4" WEIGHTS_SYNC_DIR true
  expect_profile_value qwen4 "$P4" VERSIONS_DIR true
  expect_profile_value qwen4 "$P4" CURRENT_LINK true
  expect_profile_value qwen4 "$P4" WEIGHTS_ENV true
  expect_profile_value qwen4 "$P4" RUNTIME_DIR false
  expect_profile_value qwen4 "$P4" HAS_KV_POOL false
  expect_profile_value qwen4 "$P4" HAS_CACHE_BRANCHES false
  expect_profile_value qwen4 "$P4" VISION true
  if [ -n "$p4rev" ]; then
    ok "qwen4: profile revision is set"
  else
    fail "qwen4: profile revision is empty"
  fi
  expect_profile_value qwen4 "$P4" TARGET_REVISION "$p4rev"
  if [ -n "$p3rev" ] && [ -n "$p4rev" ] && [ "$p3rev" != "$p4rev" ]; then
    ok "qwen3 and qwen4 pin distinct revisions"
  else
    fail "qwen3 and qwen4 revisions are not distinct"
  fi

  expect_profile_value override "$POV" MODELS_DIR /srv/custom/models/qwen38-flash-next
  expect_profile_value override "$POV" REPO fixture/repo
  expect_profile_value override "$POV" TARGET_PROFILE qwen38-flash-next
  expect_profile_value override "$POV" ASSERTIONS_OK true
  expect_profile_value override "$POV" REVISION "$REV_B"
  expect_profile_value override "$POV" TARGET_REVISION "$REV_B"
  expect_profile_value override "$POV" EXCLUDE "fixture-drop-*"
  expect_profile_value override "$POV" EXCLUDE_COUNT 1
  expect_profile_value override "$POV" MOUNTS_CURRENT true
  expect_profile_value override "$POV" PRECHECK_CURRENT true
  expect_profile_value override "$POV" MOUNTS_TOKENIZER true
  expect_profile_value override "$POV" WEIGHTS_SYNC_DIR true
  expect_profile_value override "$POV" VERSIONS_DIR true
  expect_profile_value override "$POV" CURRENT_LINK true
  expect_profile_value override "$POV" WEIGHTS_ENV true
  expect_profile_value override "$POV" HAS_KV_POOL true
  expect_profile_value override "$POV" HAS_CACHE_BRANCHES true
  expect_profile_contains override "$POV" "HALOGEN_KV_POOL_POSITIONS=123456"
  expect_profile_contains override "$POV" "HALOGEN_CACHE_BRANCHES=9"

  expect_profile_value qwen4-rootless "$P4R" MODELS_DIR /srv/alt/models/qwen4-35b-a3b-ht4
expect_profile_value qwen4-rootless "$P4R" MODELS_BASE_DIR /srv/alt/models
  expect_profile_value qwen4-rootless "$P4R" REPO peonist-ai/halogen-qwen4-35b-a3b-ht4
  expect_profile_value qwen4-rootless "$P4R" TARGET_PROFILE qwen4-35b-a3b-ht4
  expect_profile_value qwen4-rootless "$P4R" ASSERTIONS_OK true
  expect_profile_value qwen4-rootless "$P4R" REVISION "$p4rev"
  expect_profile_value qwen4-rootless "$P4R" MOUNTS_CURRENT true
  expect_profile_value qwen4-rootless "$P4R" PRECHECK_CURRENT true
  expect_profile_value qwen4-rootless "$P4R" MOUNTS_TOKENIZER true
  expect_profile_value qwen4-rootless "$P4R" WEIGHTS_SYNC_DIR true
  expect_profile_value qwen4-rootless "$P4R" VERSIONS_DIR true
  expect_profile_value qwen4-rootless "$P4R" CURRENT_LINK true
  expect_profile_value qwen4-rootless "$P4R" WEIGHTS_ENV true
  expect_profile_value qwen4-rootless "$P4R" TMPFILES_DIR true
  expect_profile_value qwen4-rootless "$P4R" RUNTIME_DIR true
  expect_profile_value qwen4-rootless "$P4R" HAS_KV_POOL false
  expect_profile_value qwen4-rootless "$P4R" HAS_CACHE_BRANCHES false
  expect_profile_value qwen4-rootless "$P4R" VISION true

  expect_profile_key revision-empty "$PEMPTY" REVISION
  expect_profile_value revision-empty "$PEMPTY" REVISION ""
  expect_profile_value revision-empty "$PEMPTY" TARGET_PROFILE qwen38-flash-next
  expect_profile_value revision-empty "$PEMPTY" TARGET_REVISION "$p3rev"
  expect_profile_value revision-empty "$PEMPTY" ASSERTIONS_OK true

  expect_profile_value custom "$PCUSTOM" MODELS_DIR /var/lib/halogen/models/fixture-model
  expect_profile_value custom "$PCUSTOM" REPO fixture/repo
  expect_profile_value custom "$PCUSTOM" TARGET_PROFILE fixture-model
  expect_profile_value custom "$PCUSTOM" ASSERTIONS_OK true
  expect_profile_value custom "$PCUSTOM" BUILTIN_REPO ""
  expect_profile_value custom "$PCUSTOM" BUILTIN_REVISION ""
  expect_profile_value custom "$PCUSTOM" BUILTIN_EXCLUDE ""
  expect_profile_value custom "$PCUSTOM" REVISION cccccccccccccccccccccccccccccccccccccccc
  expect_profile_value custom "$PCUSTOM" TARGET_REVISION cccccccccccccccccccccccccccccccccccccccc
  expect_profile_value custom "$PCUSTOM" EXCLUDE "fixture-drop-*"
  expect_profile_value custom "$PCUSTOM" EXCLUDE_COUNT 1
  expect_profile_value custom "$PCUSTOM" MOUNTS_CURRENT true
  expect_profile_value custom "$PCUSTOM" PRECHECK_CURRENT true
  expect_profile_value custom "$PCUSTOM" WEIGHTS_SYNC_DIR true
  expect_profile_value custom "$PCUSTOM" HAS_KV_POOL true
  expect_profile_value custom "$PCUSTOM" HAS_CACHE_BRANCHES true
  expect_profile_contains custom "$PCUSTOM" "HALOGEN_KV_POOL_POSITIONS=111"
  expect_profile_contains custom "$PCUSTOM" "HALOGEN_CACHE_BRANCHES=2"
  expect_profile_value custom "$PCUSTOM" VISION true

  expect_profile_value override-profile "$POVER" MODELS_DIR /var/lib/halogen/models/qwen4-35b-a3b-ht4
  expect_profile_value override-profile "$POVER" REPO peonist-ai/halogen-qwen4-35b-a3b-ht4
  expect_profile_value override-profile "$POVER" REVISION dddddddddddddddddddddddddddddddddddddddd
  expect_profile_value override-profile "$POVER" TARGET_REVISION dddddddddddddddddddddddddddddddddddddddd
  expect_profile_value override-profile "$POVER" TARGET_PROFILE qwen4-35b-a3b-ht4
  expect_profile_value override-profile "$POVER" ASSERTIONS_OK true
  expect_profile_value override-profile "$POVER" MOUNTS_CURRENT true

  expect_profile_value default-profile "$PDEFAULT" MODELS_DIR /var/lib/halogen/models/qwen38-flash-next
  expect_profile_value default-profile "$PDEFAULT" REPO peonist-ai/halogen-qwen3.8-flash-next
  expect_profile_value default-profile "$PDEFAULT" TARGET_PROFILE qwen38-flash-next
  expect_profile_value default-profile "$PDEFAULT" ASSERTIONS_OK true

  expect_profile_value unversioned "$PUNVERSIONED" MODELS_DIR /var/lib/halogen/models/qwen38-flash-next
  expect_profile_value unversioned "$PUNVERSIONED" PRECHECK_CURRENT false
  if [ "$p3builtin_exclude_count" = "0" ]; then
    expect_profile_absent unversioned "$PUNVERSIONED" "--exclude"
  else
    IFS=',' read -r -a p3patterns <<< "$p3builtin_exclude"
    for pat in "${p3patterns[@]}"; do
      expect_profile_contains unversioned "$PUNVERSIONED" "--exclude '$pat'"
    done
  fi
  expect_profile_value unversioned "$PUNVERSIONED" ASSERTIONS_OK true

  expect_profile_contains env-override "$PENV" "HALOGEN_KV_POOL_POSITIONS=999"
  expect_profile_absent env-override "$PENV" "HALOGEN_KV_POOL_POSITIONS=111"
  expect_profile_contains env-override "$PENV" "HALOGEN_CACHE_BRANCHES=2"
  expect_profile_value env-override "$PENV" ASSERTIONS_OK true

  expect_profile_value shared-revision-a "$PCUSTOM" TARGET_REVISION cccccccccccccccccccccccccccccccccccccccc
  expect_profile_value shared-revision-b "$PSHARED" TARGET_REVISION cccccccccccccccccccccccccccccccccccccccc
  if [ "$(profile_value TARGET_PROFILE "$PCUSTOM")" != "$(profile_value TARGET_PROFILE "$PSHARED")" ]; then
    ok "same-revision profile switch changes the intent profile"
  else
    fail "same-revision profile switch did not change the intent profile"
  fi
  expect_profile_value shared-profile "$PSHARED" TARGET_PROFILE fixture-other
  expect_profile_value shared-profile "$PSHARED" ASSERTIONS_OK true

  expect_profile_value double-slash "$PDOUBLE" MODELS_BASE_DIR /srv/alt/models
  expect_profile_value double-slash "$PDOUBLE" MODELS_DIR /srv/alt/models/qwen4-35b-a3b-ht4
  expect_profile_value double-slash "$PDOUBLE" ASSERTIONS_OK true

  expect_profile_value empty-base "$PBADBASE" ASSERTIONS_OK false
  expect_profile_value relative-base "$PRELATIVE" ASSERTIONS_OK false
  expect_profile_value unsafe-profile "$PUNSAFE" ASSERTIONS_OK false
fi

# 11. Unknown profile fails with the friendly message, not a raw missing attr.
UNKNOWN="$(render_profile --argstr modelProfile "bogus-profile" 2>&1 || true)"
if printf '%s\n' "$UNKNOWN" | grep -qF 'unknown profile `bogus-profile`' \
   && ! printf '%s\n' "$UNKNOWN" | grep -q "attribute 'bogus-profile' missing"; then
  ok "unknown profile fails with the friendly message"
else
  fail "unknown profile did not fail with the friendly message: $UNKNOWN"
fi

# 12. modelsBaseDir is required for an enabled service: omitting it must be
#     rejected by the module's own assertion.
err_tmp="$(mktemp)"
MISSING="$(nix-instantiate --eval --raw --expr 'import ./tests/profile-render.nix { modelProfile = "qwen38-flash-next"; modelsBaseDir = null; }' 2>"$err_tmp" || true)"
missing_err="$(cat "$err_tmp")"
rm -f "$err_tmp"
if printf '%s\n' "$MISSING" | grep -qx 'ASSERTIONS_OK=false'; then
  ok "modelsBaseDir is required when enabled"
else
  fail "modelsBaseDir should be required when omitted: $MISSING $missing_err"
fi

# 13. A disabled module must evaluate without modelsBaseDir and without a false
#     halogenFlash assertion: assertions are needed only when the service is
#     enabled.
err_tmp="$(mktemp)"
DISABLED="$(nix-instantiate --eval --raw --expr '
  let
    lib = import (toString <nixpkgs> + "/lib");
    ev = import (toString <nixpkgs> + "/nixos/lib/eval-config.nix") {
      system = "x86_64-linux";
      modules = [ ./nixos/module.nix { services.halogenFlash.enable = false; } ];
    };
    failedModuleAssertions = builtins.filter (a:
      !a.assertion
      && builtins.isString a.message
      && lib.hasPrefix "services.halogenFlash" a.message
    ) ev.config.assertions;
  in builtins.deepSeq (map (a: a.assertion) ev.config.assertions) (
    if ev.config.services.halogenFlash.enable then "unexpectedly-enabled"
    else if failedModuleAssertions != [] then
      "failed-assertions: " + builtins.concatStringsSep "; " (map (a: a.message) failedModuleAssertions)
    else "evaluated"
  )
' 2>"$err_tmp" || true)"
disabled_err="$(cat "$err_tmp")"
rm -f "$err_tmp"
if printf '%s\n' "$DISABLED" | grep -qx 'evaluated'; then
  ok "disabled module evaluates without modelsBaseDir"
else
  fail "disabled module failed to evaluate cleanly without modelsBaseDir: $DISABLED $disabled_err"
fi

# 14. The removed modelsDir option fails evaluation with migration instructions.
err_tmp="$(mktemp)"
REMOVED="$(nix-instantiate --eval --raw --expr '
  let
    lib = import (toString <nixpkgs> + "/lib");
    ev = import (toString <nixpkgs> + "/nixos/lib/eval-config.nix") {
      system = "x86_64-linux";
      modules = [ ./nixos/module.nix { services.halogenFlash.modelsDir = "/var/lib/halogen/models"; } ];
    };
    failed = builtins.filter (a:
      !a.assertion
      && builtins.isString a.message
      && lib.hasInfix "services.halogenFlash.modelsDir" a.message
    ) ev.config.assertions;
  in builtins.concatStringsSep "\n" (map (a: a.message) failed)
' 2>"$err_tmp" || true)"
removed_err="$(cat "$err_tmp")"
rm -f "$err_tmp"
if printf '%s\n' "$REMOVED" | grep -qF 'services.halogenFlash.modelsBaseDir' \
   && printf '%s\n' "$REMOVED" | grep -qF 'Migrating from modelsDir'; then
  ok "removed modelsDir option fails with migration instructions"
else
  fail "removed modelsDir option did not signal migration: $REMOVED $removed_err"
fi

exit "$status"
