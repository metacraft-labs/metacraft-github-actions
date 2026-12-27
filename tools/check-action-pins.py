#!/usr/bin/env python3
"""Every action that is not in this repository runs at a commit, not a ref.

A tag or a branch is a pointer its owner can move: `actions/checkout@v5` runs
whatever v5 names on the day the job starts, so whoever can push that tag can
run code in every job that uses it, with that job's token and on that job's
runner. A full commit cannot move. So every `uses:` that is not a path in this
repository (`./...`) must read

    uses: <owner>/<repo>[/<path>]@<40 lowercase hex>  # v<major>[.<minor>[.<patch>]]

This organisation's own actions (`metacraft-labs/...`) are held to the commit
too: a branch of another repository here (`devops-modules@dev`) is moved by
that repository's writers, not this one's. They publish no tags, so they need
no label. In Markdown, an organisation action may name a placeholder
(`@<sha>`): a copy of it cannot run until the reader writes a commit there.

The comment names the upstream tag the commit was taken from, so a reader, and
Dependabot, can tell what the commit is; it must be the full tag name the
upstream publishes (v5.1.0, or v22 where the upstream tags only majors). A
`docker://` image must name a digest (`@sha256:<64 hex>`).

What is scanned: the workflows under .github/workflows, every action.yml and
action.yaml (under a test directory too: a workflow can run one by path), the
replay example (replay/example-workflow.yml, which consumers copy), and the
fenced YAML blocks of the Markdown files, which consumers copy too. Other test
files are not scanned: their fixtures hold refused forms on purpose.

The scan is line based, so a `uses:` it cannot read in one line is refused
rather than skipped: a `uses` key whose value is on a later line, a quoted
`"uses":` key, or one inside a flow mapping (`- {name: x, uses: ...}`).
Write it as `uses: <ref>` on one line.

With --remote the check also resolves each label with `git ls-remote` and
refuses a commit the tag does not name (an annotated tag is peeled). That needs
the network, so it is a separate mode: tools/lint.sh runs the offline check,
the test workflow runs both.

Usage: check-action-pins.py [--root DIR] [--remote] [FILE...]
Exit 0 when every use is pinned, 1 otherwise, 2 on a usage error.
"""

import argparse
import pathlib
import re
import subprocess
import sys

LOCAL = re.compile(r"^\./")
ORG = re.compile(r"^metacraft-labs/")
ORG_PINNED = re.compile(r"^metacraft-labs/[A-Za-z0-9_.-]+(?:/[^@]*)?@[0-9a-f]{40}$")
PLACEHOLDER = re.compile(r"^metacraft-labs/[A-Za-z0-9_.-]+(?:/[^@]*)?@<[a-z-]+>$")
# Any `uses` key: at the start of a line (after `- `), or in a flow mapping,
# quoted or not. A line that has one and is not USES is refused.
USES_KEY = re.compile(r"""(^\s*(?:-\s+)?|[{,]\s*)["']?uses["']?\s*:""")
USES = re.compile(r"""^(\s*(?:-\s+)?)uses:\s*(["']?)([^\s"'#]+)\2\s*(#.*)?$""")
PINNED = re.compile(r"^(?P<repo>[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)(?:/[^@]*)?@(?P<sha>[0-9a-f]{40})$")
LABEL = re.compile(r"^#\s*(?P<tag>v[0-9]+(?:\.[0-9]+){0,2})\s*$")
DOCKER = re.compile(r"^docker://[^@\s]+@sha256:[0-9a-f]{64}$")
FENCE = re.compile(r"^\s*```+\s*([A-Za-z0-9_-]*)")


def tracked(root):
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], capture_output=True, check=True)
    return [p for p in out.stdout.decode().split("\0") if p]


def default_files(root):
    picked = []
    for p in tracked(root):
        name = pathlib.PurePosixPath(p)
        if name.name not in ("action.yml", "action.yaml") and re.search(
            r"(^|/)tests?/|(^|/)testdata/|(^|/)test[-_][^/]*$|[-_]test(\.[a-z]+|-[^/]*)$", p
        ):
            continue
        if (
            (p.startswith(".github/workflows/") and name.suffix in (".yml", ".yaml"))
            or name.name in ("action.yml", "action.yaml")
            or p == "replay/example-workflow.yml"
            or name.suffix == ".md"
        ):
            picked.append(p)
    return sorted(picked)


def uses_lines(path, text):
    """(line number, line) of every line with a `uses` key a runner would read.

    The line may not be in the one-line shape USES reads; problem() refuses it then.
    """
    lines = text.split("\n")

    def keyed(l):
        return not l.lstrip().startswith("#") and USES_KEY.search(l)

    if not path.endswith(".md"):
        return [(i + 1, l) for i, l in enumerate(lines) if keyed(l)]
    found, fence = [], None
    for i, l in enumerate(lines):
        m = FENCE.match(l)
        if m:
            fence = None if fence is not None else m.group(1).lower()
            continue
        if fence in ("yaml", "yml") and keyed(l):
            found.append((i + 1, l))
    return found


def problem(line, markdown=False):
    """Why this `uses:` line is not pinned, or None; also the (repo, sha, tag) to verify."""
    m = USES.match(line)
    if not m:
        return (
            f"{line.strip()}: a `uses` this check cannot read; write it on one line as `uses: <ref>`",
            None,
        )
    ref, comment = m.group(3), (m.group(4) or "").strip()
    if LOCAL.match(ref):
        return None, None
    if ORG.match(ref):
        if ORG_PINNED.match(ref) or (markdown and PLACEHOLDER.match(ref)):
            return None, None
        at = ref.rsplit("@", 1)[1] if "@" in ref else ""
        return (
            f"{ref}: "
            + (f"@{at} is not a full commit" if at else "names no ref at all")
            + "; an organisation action runs at a 40-hex commit too (its branches move)",
            None,
        )
    if ref.startswith("docker://"):
        return (None if DOCKER.match(ref) else f"{ref}: a docker image must name a digest (@sha256:...)"), None
    if "@" not in ref:
        return f"{ref}: names no ref at all", None
    pinned = PINNED.match(ref)
    if not pinned:
        at = ref.rsplit("@", 1)[1]
        if re.fullmatch(r"[0-9a-fA-F]{7,39}", at):
            why = "an abbreviated commit, which can become ambiguous"
        elif re.fullmatch(r"[0-9a-fA-F]{40}", at):
            why = "a commit in upper case"
        else:
            why = "a tag or branch, which its owner can move"
        return f"{ref}: @{at} is {why}; pin the full 40-hex commit", None
    label = LABEL.match(comment)
    if not label:
        return (
            f"{ref}: the commit carries no `# vX.Y.Z` label naming the tag it was taken from"
            + (f" (comment: {comment})" if comment else ""),
            None,
        )
    return None, (pinned.group("repo"), pinned.group("sha"), label.group("tag"))


def peeled(repo, tag, cache):
    key = (repo, tag)
    if key not in cache:
        res = subprocess.run(
            ["git", "ls-remote", f"https://github.com/{repo}", f"refs/tags/{tag}", f"refs/tags/{tag}^{{}}"],
            capture_output=True,
            text=True,
            check=False,
        )
        refs = dict(reversed(l.split("\t", 1)) for l in res.stdout.splitlines() if "\t" in l)
        cache[key] = refs.get(f"refs/tags/{tag}^{{}}") or refs.get(f"refs/tags/{tag}") or (
            "" if res.returncode == 0 else None
        )
    return cache[key]


def check(root, files, remote=False):
    errors, pins, cache = [], 0, {}
    for rel in files:
        text = (root / rel).read_text(encoding="utf-8")
        for no, line in uses_lines(rel, text):
            why, verify = problem(line, markdown=rel.endswith(".md"))
            if why:
                errors.append(f"{rel}:{no}: {why}")
                continue
            if verify is None:
                continue
            pins += 1
            if remote:
                repo, sha, tag = verify
                got = peeled(repo, tag, cache)
                if got is None:
                    errors.append(f"{rel}:{no}: cannot reach https://github.com/{repo} to resolve {tag}")
                elif got == "":
                    errors.append(f"{rel}:{no}: {repo} publishes no tag {tag}")
                elif got != sha:
                    errors.append(f"{rel}:{no}: {repo} tag {tag} is {got}, not {sha}")
    return pins, errors


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--root", default=pathlib.Path(__file__).resolve().parent.parent, type=pathlib.Path)
    ap.add_argument("--remote", action="store_true", help="also resolve each label with git ls-remote")
    ap.add_argument("files", nargs="*")
    args = ap.parse_args(argv)
    files = args.files or default_files(args.root)
    if not files:
        print("check-action-pins: nothing to scan", file=sys.stderr)
        return 2
    pins, errors = check(args.root, files, args.remote)
    for e in errors:
        print(f"::error::{e}")
    if errors:
        print(f"check-action-pins: {len(errors)} unpinned or mislabelled action use(s) in {len(files)} file(s)")
        return 1
    how = ", each label resolved upstream" if args.remote else ""
    print(
        f"check-action-pins: {pins} third-party use(s) in {len(files)} file(s), every one at a labelled commit{how};"
        " every organisation action at a commit"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
