#!/usr/bin/env bash
# Assert that scripts/no-mentions leaves no GitHub @mention in a PR body.
#
# Why this exists (issue #50): scripts/bump-image.sh pastes the upstream
# CHANGELOG and upstream commit subjects into the bump PR body, and those lines
# read "Thanks @someone for the report". A bare @handle in an issue or PR body is
# a mention -- the named person is notified and subscribed to the thread. Every
# image bump therefore pinged a dozen strangers who never asked to be here
# (PR #46: 9 handles, #47: 13, #48: 17, #49: 18).
#
# The fix wraps handles in backticks. GitHub's mention filter ignores text
# inside `code` and ```fences``` (HTMLPipeline::NodeFilter::MentionFilter:
# "Mentions within ```, <code>, and <a> elements are ignored"), so a wrapped
# handle still reads as a name and pings nobody. Backslash-escaping (`\@user`)
# does NOT work on GitHub -- github/markup#1168 -- so it is not an option.
#
# Run from the repo root: ./tests/test-no-mentions.sh
set -uo pipefail
cd "$(dirname "$0")/.."

SANITIZER="scripts/no-mentions"

status=0
fail() {
  echo "FAIL: $*"
  status=1
}
ok() { echo "ok: $*"; }

san() { printf '%s\n' "$1" | "$SANITIZER"; }

# Oracle, deliberately stricter than the implementation: every mention-shaped
# token in the text must sit right after a backtick (i.e. inside a code span) or
# be glued to a preceding word character (an email, or `image:1.2.3@sha256:...`,
# neither of which GitHub can turn into a mention). Anything else is a ping.
# `@@` diff hunk headers do not match: the second @ is followed by a space.
bare_handles() {
  python3 -c '
import re, sys
text = sys.stdin.read()
bad = re.findall(r"(?<![A-Za-z0-9`])@[A-Za-z0-9][A-Za-z0-9-]{0,38}", text)
for b in bad:
    print(b)
'
}

# --- 1. the bug: a handle in prose must not survive bare ---------------------
out="$(san '  refused at load time. Thanks @claudejaune for the request.')"
if [ "$out" = '  refused at load time. Thanks `@claudejaune` for the request.' ]; then
  ok "handle in prose is wrapped in backticks"
else
  fail "handle in prose not neutralised: $out"
fi

# --- 2. more than one handle on a line ---------------------------------------
out="$(san 'Thanks @peterurbanec and @dgalaganov for the report and the analysis.')"
if [ "$out" = 'Thanks `@peterurbanec` and `@dgalaganov` for the report and the analysis.' ]; then
  ok "every handle on a line is wrapped"
else
  fail "only some handles wrapped: $out"
fi

# --- 3. handles in upstream commit subjects ----------------------------------
out="$(san '- a1b2c3d Fix tool call finishing for @Tsury when prose follows (#210)')"
if [ -z "$out" ]; then
  fail "sanitizer produced no output for a commit subject"
elif [ -z "$(printf '%s\n' "$out" | bare_handles)" ]; then
  ok "handle in a commit subject leaves no bare mention"
else
  fail "commit subject still pings: $out"
fi

# --- 4. text already inside inline code is left exactly as it was ------------
for s in \
  'pull it: `sudo podman pull ghcr.io/peonist-ai/halogen-flash-server:0.18.21@sha256:21006e5347f974`' \
  'quote a handle as `@claudejaune` and nobody is notified' \
  'mail dev@example.com about it'
  do
  out="$(san "$s")"
  if [ "$out" = "$s" ]; then
    ok "untouched: $s"
  else
    fail "rewrote text it should not touch
  in:  $s
  out: $out"
  fi
done

# --- 5. fenced blocks are left exactly as they were --------------------------
fenced='before
```diff
@@ -12,7 +12,7 @@ services:
-#   Thanks @someone for the report
+#   Thanks @someoneelse for the report
```
after'
out="$(san "$fenced")"
if [ "$out" = "$fenced" ]; then
  ok "fenced diff passes through byte-identical"
else
  fail "rewrote a fenced block:
$out"
fi

# --- 6. an unclosed fence runs to end of input, as GitHub renders it ---------
# The CHANGELOG slice is truncated by `head_n 200`, so an unbalanced fence is a
# real shape. CommonMark (and GitHub) run an unclosed fence to the end of the
# document, so everything after it is code and cannot ping anyone.
unclosed='before
```sh
Thanks @someone for the report'
out="$(san "$unclosed")"
if [ "$out" = "$unclosed" ]; then
  ok "unclosed fence treated as code to end of input"
else
  fail "rewrote an unclosed fence:
$out"
fi

# --- 7. team handles ---------------------------------------------------------
out="$(san 'cc @opensource/core-team for triage')"
if [ "$out" = 'cc `@opensource/core-team` for triage' ]; then
  ok "team handle is wrapped whole"
else
  fail "team handle not wrapped whole: $out"
fi

# --- 8. idempotent -----------------------------------------------------------
once="$(san 'Thanks @claudejaune and @Tsury for the reports.')"
twice="$(san "$once")"
if [ "$once" != 'Thanks `@claudejaune` and `@Tsury` for the reports.' ]; then
  fail "first pass did not wrap both handles: $once"
elif [ "$once" = "$twice" ]; then
  ok "running it twice changes nothing further"
else
  fail "not idempotent:
 once: $once
twice: $twice"
fi

# --- 9. a body with no handles is not rewritten at all -----------------------
plain='# What moved

| artifact | pinned before | upstream now |
|---|---|---|
| image | `ghcr.io/peonist-ai/halogen-flash-server:0.20.2` | *unchanged* |'
out="$(san "$plain")"
if [ "$out" = "$plain" ]; then
  ok "handle-free body is byte-identical"
else
  fail "rewrote a handle-free body:
$out"
fi

# --- 10. the real shape: an excerpt of the body that drew the complaint ------
# Lines 261-393 of PR #49, reduced to what pings: the image row (a handle-shaped
# @sha256 inside code), a fenced contract diff, and CHANGELOG prose.
fixture=$(cat <<'EOF'
| artifact | pinned before | upstream now |
|---|---|---|
| image | `ghcr.io/peonist-ai/halogen-flash-server:0.18.15@sha256:cde6ae91ab3497a4` | `ghcr.io/peonist-ai/halogen-flash-server:0.18.21@sha256:21006e5347f974` |

- [ ] Pulled on llm01 before deploy:
      `sudo -u ollama podman pull ghcr.io/peonist-ai/halogen-flash-server:0.18.21@sha256:21006e5347f974`

<details><summary>docker-compose.yml diff (upstream contract)</summary>

```diff
@@ -12,7 +12,7 @@
-#     -p 8731:8731 ghcr.io/peonist-ai/halogen-flash-server:0.18.15
+#     -p 8731:8731 ghcr.io/peonist-ai/halogen-flash-server:0.18.21
```

</details>

<details><summary>upstream CHANGELOG 0.18.15 -> 0.18.21</summary>

## 0.18.21

- The pool limit is now a request may carry as many images as fit in the
  context. Thanks @wangbinyq and @Tsury for the
  report.
- The reply finishes there again when prose follows it. Thanks @pugant for the report.
- Removed from the flag reference. Thanks @svenwaro for the report.
- `X-Halogen-Keep` and `HALOGEN_FORK_MAP=claude-code` are unchanged. Thanks
  @peterurbanec and @dgalaganov for the

</details>
EOF
)
out="$(printf '%s\n' "$fixture" | "$SANITIZER")"
if [ "$(printf '%s\n' "$out" | wc -l)" != "$(printf '%s\n' "$fixture" | wc -l)" ]; then
  fail "line count changed: $(printf '%s\n' "$out" | wc -l) vs $(printf '%s\n' "$fixture" | wc -l)"
elif [ -z "$(printf '%s\n' "$out" | bare_handles)" ]; then
  ok "PR #49 excerpt: no bare handle anywhere in the body"
else
  fail "PR #49 excerpt still pings:
$(printf '%s\n' "$out" | bare_handles)"
fi
if printf '%s\n' "$out" | grep -qF '`ghcr.io/peonist-ai/halogen-flash-server:0.18.21@sha256:21006e5347f974`'; then
  ok "image reference row survives intact"
else
  fail "mangled the image reference row:
$out"
fi
if printf '%s\n' "$out" | grep -qF -- '-#     -p 8731:8731 ghcr.io/peonist-ai/halogen-flash-server:0.18.15'; then
  ok "fenced contract diff survives intact"
else
  fail "mangled the fenced contract diff:
$out"
fi

# --- 11. the wiring: bump-image.sh must run the body through it --------------
# The sanitizer only helps if the body actually passes through it. This is the
# one assertion that covers the call site rather than the tool.
if grep -qE 'no-mentions.*BODY_FILE|BODY_FILE.*no-mentions' scripts/bump-image.sh; then
  ok "bump-image.sh pipes the PR body through the sanitizer"
else
  fail "scripts/bump-image.sh writes BODY_FILE without running it through ${SANITIZER}"
fi

if [ "$status" -eq 0 ]; then
  echo "all checks passed"
else
  echo "FAILURES ABOVE"
fi
exit "$status"
