#!/usr/bin/env python3
"""Read and patch the tracked qwen3.8-flash-next download exclude list in nixos/module.nix.

scripts/bump-image.sh tracks the qwen3.8-flash-next weights repo. The curated
denylist lives in that model profile literal, not in options.exclude's default
expression, so the parser and patcher must anchor on
profiles."qwen3.8-flash-next" explicitly and never touch unrelated list defaults
such as extraRunArgs.
"""

import re

# A Nix double-quoted string literal; the writer below emits only standard
# escapes plus `\${` for literal interpolation sequences.
_NIX_STRING_RE = re.compile(r'"((?:[^"\\]|\\.)*)"')
_NIX_UNESCAPE = {
    "\\": "\\",
    '"': '"',
    "$": "$",
    "n": "\n",
    "r": "\r",
    "t": "\t",
}

# `exclude = [ ... ];` is either multiline or the inline `[ ];` our patch writer
# emits when the list is cleared. Anchor at the start of the line so a comment
# or another string mentioning "exclude" cannot be mistaken for the option.
# Bound every span at the next quoted profile marker so a reformatted
# qwen3.8-flash-next closing delimiter can never make the match run into
# qwen4-35b-a3b-ht4.
_CLOSE = r"\s*\]\s*(?:/\*.*?\*/\s*)?;"
_Q3 = r'^\s*"qwen3\.8-flash-next"\s*=\s*\{'
_GUARD = r'(?:(?!^\s*"[^"]+"\s*=\s*\{).)*?'
READ_RE = re.compile(
    r"profiles\s*=\s*\{.*?" + _Q3 + _GUARD + r"^\s*exclude\s*=\s*\[(" + _GUARD + r")" + _CLOSE,
    re.S | re.M,
)
PATCH_RE = re.compile(
    r"(profiles\s*=\s*\{.*?" + _Q3 + _GUARD + r"^\s*exclude\s*=\s*)" + r"(\[" + _GUARD + _CLOSE + r")",
    re.S | re.M,
)


def _nix_quote(pattern):
    '''Encode one pattern as a Nix double-quoted string literal.'''
    escaped = pattern.replace("\\", "\\\\").replace('"', '\\"')
    escaped = escaped.replace("${", "\\${")
    escaped = escaped.replace("\n", "\\n").replace("\r", "\\r").replace("\t", "\\t")
    return f'"{escaped}"'


def _nix_unescape(raw):
    out = []
    i = 0
    while i < len(raw):
        ch = raw[i]
        if ch != "\\":
            out.append(ch)
            i += 1
            continue
        if i + 1 >= len(raw):
            raise ValueError("trailing backslash in exclude pattern")
        esc = raw[i + 1]
        if esc not in _NIX_UNESCAPE:
            raise ValueError(f"unsupported Nix string escape \\{esc} in exclude pattern")
        out.append(_NIX_UNESCAPE[esc])
        i += 2
    return "".join(out)


def read_patterns(text):
    """Return the string patterns from profiles."qwen3.8-flash-next".exclude."""
    match = READ_RE.search(text)
    if match is None:
        raise ValueError("no profiles.\"qwen3.8-flash-next\" exclude list found")
    return [_nix_unescape(m.group(1)) for m in _NIX_STRING_RE.finditer(match.group(1))]


def patch_text(text, patterns):
    """Return text with profiles."qwen3.8-flash-next".exclude replaced by patterns."""
    match = PATCH_RE.search(text)
    if match is None:
        raise ValueError("no profiles.\"qwen3.8-flash-next\" exclude list found to patch")
    prefix = match.group(1)
    exclude_pos = prefix.rfind("exclude")
    indent = prefix[prefix.rfind("\n", 0, exclude_pos) + 1:exclude_pos]
    if patterns:
        inner = "[\n" + "".join(f"{indent}  {_nix_quote(p)}\n" for p in patterns) + f"{indent}];"
    else:
        inner = "[ ];"
    return text[:match.start(2)] + inner + text[match.end(2):]
