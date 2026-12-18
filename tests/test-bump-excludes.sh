#!/usr/bin/env bash
# Prove scripts/bump-image.sh's shared exclude parser/patch helper targets
# profiles."qwen3.8-flash-next".exclude, not a later list default such as extraRunArgs.
#
# Run from the repo root: ./tests/test-bump-excludes.sh
set -euo pipefail
cd "$(dirname "$0")/.."
export PYTHONDONTWRITEBYTECODE=1

python3 - <<'PY'
import re
import shutil
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path("scripts").resolve()))
from bump_excludes import patch_text, read_patterns


def split_qwen3_exclude(text):
    start = text.index("profiles = {")
    qwen3 = text.index('"qwen3.8-flash-next" = {', start)
    qwen4 = text.find('"qwen4-35b-a3b-ht4" = {', qwen3)
    search_end = qwen4 if qwen4 != -1 else len(text)
    section = text[qwen3:search_end]
    opening = re.search(r'^\s*exclude\s*=\s*\[', section, re.M)
    assert opening is not None, 'fixture lost profiles."qwen3.8-flash-next".exclude'
    opening_at = qwen3 + opening.end() - 1
    closing = re.search(
        r'\s*\]\s*(?:/\*.*?\*/\s*)?;', text[opening_at:search_end], re.S
    )
    assert closing is not None, 'fixture lost profiles."qwen3.8-flash-next".exclude close'
    closing_at = opening_at + closing.end()
    return text[:opening_at], text[opening_at:closing_at], text[closing_at:]


def expected_qwen3_patterns(text):
    # Deliberately independent of the production regex: locate the
    # qwen3.8-flash-next profile block by its literal markers and read the
    # exclude list inside it.
    _, block, _ = split_qwen3_exclude(text)
    return re.findall(r'"([^"]*)"', block)


def extra_run_args(text):
    match = re.search(
        r"extraRunArgs\s*=\s*lib\.mkOption\s*\{.*?^\s*default\s*=\s*\[.*?\];",
        text,
        re.S | re.M,
    )
    assert match is not None, "fixture lost extraRunArgs"
    return match.group(0)


def check(label, condition, detail=""):
    if not condition:
        raise SystemExit(f"FAIL: {label}: {detail}")
    print(f"ok: {label}")


with tempfile.TemporaryDirectory() as td:
    module = Path(td) / "module.nix"
    shutil.copyfile("nixos/module.nix", module)
    original = module.read_text(encoding="utf-8")
    expected = expected_qwen3_patterns(original)

    actual = read_patterns(original)
    check(
        "read parses the real qwen3.8-flash-next profile patterns",
        actual == expected,
        f"got {actual!r}, expected {expected!r}",
    )

    before_prefix, _, before_suffix = split_qwen3_exclude(original)
    original_extra = extra_run_args(original)

    new_patterns = ["fixture-new-a*", "fixture-new-b*"]
    patched = patch_text(original, new_patterns)
    module.write_text(patched, encoding="utf-8")
    patched = module.read_text(encoding="utf-8")
    after_prefix, _, after_suffix = split_qwen3_exclude(patched)
    check(
        "patch writes new patterns and read returns them",
        read_patterns(patched) == new_patterns,
        repr(read_patterns(patched)),
    )
    check(
        "patch changes only the qwen3.8-flash-next exclude list",
        before_prefix == after_prefix and before_suffix == after_suffix,
        "text outside the qwen3.8-flash-next exclude list changed",
    )
    check(
        "patch leaves extraRunArgs default untouched",
        extra_run_args(patched) == original_extra,
        "extraRunArgs changed",
    )

    dropped = patch_text(patched, [new_patterns[0]])
    module.write_text(dropped, encoding="utf-8")
    dropped = module.read_text(encoding="utf-8")
    drop_prefix, _, drop_suffix = split_qwen3_exclude(dropped)
    check(
        "patch can drop a stale pattern",
        read_patterns(dropped) == [new_patterns[0]],
        repr(read_patterns(dropped)),
    )
    check(
        "drop-only patch changes only the qwen3.8-flash-next exclude list",
        before_prefix == drop_prefix and before_suffix == drop_suffix,
        "text outside the qwen3.8-flash-next exclude list changed",
    )

    cleared = patch_text(dropped, [])
    module.write_text(cleared, encoding="utf-8")
    cleared = module.read_text(encoding="utf-8")
    clear_prefix, _, clear_suffix = split_qwen3_exclude(cleared)
    check(
        "patch can clear the list to [ ] and read it back",
        read_patterns(cleared) == [],
        repr(read_patterns(cleared)),
    )
    check(
        "clear patch changes only the qwen3.8-flash-next exclude list",
        before_prefix == clear_prefix and before_suffix == clear_suffix,
        "text outside the qwen3.8-flash-next exclude list changed",
    )
    check(
        "clear patch leaves extraRunArgs default untouched",
        extra_run_args(cleared) == original_extra,
        "extraRunArgs changed",
    )

    special_patterns = [
        'fixture-"quote"*',
        'fixture-\\slash*',
        'fixture-${HOME}*',
        'fixture-\nnewline\t*',
    ]
    special = patch_text(original, special_patterns)
    special_prefix, special_block, special_suffix = split_qwen3_exclude(special)
    check(
        "patch escapes qwen3 pattern metacharacters",
        all(
            needle in special_block
            for needle in ('\\"quote\\"', '\\\\slash', '\\${HOME}', '\\nnewline\\t')
        ),
        repr(special_block),
    )
    check(
        "read decodes escaped qwen3 patterns",
        read_patterns(special) == special_patterns,
        repr(read_patterns(special)),
    )
    check(
        "special-character patch changes only the qwen3.8-flash-next exclude list",
        before_prefix == special_prefix and before_suffix == special_suffix,
        "text outside the qwen3.8-flash-next exclude list changed",
    )

    reformatted, count = re.subn(
        r'(?m)^(\s*)\];(\n\s*modelsDirSuffix = "";)',
        r'\1] /* qwen3.8-flash-next close */;\2',
        original,
        count=1,
    )
    check(
        "fixture has a reformatted qwen3.8-flash-next closing delimiter",
        count == 1 and '"qwen4-35b-a3b-ht4" = {' in reformatted,
        "could not reformat qwen3.8-flash-next closing delimiter in fixture",
    )
    reformatted_before_prefix, _, reformatted_before_suffix = split_qwen3_exclude(reformatted)
    reformatted_patched = patch_text(reformatted, new_patterns)
    reformatted_after_prefix, _, reformatted_after_suffix = split_qwen3_exclude(reformatted_patched)
    check(
        "reformatted qwen3.8-flash-next close does not make patch span qwen4-35b-a3b-ht4",
        reformatted_before_prefix == reformatted_after_prefix
        and reformatted_before_suffix == reformatted_after_suffix
        and read_patterns(reformatted_patched) == new_patterns
        and 'modelsDirSuffix = "-qwen4-35b-a3b-ht4";' in reformatted_after_suffix,
        "text outside profiles.\"qwen3.8-flash-next\".exclude changed or qwen4-35b-a3b-ht4 was touched",
    )

    unclosed = original.replace(
        '      ];\n      modelsDirSuffix = "";',
        '      /* missing close */\n      modelsDirSuffix = "";',
        1,
    )
    check("fixture has an unclosed qwen3.8-flash-next exclude list", unclosed != original)
    try:
        patch_text(unclosed, ["fixture-unclosed*"])
    except ValueError:
        print("ok: unclosed qwen3.8-flash-next exclude anchor raises rather than spanning qwen4-35b-a3b-ht4")
    else:
        raise SystemExit("FAIL: patch_text accepted an unclosed qwen3.8-flash-next exclude anchor")

    try:
        read_patterns('profiles = { "qwen3.8-flash-next" = { repo = "x"; }; };')
    except ValueError:
        print("ok: missing qwen3.8-flash-next exclude anchor raises instead of silently returning []")
    else:
        raise SystemExit("FAIL: read_patterns silently accepted a missing anchor")

script = Path("scripts/bump-image.sh").read_text(encoding="utf-8")
check(
    "bump script reads exclusions through the shared helper",
    "from bump_excludes import read_patterns" in script,
    "bump-image.sh no longer imports read_patterns",
)
check(
    "bump script patches exclusions through the shared helper",
    "from bump_excludes import patch_text, read_patterns" in script,
    "bump-image.sh no longer imports patch_text",
)
check(
    "bump script no longer regexes the old options.exclude default",
    "re.search(r'options\\.exclude" not in script,
    "old options.exclude regex still present in bump-image.sh",
)
PY
