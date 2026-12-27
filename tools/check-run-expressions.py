#!/usr/bin/env python3
"""No caller-controlled `${{ }}` expression in an action's script bodies.

The runner expands `${{ ... }}` in a `run:` body (and in actions/github-script's
`script:`) by pasting the value into the script text before the shell or Node
reads it. An action's inputs are the caller's, so `case "${{ inputs.x }}"`
runs whatever the caller's value says: a quote in it ends the string. The
value has to reach the script through `env:` and be read as a variable.

This check reads every action.yml and action.yaml in the repository and
refuses an expression in a `run:` or `script:` body unless it names only one
of the runner's own values, which no caller sets:

    github.action_path  github.workspace  runner.os  runner.arch  runner.temp

Usage: check-run-expressions.py [--root DIR] [FILE...]
Exit 0 when every body is clean, 1 otherwise.
"""

import argparse
import pathlib
import re
import subprocess
import sys

ALLOWED = {"github.action_path", "github.workspace", "runner.os", "runner.arch", "runner.temp"}
BODY = re.compile(r"^(\s*)(?:-\s+)?(run|script):\s*(.*)$")
EXPR = re.compile(r"\$\{\{(.*?)\}\}")


def default_files(root):
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, check=True)
    return sorted(p for p in out.stdout.decode().split("\0") if pathlib.PurePosixPath(p).name in ("action.yml", "action.yaml"))


def bodies(text):
    """(line number, line) of every line of a `run:` or `script:` value."""
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        m = BODY.match(lines[i])
        if not m:
            i += 1
            continue
        indent, value = len(m.group(1)), m.group(3)
        yield i + 1, value
        i += 1
        if value.strip() in ("|", ">", "|-", ">-", "|+", ">+"):
            while i < len(lines) and (lines[i].strip() == "" or len(lines[i]) - len(lines[i].lstrip()) > indent):
                yield i + 1, lines[i]
                i += 1


def problems(rel, text):
    found = []
    for no, line in bodies(text):
        for expr in EXPR.findall(line):
            if expr.strip() not in ALLOWED:
                found.append(f"{rel}:{no}: `${{{{{expr}}}}}` is pasted into the script; pass it through env: and read the variable")
    return found


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--root", default=pathlib.Path(__file__).resolve().parent.parent, type=pathlib.Path)
    ap.add_argument("files", nargs="*")
    args = ap.parse_args(argv)
    files = args.files or default_files(args.root)
    errors = [e for rel in files for e in problems(rel, (args.root / rel).read_text(encoding="utf-8"))]
    for e in errors:
        print(f"::error::{e}")
    if errors:
        print(f"check-run-expressions: {len(errors)} caller-controlled expression(s) in script bodies")
        return 1
    print(f"check-run-expressions: {len(files)} action file(s), no caller-controlled expression in a script body")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
