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
# Wrapping is only neutral when the two backticks pair with each other, and
# CommonMark pairs a run of N backticks with the next run of exactly N, across
# lines. The first version of the tool scanned one line at a time and so missed
# the multi-line code spans the upstream CHANGELOG actually contains; sections
# 3a-3d below are that bug, pinned.
#
# Two more block rules were wrong in the version reviewed, and both escaped the
# oracle because it shared the tool's block model: four spaces under a bullet is
# a paragraph continuation, not code (section 4b), and a "|" line is only a
# block start when GFM parses it as a table row (section 5b). Those two are
# pinned here as well, and each is also checked against GitHub's own renderer by
# check_render, which is the part the tool cannot agree with itself about.
#
# Run from the repo root: ./tests/test-no-mentions.sh
#
# With gh and a token in the environment (GH_TOKEN or GITHUB_TOKEN) the render
# cross-checks run for real; without them they report skipped and everything
# else still gates, so the suite works offline and a flaky API cannot wedge CI.
set -uo pipefail
cd "$(dirname "$0")/.." || {
  echo "FAIL: cannot cd to the repo root"
  exit 1
}

SANITIZER="scripts/no-mentions"

status=0
fail() {
  echo "FAIL: $*"
  status=1
}
ok() { echo "ok: $*"; }

san() { printf '%s\n' "$1" | "$SANITIZER"; }

# Oracle: print every handle that GitHub would still read as a mention.
#
# A handle is safe if it is glued to a preceding word character (an email, or
# `image:1.2.3@sha256:...`, neither of which GitHub can turn into a mention), or
# if it sits inside a code span. Spans are computed the way CommonMark computes
# them -- a run of N backticks closes on the next run of exactly N, and a span
# reaches across the lines of its block -- because "the character before the @
# is a backtick" is NOT evidence of safety: an unclosed opener earlier in the
# block makes that backtick a closer, and the handle is prose again.
#
# The block boundaries (blank line, fence, heading, list item, table row, HTML
# line) are shared with the tool deliberately; a line-local check cannot infer
# them at all. What is independent here is the span algorithm, which is what the
# first version of the tool got wrong.
#
# Sharing the block model is also a blind spot: when the model was wrong about an
# indented line under a bullet, this oracle agreed with the tool and reported a
# clean body that GitHub was about to render as a live mention. So this oracle is
# NOT the last word -- render_live() below asks GitHub itself, and both must
# agree for a fixture to pass.
bare_handles() {
  python3 -c '
import re, sys
text = sys.stdin.read()
FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
BLANK = re.compile(r"^\s*$")
LIST = re.compile(r"( *)(?:([-*+])|(\d{1,9}[.)]))([ \t]+|$)")
PIPE = re.compile(r"^ {0,3}\|")
CELL = re.compile(r":?-+:?")
BLOCK = re.compile(
    r"^ {0,3}(?:"
    r"#{1,6}(?:\s|$)|>|[-*+][ \t]|\d{1,9}[.)][ \t]"
    r"|(?:-{3,}|={3,}|\*{3,}|_{3,})[ \t]*$"
    r"|</?[A-Za-z][^>]*>[ \t]*$"
    r")"
)
HANDLE = re.compile(
    r"(?<![A-Za-z0-9])@"
    r"([A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?)"
    r"(?:/[A-Za-z0-9][A-Za-z0-9-]*)?"
)

def content_col(line):
    m = LIST.match(line)
    if m is None:
        return None
    ind, bullet, ordered, sp = m.groups()
    mk = bullet or ordered
    if not mk or not sp:
        return None
    end = len(ind) + len(mk)
    if len(sp) > 4:
        return end + 1
    c = end
    for ch in sp:
        c += 1 if ch != "\t" else 4 - c % 4
    return c

def delim(line):
    if len(line) - len(line.lstrip(" ")) > 3:
        return False
    s = line.strip()
    if "|" not in s or "-" not in s:
        return False
    if s.startswith("|"): s = s[1:]
    if s.endswith("|"): s = s[:-1]
    cells = s.split("|")
    return bool(cells) and all(CELL.fullmatch(c.strip()) for c in cells)

kinds = []
fence = None
previous = "blank"
items = []
lines = text.split("\n")
for line in lines:
    indent = len(line) - len(line.lstrip(" "))
    if fence is None and not BLANK.match(line):
        while items and indent < items[-1]:
            items.pop()
        c = content_col(line)
        if c is not None and c > (items[-1] if items else 0):
            items.append(c)
    code_from = 4 + (items[-1] if items else 0)
    marker = FENCE.match(line)
    if fence is not None:
        if marker and marker.group(1)[0] == fence[0] and len(marker.group(1)) >= len(fence):
            kind, fence = "fence", None
        else:
            kind = "code"
    elif marker:
        kind, fence = "fence", marker.group(1)
    elif BLANK.match(line):
        kind = "blank"
    elif indent >= code_from and previous in ("blank", "code"):
        kind = "code"
    else:
        kind = "text"
    kinds.append((kind, line))
    previous = kind

rows = [False] * len(lines)
for i, line in enumerate(lines):
    if not PIPE.match(line):
        continue
    nxt = lines[i + 1] if i + 1 < len(lines) else ""
    if delim(nxt) or (i and rows[i - 1]):
        rows[i] = True

def spans(block):
    out = []
    open_at = None
    open_len = 0
    i = 0
    while i < len(block):
        if block[i] != "`":
            i += 1
            continue
        end = i
        while end < len(block) and block[end] == "`":
            end += 1
        run = end - i
        if open_at is None:
            open_at, open_len = i, run
        elif run == open_len:
            out.append((open_at + open_len, i))
            open_at = None
        i = end
    return out

block = []
blocks = []
for i, (kind, line) in enumerate(kinds):
    if kind != "text" or BLANK.match(line):
        if block:
            blocks.append(block)
            block = []
        continue
    if (rows[i] or BLOCK.match(line)) and block:
        blocks.append(block)
        block = []
    block.append(line)
if block:
    blocks.append(block)

for block in blocks:
    text_block = "\n".join(block)
    closed = spans(text_block)
    for match in HANDLE.finditer(text_block):
        if any(start <= match.start() < end for start, end in closed):
            continue
        print(match.group(0))
'
}

# Second oracle, and the independent one: ask GitHub how the body actually renders
# and look for a mention-shaped token outside <code>, <pre> and <a> -- the three
# elements GitHub's mention filter skips. This is what catches a wrong block model
# that the oracle above shares with the tool. Reads the sanitized body on stdin,
# takes the unsanitized one as $1, and prints the live handles, NOTHING when the
# raw body had no mention to begin with (a renderer that tells us nothing must not
# read as a pass), or SKIP when gh or a token is missing or the API fails.
render_live() {
  python3 -c '
import re, subprocess, sys

def live(text):
    p = subprocess.run(
        ["gh", "api", "markdown", "-f", "text=" + text, "-f", "mode=markdown"],
        capture_output=True, text=True)
    if p.returncode:
        return None
    html = re.sub(r"<(code|pre|a)\b.*?</\1>", "", p.stdout, flags=re.S | re.I)
    return re.findall(r"(?<![A-Za-z0-9])@[A-Za-z0-9-]{1,39}", html)

before, after = live(sys.argv[1]), live(sys.stdin.read())
if before is None or after is None:
    print("SKIP")
elif not before:
    print("NOTHING")
else:
    print(" ".join(after))
' "$1" 2>/dev/null || echo SKIP
}

check_render() {  # $1 label, $2 body before, $3 body after
  result="$(printf '%s\n' "$3" | render_live "$2")"
  case "$result" in
    SKIP)    ok "$1: render cross-check skipped (no gh or token)" ;;
    NOTHING) fail "$1: the cross-check found no mention in the raw body either, so it proves nothing" ;;
    "")      ok "$1: GitHub renders no live mention" ;;
    *)       fail "$1: GitHub still renders a live mention: $result" ;;
  esac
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

# --- 3a. a code span that closes on the NEXT line, handle on the opener ------
# The shape that broke the first version: PR #49 body, "(`prompt is\n  long: N
# tokens > M maximum`)". Wrapping here inserts a backtick that the open span
# swallows as its closer, which puts the handle back in prose and pings.
multiline=$(cat <<'EOF'
- Message (`prompt is long @pugant here
  too long`). Fixed.
EOF
)
out="$(printf '%s\n' "$multiline" | "$SANITIZER")"
if [ "$out" != "$multiline" ]; then
  fail "rewrote a handle already inside a multi-line code span:
$out"
elif [ -n "$(printf '%s\n' "$out" | bare_handles)" ]; then
  fail "multi-line code span still pings: $out"
else
  ok "handle inside a multi-line code span is left alone and does not ping"
fi

# --- 3b. same span, handle on the line that closes it ------------------------
closer=$(cat <<'EOF'
- Refused over context (`prompt is
  long: N tokens > M maximum`), which Claude Code retries on. Thanks @pugant.
EOF
)
out="$(printf '%s\n' "$closer" | "$SANITIZER")"
expected=$(cat <<'EOF'
- Refused over context (`prompt is
  long: N tokens > M maximum`), which Claude Code retries on. Thanks `@pugant`.
EOF
)
if [ "$out" != "$expected" ]; then
  fail "handle on the closing line of a multi-line span not wrapped:
$out"
elif [ -n "$(printf '%s\n' "$out" | bare_handles)" ]; then
  fail "closing-line case still pings: $out"
else
  ok "handle after a closed multi-line span is wrapped"
fi

# --- 3c. a backtick that never closes ----------------------------------------
# Nothing to pair with, so GitHub renders the backtick literally and the handle
# is prose. Backticks cannot help here; the @ has to go fullwidth instead.
out="$(san 'use `flag to fix it. Thanks @x for the report')"
if [ "$out" = 'use `flag to fix it. Thanks ＠x for the report' ]; then
  ok "unmatched backtick falls back to a non-mention @"
else
  fail "unmatched backtick mishandled: $out"
fi
out="$(san 'use `flag to fix it. Thanks @x for the report')"
if [ "$(printf '%s\n' "$out" | bare_handles)" != "" ]; then
  fail "unmatched backtick still pings: $out"
else
  ok "unmatched backtick leaves no live mention"
fi
once="$(san 'use `flag to fix it. Thanks @x for the report')"
twice="$(printf '%s\n' "$once" | "$SANITIZER")"
if [ "$once" = "$twice" ]; then
  ok "the fullwidth fallback is idempotent"
else
  fail "fullwidth fallback is not idempotent:
 once: $once
twice: $twice"
fi

# --- 3d. an opener left open on an earlier line of the same block ------------
openblock=$(cat <<'EOF'
a `
b ` c ` d @x here
EOF
)
out="$(printf '%s\n' "$openblock" | "$SANITIZER")"
if [ -n "$(printf '%s\n' "$out" | bare_handles)" ]; then
  fail "handle after an opener carried in from an earlier line still pings:
$out"
else
  ok "opener carried in from an earlier line is accounted for"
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

# --- 4a. an indented code block is left exactly as it was --------------------
indented=$(cat <<'EOF'
pinned digest:

    sudo podman pull ghcr.io/peonist-ai/halogen-flash-server:0.20.2
    Thanks @pugant for the report
EOF
)
out="$(printf '%s\n' "$indented" | "$SANITIZER")"
if [ "$out" != "$indented" ]; then
  fail "rewrote an indented code block:
$out"
else
  ok "indented code block passes through byte-identical"
fi

# --- 4b. four spaces under a bullet is prose, not code ------------------------
# The shape that escaped review. CommonMark needs content column + 4 before an
# indented line is code, and the content column of "- foo" is 2, so four spaces
# under a bullet is a paragraph continuation: GitHub renders it <p> and mentions
# whatever sits in it. Reading every four-space line as code left @claudejaune
# bare here, and the structural oracle above agreed because it shared the rule.
bullet=$(cat <<'EOF'
- The pool limit changed. Thanks @pugant for the report.

    Also thanks @claudejaune for the request.
EOF
)
expected=$(cat <<'EOF'
- The pool limit changed. Thanks `@pugant` for the report.

    Also thanks `@claudejaune` for the request.
EOF
)
out="$(printf '%s\n' "$bullet" | "$SANITIZER")"
if [ "$out" != "$expected" ]; then
  fail "left a handle bare on an indented continuation under a bullet:
$out"
elif [ -n "$(printf '%s\n' "$out" | bare_handles)" ]; then
  fail "indented continuation under a bullet still pings:
$out"
else
  ok "indented continuation under a bullet is scrubbed"
fi
check_render "indented continuation under a bullet" "$bullet" "$out"

# --- 4c. ... and six spaces under a bullet is code again ----------------------
# The other side of the same rule, so the fix does not over-scrub: content column
# 2 plus 4 is 6, and at six spaces the block really is code to GitHub, so the
# handle stays exactly as it was and no backticks are inserted into the listing.
under=$(cat <<'EOF'
- Run the migration first.

      sql> SELECT * FROM reports; -- thanks @pugant for the query
EOF
)
out="$(printf '%s\n' "$under" | "$SANITIZER")"
if [ "$out" != "$under" ]; then
  fail "rewrote a real indented code block under a bullet:
$out"
else
  ok "indented code block under a bullet passes through byte-identical"
fi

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

# --- 5a. tilde fences too -----------------------------------------------------
tildes='before
~~~
Thanks @someone for the report
~~~
after @Tsury'
out="$(san "$tildes")"
if [ "$out" = 'before
~~~
Thanks @someone for the report
~~~
after `@Tsury`' ]; then
  ok "tilde fence treated as code, prose after it still scrubbed"
else
  fail "tilde fence mishandled:
$out"
fi

# --- 5b. a pipe line that is not a table does not start a block ---------------
# Splitting on "|" unconditionally ended the block one line early, which hid the
# unmatched opener above from the handle below: the inserted backticks paired
# with that opener and the handle came out in prose again. A "|" line is only a
# block start when GFM parses it as a table row.
lazy=$(cat <<'EOF'
text with an unmatched ` backtick
| and @pugant here
EOF
)
out="$(printf '%s\n' "$lazy" | "$SANITIZER")"
if [ -n "$(printf '%s\n' "$out" | bare_handles)" ]; then
  fail "handle on a non-table pipe line still pings:
$out"
else
  ok "non-table pipe line keeps the handle out of prose"
fi
check_render "non-table pipe line" "$lazy" "$out"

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
if printf '%s\n' "$out" | grep -qF 'Thanks `@wangbinyq` and `@Tsury` for the'; then
  ok "handles across a wrapped changelog line are both neutralised"
else
  fail "handle on a continuation line missed:
$out"
fi
check_render "PR #49 excerpt" "$fixture" "$out"

# --- 12. a body that is not valid UTF-8 still gets scrubbed -------------------
# The body is assembled from upstream text fetched over the network, so a stray
# non-UTF-8 byte is upstream's, not ours. It has to cost a pair of backticks at
# worst: a UnicodeDecodeError here aborts the whole bump under set -e, and a
# red schedule every day until someone fixes a changelog they do not own is a
# worse failure than a literal byte in a PR body.
tmp="$(mktemp)"
trap 'rm -f "$tmp" "$tmp.out"' EXIT

printf 'no handles here\nbad \xff byte\n' > "$tmp"
if "$SANITIZER" < "$tmp" > "$tmp.out" 2>/dev/null && cmp -s "$tmp" "$tmp.out"; then
  ok "non-UTF-8 byte round-trips byte-identical"
else
  fail "sanitizer died on, or mangled, a non-UTF-8 byte"
fi

printf 'Thanks @pugant for it\nbad \xff byte\n' > "$tmp"
if "$SANITIZER" < "$tmp" > "$tmp.out" 2>/dev/null && grep -qF 'Thanks `@pugant`' "$tmp.out"; then
  ok "handle scrubbed in a body that is not valid UTF-8"
else
  fail "sanitizer died on a non-UTF-8 byte sitting next to a handle"
fi

# --- 11. the wiring: bump-image.sh must run the body through it --------------
# The sanitizer only helps if the body actually passes through it. This is the
# one assertion that covers the call site rather than the tool. Comment lines
# are stripped first: a call commented out is not a call, and the prose above it
# mentions both the tool and BODY_FILE.
code="$(grep -vE '^[[:space:]]*#' scripts/bump-image.sh)"
if ! printf '%s\n' "$code" | grep -qE 'no-mentions.*<.*BODY_FILE'; then
  fail "scripts/bump-image.sh never feeds BODY_FILE to ${SANITIZER} (a comment, or a call that reads something else, is not a call)"
else
  ok "bump-image.sh pipes the PR body through the sanitizer"
fi

# The call has to resolve from wherever the script is invoked, not from a
# directory it happens to assume.
if printf '%s\n' "$code" | grep -q 'BASH_SOURCE\[0\]%/\*'; then
  fail "bump-image.sh locates the sanitizer with an unguarded \${BASH_SOURCE[0]%/*}"
else
  ok "bump-image.sh locates the sanitizer by resolved directory"
fi

# A zero exit with empty or truncated stdout would swap a good body for a blank
# one, and the PR would open green saying nothing. set -e cannot see that.
if printf '%s\n' "$code" | grep -qF '[ ! -s "${BODY_FILE}.sanitized" ]'; then
  ok "bump-image.sh refuses an empty sanitizer output before replacing the body"
else
  fail "bump-image.sh replaces the body without checking the sanitizer wrote anything"
fi

if [ "$status" -eq 0 ]; then
  echo "all checks passed"
else
  echo "FAILURES ABOVE"
fi
exit "$status"
