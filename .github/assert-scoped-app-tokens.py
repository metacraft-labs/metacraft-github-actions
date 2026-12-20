#!/usr/bin/env python3
"""Every GitHub App installation token this repository mints, or shows its
callers how to mint, names the permissions it needs.

`actions/create-github-app-token` given only `app-id`, `private-key` and
`owner` returns a token that carries EVERY permission the App was granted, on
EVERY repository its installation covers, and the step and every later step of
the job can use it. A mint must therefore name at least one `permission-*`
input with a value; the token then carries only those permissions. It should
also name `repositories` when the set of repositories is static. Naming
`repositories` alone is not enough: the token would still carry every
permission of the App on those repositories.

Scanned, below ROOT: every `*.yml` / `*.yaml` file (workflows, `action.yml`
manifests, example workflows) and the fenced code blocks of every Markdown
file, since callers copy the README examples. `issues/` is skipped: those
files record problems, they are not examples to copy.

Usage: assert-scoped-app-tokens.py [ROOT]   (ROOT defaults to the repository)
Exits 0 when every mint is scoped, 1 when one is not (each is listed), and 2
when ROOT is not a directory.
"""

import os
import pathlib
import re
import sys

MINT = re.compile(r"actions/create-github-app-token@")
USES = re.compile(r"^(?P<indent>[ ]*)(?P<dash>-[ ]+)?uses:[ ]*[\"']?(?P<ref>[^\"'\s#]+)")
KEY = re.compile(r"^(?P<indent>[ ]*)(?:-[ ]+)?(?P<key>[A-Za-z0-9_-]+):(?P<value>.*)$")
FENCE = re.compile(r"^[ ]*(```|~~~)")
SKIP_DIRS = {".git", "node_modules", "issues"}


def indent_of(line):
    return len(line) - len(line.lstrip(" "))


def key_column(line):
    """The column of the key on line, past a leading `- `."""
    stripped = line.lstrip(" ")
    if stripped.startswith("- "):
        return indent_of(line) + 1 + len(stripped[1:]) - len(stripped[1:].lstrip(" "))
    return indent_of(line)


def is_content(line):
    stripped = line.strip()
    return bool(stripped) and not stripped.startswith("#")


def scalar(value):
    """The value of a one-line YAML scalar, without its comment or quotes."""
    value = value.strip()
    if value[:1] in ("'", '"'):
        quote = value[0]
        end = value.find(quote, 1)
        return value[1:end] if end > 0 else value[1:]
    return re.sub(r"\s+#.*$", "", value).strip()


def step_inputs(lines, at):
    """The `with:` inputs of the step whose `uses:` is lines[at]."""
    match = USES.match(lines[at])
    if match.group("dash"):
        column = len(match.group("indent")) + len(match.group("dash"))
        start = at
    else:
        column = len(match.group("indent"))
        start = at
        # Walk up to the `- ` that opens this step: `with:` may precede `uses:`.
        for back in range(at - 1, -1, -1):
            line = lines[back]
            if not is_content(line):
                continue
            if indent_of(line) < column:
                if line.lstrip(" ").startswith("- ") and indent_of(line) + 2 <= column:
                    start = back
                break
            start = back
    end = at + 1
    while end < len(lines) and (not is_content(lines[end]) or indent_of(lines[end]) >= column):
        end += 1
    inputs = {}
    index = start
    while index < end:
        key = KEY.match(lines[index])
        if key and key_column(lines[index]) == column and key.group("key") == "with":
            index += 1
            while index < end and (not is_content(lines[index]) or indent_of(lines[index]) > column):
                entry = KEY.match(lines[index])
                if entry and is_content(lines[index]):
                    inputs[entry.group("key")] = scalar(entry.group("value"))
                index += 1
            continue
        index += 1
    return inputs


def mint_findings(lines, where):
    """(line number, message) for each unscoped mint in lines."""
    found = []
    for at, line in enumerate(lines):
        match = USES.match(line)
        if not match or not MINT.search(match.group("ref")):
            continue
        inputs = step_inputs(lines, at)
        permissions = sorted(k for k, v in inputs.items() if k.startswith("permission-") and v)
        if permissions:
            continue
        what = "repositories but no permission-* input" if inputs.get("repositories") else \
            "no permission-* input and no repositories"
        found.append((where(at), f"{match.group('ref')} with {what}:"
                      " the token carries every permission the App holds"))
    return found


def markdown_blocks(lines):
    """(first line index, block lines) for each fenced code block."""
    blocks, inside, opener, start = [], False, "", 0
    for at, line in enumerate(lines):
        fence = FENCE.match(line)
        if not inside and fence:
            inside, opener, start = True, fence.group(1), at + 1
        elif inside and fence and fence.group(1) == opener:
            blocks.append((start, lines[start:at]))
            inside = False
    return blocks


def scan(root):
    findings = []
    for directory, subdirectories, files in os.walk(root):
        subdirectories[:] = sorted(d for d in subdirectories if d not in SKIP_DIRS)
        for name in sorted(files):
            path = pathlib.Path(directory, name)
            relative = path.relative_to(root).as_posix()
            if name.endswith((".yml", ".yaml")):
                lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
                for number, message in mint_findings(lines, lambda at: at + 1):
                    findings.append(f"{relative}:{number}: {message}")
            elif name.endswith(".md"):
                lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
                for start, block in markdown_blocks(lines):
                    for number, message in mint_findings(block, lambda at, s=start: s + at + 1):
                        findings.append(f"{relative}:{number}: {message}")
    return findings


def main(argv):
    root = pathlib.Path(argv[1] if len(argv) > 1 else pathlib.Path(__file__).resolve().parent.parent)
    if not root.is_dir():
        print(f"assert-scoped-app-tokens: {root} is not a directory", file=sys.stderr)
        return 2
    findings = scan(root)
    for finding in findings:
        print(f"FAIL {finding}")
    if findings:
        print(f"assert-scoped-app-tokens: {len(findings)} App token mint(s) name no permission."
              " Add the permission-* inputs the job uses (permission-contents: read for a"
              " checkout or a fetch) and, when the set is static, repositories.", file=sys.stderr)
        return 1
    print("assert-scoped-app-tokens: every App token mint names its permissions.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
