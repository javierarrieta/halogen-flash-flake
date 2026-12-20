#!/usr/bin/env bash
# Run the generated weights-sync script against temp weight trees with stubbed
# hf/systemctl to prove the one-time migration guards refuse safely and the
# documented migration recipes leave a tree the module adopts.
#
# Run from the repo root: ./tests/test-weights-guard.sh
set -uo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/scripts" "$work/logs"

cat > "$work/bin/hf" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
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
exit 0
EOF
chmod +x "$work/bin/hf" "$work/bin/systemctl"

passes=0
failures=0
check() {
  local label="$1"
  shift
  if "$@"; then
    echo "ok: $label"
    passes=$((passes + 1))
  else
    echo "FAIL: $label"
    failures=$((failures + 1))
  fi
}
fail_msg() {
  echo "FAIL: $*"
  failures=$((failures + 1))
}
not_grep() {
  ! grep -qF "$1" "$2"
}

prepare_case() {
  local name="$1" profile="$2" revision="$3" base_override="${4:-}"
  if [ -n "$base_override" ]; then
    BASE="$base_override"
  else
    BASE="$work/$name/base"
  fi
  REVFILE="$work/$name/target-revision"
  SYNC="$work/scripts/$name-sync.sh"
  OUT="$work/logs/$name.out"
  ERR="$work/logs/$name.err"
  SYNC_RC=0
  mkdir -p "$(dirname "$BASE")" "$(dirname "$REVFILE")"
  printf 'profile=%s\nrevision=%s\n' "$profile" "$revision" > "$REVFILE"
  if ! nix-instantiate --eval --raw \
    --expr "import ./tests/weights-sync-render.nix { profile = \"$profile\"; base = \"$BASE\"; revision = \"$revision\"; }" \
    > "$SYNC" 2> "$SYNC.err"; then
    fail_msg "render failed for $name: $(tail -n1 "$SYNC.err")"
    return 1
  fi
  sed -i \
    -e "s|^[[:space:]]*hf=.*|hf=$work/bin/hf|" \
    -e "s|^[[:space:]]*systemctl=.*|systemctl=$work/bin/systemctl|" \
    -e "s|^[[:space:]]*targetRevisionFile=.*|targetRevisionFile=$REVFILE|" \
    "$SYNC"
}

run_sync() {
  bash "$SYNC" > "$OUT" 2> "$ERR"
  SYNC_RC=$?
}

# 1. Fresh install passes the guards and completes with a valid current link.
prepare_case fresh qwen38-flash-next revtest
run_sync
check "fresh install exits 0" test "$SYNC_RC" -eq 0
check "fresh current symlink exists" test -L "$BASE/qwen38-flash-next/current"
check "fresh current points at revision tree" test "$(readlink "$BASE/qwen38-flash-next/current")" = "$BASE/qwen38-flash-next/versions/revtest"
check "fresh revision tree exists" test -d "$BASE/qwen38-flash-next/versions/revtest"

# 2. Profile named versions does not false-positive on base/versions.
prepare_case versions versions revtest
mkdir -p "$BASE/versions"
run_sync
check "profile versions exits 0" test "$SYNC_RC" -eq 0
check "profile versions no legacy refusal" not_grep "legacy " "$ERR"
check "profile versions current symlink valid" test "$(readlink "$BASE/versions/current")" = "$BASE/versions/versions/revtest"

# 3. Profile named foo.hgn does not false-positive on a directory matching *.hgn.
prepare_case foohgn foo.hgn revtest
mkdir -p "$BASE/foo.hgn"
run_sync
check "profile foo.hgn exits 0" test "$SYNC_RC" -eq 0
check "profile foo.hgn no legacy refusal" not_grep "legacy " "$ERR"
check "profile foo.hgn current symlink valid" test "$(readlink "$BASE/foo.hgn/current")" = "$BASE/foo.hgn/versions/revtest"

# 4. Profile named current works on a fresh install (rootless tmpfiles dir).
prepare_case current current revtest
mkdir -p "$BASE/current"
run_sync
check "profile current exits 0" test "$SYNC_RC" -eq 0
check "profile current no legacy refusal" not_grep "legacy " "$ERR"
check "profile current symlink valid" test "$(readlink "$BASE/current/current")" = "$BASE/current/versions/revtest"

# 5. Legacy flat weights in the base dir refuse with correct, non-nesting instructions.
prepare_case flat qwen38-flash-next revtest
mkdir -p "$BASE/tokenizer" "$BASE/.cache/hub"
printf 'weights\n' > "$BASE/legacy.hgn"
printf 'tok\n' > "$BASE/tokenizer/tok.json"
printf 'cache\n' > "$BASE/.cache/hub/meta"
run_sync
check "legacy flat refuses" test "$SYNC_RC" -eq 1
check "legacy flat names base dir" grep -qF "legacy flat weights in $BASE" "$ERR"
check "legacy flat generic refusal wording" grep -qF "refusing to fetch a duplicate weights copy" "$ERR"
check "legacy flat no hardcoded GiB" not_grep "GiB" "$ERR"
check "legacy flat no hf re-verifies claim" not_grep "hf re-verifies" "$ERR"
check "legacy flat creates target dir" grep -qF "mkdir -p '$BASE/qwen38-flash-next/versions/revtest'" "$ERR"
check "legacy flat moves hgn" grep -qF "mv '$BASE'/*.hgn '$BASE/qwen38-flash-next/versions/revtest'/" "$ERR"
check "legacy flat moves tokenizer" grep -qF "mv '$BASE/tokenizer' '$BASE/qwen38-flash-next/versions/revtest'/" "$ERR"
check "legacy flat relocates cache" grep -qF "mkdir -p '$BASE/qwen38-flash-next/.cache'" "$ERR"
check "legacy flat creates current symlink" grep -qF "ln -sfn '$BASE/qwen38-flash-next/versions/revtest' '$BASE/qwen38-flash-next/current'" "$ERR"
check "legacy flat applies revision wording" grep -qF "the moved tree is used as revision revtest" "$ERR"
check "legacy flat guard before mkdir versionsDir" test ! -d "$BASE/qwen38-flash-next/versions"

# Apply the documented flat recipe and re-run: it must adopt the moved tree.
target="$BASE/qwen38-flash-next"
revision=revtest
mkdir -p "$target/versions/$revision"
mv "$BASE"/*.hgn "$target/versions/$revision"/
[ ! -d "$BASE/tokenizer" ] || mv "$BASE/tokenizer" "$target/versions/$revision"/
if [ -d "$BASE/.cache" ]; then
  mkdir -p "$target/.cache"
  cp -a "$BASE/.cache/." "$target/.cache/" && rm -rf "$BASE/.cache"
fi
ln -sfn "$target/versions/$revision" "$target/current"
run_sync
check "legacy flat re-run exits 0 after migration" test "$SYNC_RC" -eq 0
check "legacy flat migrated file intact" test -f "$target/versions/revtest/legacy.hgn"
check "legacy flat migrated tokenizer intact" test -f "$target/versions/revtest/tokenizer/tok.json"
check "legacy flat migrated cache intact" test -f "$target/.cache/hub/meta"
check "legacy flat re-run leaves valid current" test "$(readlink "$target/current")" = "$target/versions/revtest"
check "legacy flat no nested versions/versions" test ! -d "$target/versions/versions"

# 6. Legacy base-level versioned layout refuses with contents-moving instructions.
prepare_case ver qwen38-flash-next oldrev
mkdir -p "$BASE/versions/oldrev" "$BASE/.cache/hub"
printf 'weights\n' > "$BASE/versions/oldrev/model.hgn"
printf 'cache\n' > "$BASE/.cache/hub/meta"
ln -s "$BASE/versions/oldrev" "$BASE/current"
run_sync
target="$BASE/qwen38-flash-next"
check "legacy versioned refuses" test "$SYNC_RC" -eq 1
check "legacy versioned names base dir" grep -qF "legacy versioned weights found directly under $BASE" "$ERR"
check "legacy versioned generic refusal wording" grep -qF "refusing to fetch a duplicate weights copy" "$ERR"
check "legacy versioned no hardcoded GiB" not_grep "GiB" "$ERR"
check "legacy versioned creates profile versions dir" grep -qF "mkdir -p '$target/versions'" "$ERR"
check "legacy versioned moves contents into profile versions" grep -qF "[ ! -d '$BASE/versions' ] || mv '$BASE/versions'/* '$target/versions'/" "$ERR"
check "legacy versioned does not move versions dir into modelsDir" not_grep "mv '$BASE/versions' '$target'/" "$ERR"
check "legacy versioned removes emptied old versions dir" grep -qF "rmdir '$BASE/versions' 2>/dev/null || true" "$ERR"
check "legacy versioned carries cache safely" grep -qF "cp -a '$BASE/.cache/.' '$target/.cache/'" "$ERR"
check "legacy versioned creates current symlink" grep -qF "ln -sfn '$target/versions/<revision>' '$target/current'" "$ERR"
check "legacy versioned revision hint mentions old current" grep -qF "basename of the old '$BASE/current' target" "$ERR"
check "legacy versioned removes old current" grep -qF "rm -f '$BASE/current'" "$ERR"
check "legacy versioned guard before mkdir versionsDir" test ! -d "$target/versions"

# Apply the documented versioned recipe and re-run: it must adopt the moved tree.
mkdir -p "$target/versions"
mv "$BASE/versions"/* "$target/versions"/
rmdir "$BASE/versions" 2>/dev/null || true
if [ -d "$BASE/.cache" ]; then
  mkdir -p "$target/.cache"
  cp -a "$BASE/.cache/." "$target/.cache/" && rm -rf "$BASE/.cache"
fi
ln -sfn "$target/versions/oldrev" "$target/current"
rm -f "$BASE/current"
run_sync
check "legacy versioned re-run exits 0 after migration" test "$SYNC_RC" -eq 0
check "legacy versioned migrated model intact" test -f "$target/versions/oldrev/model.hgn"
check "legacy versioned migrated cache intact" test -f "$target/.cache/hub/meta"
check "legacy versioned re-run leaves valid current" test "$(readlink "$target/current")" = "$target/versions/oldrev"
check "legacy versioned no nested versions/versions" test ! -d "$target/versions/versions"
check "legacy versioned old base current removed" test ! -e "$BASE/current"

# 7. Profile named versions plus a legacy base current collides safely, no recipe.
prepare_case vercollide versions revtest
mkdir -p "$BASE/versions/oldrev"
printf 'weights\n' > "$BASE/versions/oldrev/model.hgn"
ln -s "$BASE/versions/oldrev" "$BASE/current"
run_sync
check "versions collision refuses" test "$SYNC_RC" -eq 1
check "versions collision explains collision" grep -qF "collides with the legacy base-level weights layout" "$ERR"
check "versions collision suggests manual move" grep -qF "move the legacy weights to a non-colliding profile directory manually" "$ERR"
check "versions collision no self-nesting recipe" not_grep "mkdir -p '$BASE/versions/versions'" "$ERR"
check "versions collision leaves old tree intact" test -f "$BASE/versions/oldrev/model.hgn"

# 8. Profile named current plus a legacy base current symlink collides safely.
prepare_case curcollide current revtest
mkdir -p "$BASE/versions/oldrev"
printf 'weights\n' > "$BASE/versions/oldrev/model.hgn"
ln -s "$BASE/versions/oldrev" "$BASE/current"
run_sync
check "current collision refuses" test "$SYNC_RC" -eq 1
check "current collision explains collision" grep -qF "collides with the legacy base-level weights layout" "$ERR"
check "current collision leaves old tree intact" test -f "$BASE/versions/oldrev/model.hgn"

# 9. An intent naming another profile must not be fetched by this unit.
prepare_case mismatch qwen38-flash-next revtest
printf 'profile=qwen4-35b-a3b-ht4\nrevision=revtest\n' > "$REVFILE"
run_sync
check "mismatched profile intent exits non-zero" test "$SYNC_RC" -ne 0
check "mismatched profile intent names profiles" grep -qF "intent is for profile 'qwen4-35b-a3b-ht4'; this unit owns profile 'qwen38-flash-next'" "$ERR"
check "mismatched profile intent leaves no target tree" test ! -e "$BASE/qwen38-flash-next"
check "mismatched profile intent leaves no current link" test ! -L "$BASE/qwen38-flash-next/current"

# 10. Another profile literally named `versions` is not mistaken for the legacy
#     base-level layout when switching to a different profile.
prepare_case versions-sibling qwen38-flash-next revtest
mkdir -p "$BASE/versions/versions/oldrev"
printf 'weights\n' > "$BASE/versions/versions/oldrev/model.hgn"
ln -s "$BASE/versions/versions/oldrev" "$BASE/versions/current"
run_sync
check "versions profile tree not legacy refusal" test "$SYNC_RC" -eq 0
check "versions profile tree no legacy message" not_grep "legacy versioned" "$ERR"
check "versions profile tree intact" test -f "$BASE/versions/versions/oldrev/model.hgn"
check "versions profile current intact" test "$(readlink "$BASE/versions/current")" = "$BASE/versions/versions/oldrev"
check "new profile fetched independently" test "$(readlink "$BASE/qwen38-flash-next/current")" = "$BASE/qwen38-flash-next/versions/revtest"

# 11. An empty $baseDir/versions (tmpfiles' modelsDir for a versions profile,
#     or a leftover aborted mkdir) is not the legacy base-level tree.
prepare_case emptyversions qwen38-flash-next revtest
mkdir -p "$BASE/versions"
run_sync
check "empty base versions exits 0" test "$SYNC_RC" -eq 0
check "empty base versions no legacy refusal" not_grep "legacy versioned" "$ERR"
check "empty base versions creates current" test "$(readlink "$BASE/qwen38-flash-next/current")" = "$BASE/qwen38-flash-next/versions/revtest"

# 12. A profile named tokenizer must not print a recipe that moves the legacy
#     tokenizer directory into itself when flat weights sit at the base level.
prepare_case tokencollide tokenizer revtest
mkdir -p "$BASE/tokenizer"
printf 'tok\n' > "$BASE/tokenizer/tokenizer.json"
printf 'weights\n' > "$BASE/old.hgn"
run_sync
check "tokenizer profile flat legacy refuses" test "$SYNC_RC" -eq 1
check "tokenizer profile collision explains" grep -qF "collides with the legacy base-level weights layout" "$ERR"
check "tokenizer profile tree intact" test -f "$BASE/tokenizer/tokenizer.json"

# 13. A markerless target tree with no current link must be linked (and
#     restarted), not reported complete while leaving current absent.
prepare_case markerless qwen38-flash-next revtest
mkdir -p "$BASE/qwen38-flash-next/versions/revtest"
printf 'weights\n' > "$BASE/qwen38-flash-next/versions/revtest/model.hgn"
run_sync
check "markerless tree exits 0" test "$SYNC_RC" -eq 0
check "markerless tree writes marker" test -f "$BASE/qwen38-flash-next/versions/revtest/.halogen-weights-complete"
check "markerless tree creates current" test "$(readlink "$BASE/qwen38-flash-next/current")" = "$BASE/qwen38-flash-next/versions/revtest"

# 14. A target tree whose marker already matches must still create/flip
#     current if it is missing.
prepare_case markerflip fixture revtest
mkdir -p "$BASE/fixture/versions/revtest"
printf 'rev=revtest|excl=\n' > "$BASE/fixture/versions/revtest/.halogen-weights-complete"
run_sync
check "matching marker missing current exits 0" test "$SYNC_RC" -eq 0
check "matching marker creates current" test "$(readlink "$BASE/fixture/current")" = "$BASE/fixture/versions/revtest"

# 15. Paths with spaces are shell-escaped in the generated script and in the
#     printed remediation commands.
prepare_case spaced qwen38-flash-next revtest "$work/space base/base"
run_sync
check "spaced base exits 0" test "$SYNC_RC" -eq 0
check "spaced base creates current" test "$(readlink "$BASE/qwen38-flash-next/current")" = "$BASE/qwen38-flash-next/versions/revtest"

prepare_case spacedflat qwen38-flash-next revtest "$work/space flat/base"
mkdir -p "$BASE"
printf 'weights\n' > "$BASE/old.hgn"
run_sync
check "spaced legacy flat refuses" test "$SYNC_RC" -eq 1
check "spaced legacy flat quotes recipe paths" grep -qF "mkdir -p '$BASE/qwen38-flash-next/versions/revtest'" "$ERR"

# 16. A base path containing a single quote prints a syntactically valid recipe.
prepare_case quotedflat qwen38-flash-next revtest "$work/it's base/base"
mkdir -p "$BASE"
printf 'weights\n' > "$BASE/old.hgn"
run_sync
check "quoted legacy flat refuses" test "$SYNC_RC" -eq 1
recipe_line="$(grep -F "mkdir -p" "$ERR" | head -n1 || true)"
if [ -n "$recipe_line" ] && printf '%s\n' "$recipe_line" | bash -n; then
  echo "ok: quoted legacy flat recipe is valid shell"
  passes=$((passes + 1))
else
  fail_msg "quoted legacy flat recipe missing or invalid: $recipe_line"
fi

echo "weights guard: pass=$passes fail=$failures"
[ "$failures" -eq 0 ]
