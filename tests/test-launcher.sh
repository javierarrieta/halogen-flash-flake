#!/usr/bin/env bash
# Build the launcher against a stub podman and assert the runtime argv
# contract: profile selection, overrides, mount mode, port, contract flags,
# pass-through arguments, and unknown-profile failure.
#
# Run from the repo root: ./tests/test-launcher.sh
set -euo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

if [ -n "${HALOGEN_LAUNCHER_BIN:-}" ]; then
  launcher="$HALOGEN_LAUNCHER_BIN"
else
  if ! nix build --impure --expr 'import ./tests/launcher-build.nix' -o "$work/launcher" > "$work/build.log" 2>&1; then
    echo "FAIL: could not build the launcher" >&2
    sed 's/^/    /' "$work/build.log" >&2
    exit 1
  fi
  launcher="$work/launcher/bin/halogen-flash-server"
fi

expected_image="$(nix-instantiate --eval --raw --expr 'let options = import ./lib/options.nix; in options.imageDefault')"
default_profile="qwen38-flash-next"
default_repo="peonist-ai/halogen-qwen3.8-flash-next"
qwen4_profile="qwen4-35b-a3b-ht4"
qwen4_repo="peonist-ai/halogen-qwen4-35b-a3b-ht4"

status=0
ok() { echo "ok: $*"; }
fail() { echo "FAIL: $*"; status=1; }

# Run the launcher with a clean HALOGEN_* environment plus the requested
# KEY=VALUE overrides. Arguments after `--` are passed to the launcher.
# PODMAN_LOG captures the argv the stub podman received.
run_launcher() {
  local log="$1"
  local home="$2"
  shift 2
  local -a overrides=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do
    overrides+=("$1")
    shift
  done
  if [ "${1:-}" = "--" ]; then
    shift
  fi
  env -u HALOGEN_MODEL_PROFILE -u HALOGEN_IMAGE -u HALOGEN_MODELS_DIR \
    -u HALOGEN_PORT -u HALOGEN_DOWNLOAD -u XDG_DATA_HOME \
    HOME="$home" PODMAN_LOG="$log" "${overrides[@]}" "$launcher" "$@"
}

assert_argv() { # label log expected...
  local label="$1"
  local log="$2"
  shift 2
  local -a expected=("$@")
  local -a actual=()
  if [ ! -s "$log" ]; then
    fail "$label: podman was not invoked"
    return
  fi
  read -r -a actual < "$log"
  if [ "$(printf '%s\n' "${expected[@]}")" = "$(printf '%s\n' "${actual[@]}")" ]; then
    ok "$label"
  else
    fail "$label: argv mismatch"
    echo "  expected:" >&2
    printf '    %s\n' "${expected[@]}" >&2
    echo "  actual:" >&2
    printf '    %s\n' "${actual[@]}" >&2
  fi
}

# --- default run ------------------------------------------------------------
home="$work/home"
default_log="$work/default.log"
run_argv=(
  run
  --name halogen-flash-run --rm --replace
  --device /dev/kfd --device /dev/dri
  --group-add keep-groups
  --security-opt seccomp=unconfined
  --ipc=host
  --ulimit memlock=-1:-1
  -v "$home/.local/share/halogen-flash/$default_profile/models:/models:rw"
  -v "$home/.local/share/halogen-flash/$default_profile/models/tokenizer:/tokenizer:ro"
  --network=host
  -e HALOGEN_API_PORT=8731
  -e "HALOGEN_DOWNLOAD=$default_repo"
  "$expected_image"
  all
)
if run_launcher "$default_log" "$home"; then
  assert_argv "default run uses pinned image, container name, qwen38 repo, rw mount and port" \
    "$default_log" "${run_argv[@]}"
else
  fail "default run exited non-zero"
fi

# --- profile selection and profile-scoped models dir -----------------------
# HOME=/home/test and XDG_DATA_HOME unset selects the Qwen4 repo and its
# profile-scoped models directory.
home_test="/home/test"
qwen4_log="$work/qwen4.log"
qwen4_argv=(
  run
  --name halogen-flash-run --rm --replace
  --device /dev/kfd --device /dev/dri
  --group-add keep-groups
  --security-opt seccomp=unconfined
  --ipc=host
  --ulimit memlock=-1:-1
  -v "$home_test/.local/share/halogen-flash/$qwen4_profile/models:/models:rw"
  -v "$home_test/.local/share/halogen-flash/$qwen4_profile/models/tokenizer:/tokenizer:ro"
  --network=host
  -e HALOGEN_API_PORT=8731
  -e "HALOGEN_DOWNLOAD=$qwen4_repo"
  "$expected_image"
  all
)
if run_launcher "$qwen4_log" "$home_test" "HALOGEN_MODEL_PROFILE=$qwen4_profile"; then
  assert_argv "HALOGEN_MODEL_PROFILE selects the Qwen4 repo and profile-scoped models dir" \
    "$qwen4_log" "${qwen4_argv[@]}"
else
  fail "qwen4 profile run exited non-zero"
fi

# --- HALOGEN_DOWNLOAD= disables download and makes /models read-only --------
no_download_log="$work/no-download.log"
no_download_argv=(
  run
  --name halogen-flash-run --rm --replace
  --device /dev/kfd --device /dev/dri
  --group-add keep-groups
  --security-opt seccomp=unconfined
  --ipc=host
  --ulimit memlock=-1:-1
  -v "$home/.local/share/halogen-flash/$default_profile/models:/models:ro"
  -v "$home/.local/share/halogen-flash/$default_profile/models/tokenizer:/tokenizer:ro"
  --network=host
  -e HALOGEN_API_PORT=8731
  "$expected_image"
  all
)
if run_launcher "$no_download_log" "$home" "HALOGEN_DOWNLOAD="; then
  assert_argv "empty HALOGEN_DOWNLOAD mounts /models read-only without the download env" \
    "$no_download_log" "${no_download_argv[@]}"
  if grep -q 'HALOGEN_DOWNLOAD' "$no_download_log"; then
    fail "empty HALOGEN_DOWNLOAD still produced a HALOGEN_DOWNLOAD argument"
  else
    ok "empty HALOGEN_DOWNLOAD passes no HALOGEN_DOWNLOAD -e entry"
  fi
else
  fail "empty HALOGEN_DOWNLOAD run exited non-zero"
fi

# --- HALOGEN_IMAGE / HALOGEN_MODELS_DIR / HALOGEN_PORT overrides ------------
override_log="$work/override.log"
override_image="registry.example/halogen-flash-server:custom"
override_models="/srv/custom/models"
override_argv=(
  run
  --name halogen-flash-run --rm --replace
  --device /dev/kfd --device /dev/dri
  --group-add keep-groups
  --security-opt seccomp=unconfined
  --ipc=host
  --ulimit memlock=-1:-1
  -v "$override_models:/models:rw"
  -v "$override_models/tokenizer:/tokenizer:ro"
  --network=host
  -e HALOGEN_API_PORT=9999
  -e "HALOGEN_DOWNLOAD=$default_repo"
  "$override_image"
  all
)
if run_launcher "$override_log" "$home" \
  "HALOGEN_IMAGE=$override_image" \
  "HALOGEN_MODELS_DIR=$override_models" \
  "HALOGEN_PORT=9999"; then
  assert_argv "HALOGEN_IMAGE, HALOGEN_MODELS_DIR and HALOGEN_PORT override the defaults" \
    "$override_log" "${override_argv[@]}"
else
  fail "override run exited non-zero"
fi

# --- extra arguments are appended before image and final role --------------
extra_log="$work/extra.log"
extra_argv=(
  run
  --name halogen-flash-run --rm --replace
  --device /dev/kfd --device /dev/dri
  --group-add keep-groups
  --security-opt seccomp=unconfined
  --ipc=host
  --ulimit memlock=-1:-1
  -v "$home/.local/share/halogen-flash/$default_profile/models:/models:rw"
  -v "$home/.local/share/halogen-flash/$default_profile/models/tokenizer:/tokenizer:ro"
  --network=host
  -e HALOGEN_API_PORT=8731
  -e "HALOGEN_DOWNLOAD=$default_repo"
  --foo bar
  "$expected_image"
  all
)
if run_launcher "$extra_log" "$home" -- --foo bar; then
  assert_argv "extra arguments appear before the image and final all role" \
    "$extra_log" "${extra_argv[@]}"
else
  fail "extra-argument run exited non-zero"
fi

# --- unknown profile fails with exit 2 and never invokes podman ------------
unknown_log="$work/unknown.log"
set +e
unknown_output="$(
  run_launcher "$unknown_log" "$home" "HALOGEN_MODEL_PROFILE=does-not-exist" 2>&1
)"
unknown_rc=$?
set -e
if [ "$unknown_rc" -eq 2 ]; then
  ok "unknown HALOGEN_MODEL_PROFILE exits 2"
else
  fail "unknown HALOGEN_MODEL_PROFILE exited $unknown_rc, expected 2"
fi
if [ ! -e "$unknown_log" ]; then
  ok "unknown HALOGEN_MODEL_PROFILE never invokes podman"
else
  fail "unknown HALOGEN_MODEL_PROFILE still invoked podman"
fi
if printf '%s\n' "$unknown_output" | grep -q "$default_profile" \
   && printf '%s\n' "$unknown_output" | grep -q "$qwen4_profile"; then
  ok "unknown HALOGEN_MODEL_PROFILE prints the available profile names"
else
  fail "unknown HALOGEN_MODEL_PROFILE does not list the available profiles: $unknown_output"
fi

exit "$status"
