#!/usr/bin/env python3
"""Refuse a Nixpkgs that no lock names.

`nix shell nixpkgs#tool`, `nix build nixpkgs#tool` and their kin resolve
`nixpkgs` through the flake registry: whatever the host's registry, or the
global one fetched from the network, says it is today. A fallback written that
way builds a different package on every host and every week, and the packages
it builds here receive credentials (attic-client the cache token, awscli2 the
S3 keys). Every such fallback in this repository builds from the fleet's locked
Nixpkgs instead, `fleet.nixpkgs` of pins/nix.json
(github:NixOS/nixpkgs/<commit>?narHash=<hash>), read with
`setup-nix/pinned-nix.sh nixpkgs`.

This check scans the repository's scripts, workflows, actions and Nix files
and refuses, outside comments:

  - a registry installable: `nixpkgs#attr`, `flake:nixpkgs`;
  - the channel lookups: `<nixpkgs>`, `-I nixpkgs=`, `nix-shell -p`,
    `nix-env -i`;
  - a github:NixOS/nixpkgs reference to a branch, or to nothing;
  - a shell default of the registry name, `${VAR:-nixpkgs}`.

Test files, documentation and JSON are not scanned: the tests hold these
strings as the inputs their refusals are checked against, and pins/*.json is
validated by tools/check-pins.py.

Usage: tools/check-locked-nixpkgs.py [--root DIR] [FILE...]
With no FILE, scans every file git tracks under DIR (default: the repository
this script is in). Exit status 0 when nothing is refused, 1 otherwise.
"""

import argparse
import pathlib
import re
import subprocess
import sys

HERE = pathlib.Path(__file__).resolve().parent

SCANNED = re.compile(r"\.(sh|bash|ya?ml|py|cjs|mjs|js|ps1|nix|nim)$|(^|/)(Justfile|\.envrc)$")
# Tests hold the refused strings as fixtures, docs explain them, and this file
# spells them out to match them.
UNSCANNED = re.compile(
    r"(^|/)tests?/|(^|/)testdata/|(^|/)test[-_][^/]*$|[-_]test\.[a-z]+$|[-_]test-[^/]*$|\.md$"
    r"|^tools/check-locked-nixpkgs\.py$")

PATTERNS = (
    (re.compile(r"(?<![A-Za-z0-9_$.:/{}\-])nixpkgs#"),
      "a registry installable (nixpkgs#...): build from the locked Nixpkgs"
      " (setup-nix/pinned-nix.sh nixpkgs) instead"),
    (re.compile(r"\bflake:nixpkgs\b"), "the registry's nixpkgs (flake:nixpkgs)"),
    (re.compile(r"<nixpkgs>"), "the NIX_PATH channel <nixpkgs>"),
    (re.compile(r"-I\s*nixpkgs="), "a NIX_PATH entry for nixpkgs (-I nixpkgs=)"),
    (re.compile(r"\bnix-shell\s+(-\S+\s+)*-p\b"), "nix-shell -p, which takes <nixpkgs> from NIX_PATH"),
    (re.compile(r"\bnix-env\s+(-\S+\s+)*-i"), "nix-env -i, which takes nixpkgs from the channel"),
    (re.compile(r"github:NixOS/nixpkgs(?=[\"'#\s]|$|/(nixos|nixpkgs|release|master|staging)\b)"),
      "a github:NixOS/nixpkgs reference without a commit and narHash"),
    (re.compile(r":-nixpkgs\}"), "a shell default of the registry's nixpkgs"),
)


def comment(line, path):
    stripped = line.lstrip()
    if path.endswith((".cjs", ".mjs", ".js", ".nim")) and stripped.startswith("//"):
        return True
    return stripped.startswith("#")


def problems_in(path, text):
    out = []
    for number, line in enumerate(text.splitlines(), 1):
        if comment(line, path):
            continue
        for pattern, why in PATTERNS:
            if pattern.search(line):
                out.append(f"{path}:{number}: {why}: {line.strip()}")
    return out


def tracked(root):
    res = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, check=True)
    return [p for p in res.stdout.decode().split("\0") if p]


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", default=str(HERE.parent))
    parser.add_argument("files", nargs="*")
    args = parser.parse_args(argv)
    root = pathlib.Path(args.root)
    explicit = bool(args.files)
    files = args.files or [p for p in tracked(root) if SCANNED.search(p) and not UNSCANNED.search(p)]
    if not explicit and not files:
        print("check-locked-nixpkgs: found no file to scan; the scan is broken", file=sys.stderr)
        return 1
    found = []
    for rel in files:
        try:
            text = (root / rel).read_text(errors="replace")
        except OSError as err:
            found.append(f"{rel}: cannot be read: {err}")
            continue
        found += problems_in(rel, text)
    for line in found:
        print(f"::error::{line}")
    if found:
        print(f"check-locked-nixpkgs: {len(found)} unlocked Nixpkgs reference(s) in {len(files)} file(s)",
              file=sys.stderr)
        return 1
    print(f"check-locked-nixpkgs: {len(files)} file(s), every Nixpkgs is the locked one")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
