#!/usr/bin/env python3
"""The check-app-key-flow action: tools/check-app-key-flow.py over a checkout,
as a CI step, in one of two modes.

  warn    annotate every finding as a warning and exit 0, whatever happens:
          findings, a file that cannot be read, a checker that cannot run
          (no PyYAML, say). A repository reports here before it migrates.
  refuse  annotate every finding as an error and exit 1 on any finding, on
          any unreadable file, and when the checker cannot run.

The mode is the `mode` input (MCL_CHECK_MODE), except that a repository
listed under `refuse` in policy.json is refused whatever the input says: a
repository opts in by being listed, and cannot opt back out from its own
workflow.

policy.json names the minting actions and the only commits each is accepted
at. Every one is passed as --extra-minter, so a minting step is accepted
only at a full commit, and as --allowed-ref, so only at a listed one. In
this repository itself (`self`) the actions are also run by path, so the
local minters and their own action.yml files are declared too; anywhere
else a ./refresh-build-auth is just a local composite.

Environment: MCL_CHECK_MODE, MCL_CHECK_ROOT (the checkout, default .),
MCL_REPOSITORY (owner/name), GITHUB_STEP_SUMMARY (optional).
Contract suite: ./test-run.py.
"""

import json
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
CHECKER = os.path.join(HERE, "..", "tools", "check-app-key-flow.py")
POLICY = os.path.join(HERE, "policy.json")
SHA40 = re.compile(r"^[0-9a-f]{40}$")
ACTION = re.compile(r"^[a-z0-9_.-]+/[a-z0-9_.-]+(/[a-z0-9_.-]+)*$")
INPUT = re.compile(r"^[a-z0-9_-]+$")
REPOSITORY = re.compile(r"^[a-z0-9_.-]+/[a-z0-9_.-]+$")


class PolicyError(Exception):
    pass


def load_policy(path=POLICY):
    """policy.json, checked: every minter is accepted at listed full commits only."""
    with open(path) as f:
        p = json.load(f)
    minters = p.get("minters")
    if not isinstance(minters, dict) or not minters:
        raise PolicyError("policy: no minters")
    for action, m in minters.items():
        if action != action.lower() or not ACTION.match(action):
            raise PolicyError("policy: minter %r is not owner/repo[/path] in lower case" % action)
        if not isinstance(m, dict) or not INPUT.match(str(m.get("input", ""))):
            raise PolicyError("policy: minter %s names no key input" % action)
        allowed = m.get("allowed")
        if not isinstance(allowed, list) or not allowed:
            raise PolicyError("policy: minter %s lists no commit" % action)
        for sha in allowed:
            if not isinstance(sha, str) or not SHA40.match(sha):
                raise PolicyError("policy: minter %s: %r is not a full commit" % (action, sha))
    refuse = p.get("refuse", [])
    if not isinstance(refuse, list) or any(not isinstance(r, str) or not REPOSITORY.match(r) for r in refuse):
        raise PolicyError("policy: refuse must be a list of lower-case owner/repo names")
    self_ = p.get("self", {})
    if not isinstance(self_, dict) or not REPOSITORY.match(str(self_.get("repository", ""))):
        raise PolicyError("policy: self.repository is not owner/repo")
    for path, inp in self_.get("local-minters", {}).items():
        if not re.match(r"^\./[a-z0-9_.-]+$", path) or not INPUT.match(str(inp)):
            raise PolicyError("policy: local minter %r" % path)
    return p


def resolve_mode(requested, repository, policy):
    """The mode: refuse for a listed repository, whatever the input; else the input."""
    if repository.lower() in policy.get("refuse", []):
        return "refuse"
    requested = (requested or "").strip().lower() or "warn"
    if requested not in ("warn", "refuse"):
        raise ValueError("mode must be warn or refuse, not %r" % requested)
    return requested


def checker_args(policy, repository):
    args = []
    for action, m in sorted(policy["minters"].items()):
        args += ["--extra-minter", "%s:%s" % (action, m["input"])]
        for sha in m["allowed"]:
            args += ["--allowed-ref", "%s=%s" % (action, sha)]
    self_ = policy["self"]
    if repository.lower() == self_["repository"]:
        for path, inp in sorted(self_.get("local-minters", {}).items()):
            args += ["--local-minter", "%s:%s" % (path, inp)]
            args += ["--trusted-minter-impl", path[2:] + "/action.yml"]
    return args


def escape_data(s):
    return str(s).replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def escape_property(s):
    return escape_data(s).replace(":", "%3A").replace(",", "%2C")


def describe(x):
    where = "" if x.get("job") is None else " [%s%s]" % (
        x["job"], "" if x.get("step") is None else " step %d" % x["step"])
    return "%s: %s%s%s%s" % (
        x.get("category"), ",".join(x.get("keys") or []) or "-",
        " -> " + x["uses"] if x.get("uses") else "", where,
        " (" + x["detail"] + ")" if x.get("detail") else "")


def run_checker(root, args, run=subprocess.run, checker=CHECKER):
    """(findings, unreadable, problem): problem is set when the checker did not run to an answer."""
    try:
        proc = run(
            [sys.executable, "-I", checker, "--repo-root", root, "--json"] + args,
            capture_output=True, text=True, timeout=900)
    except Exception as e:  # noqa: BLE001 -- any failure to run is reported, never ignored
        return [], [], "the check did not run: %s" % e
    if proc.returncode not in (0, 1, 2):
        tail = (proc.stderr or "").strip().splitlines()[-1:] or ["no output"]
        return [], [], "the check did not run (exit %d: %s)" % (proc.returncode, tail[0])
    try:
        out = json.loads(proc.stdout)
        findings, unreadable = out["findings"], out["unreadable"]
    except (ValueError, KeyError, TypeError):
        return [], [], "the check gave no readable answer (exit %d)" % proc.returncode
    if proc.returncode != 0 and not (findings or unreadable):
        return findings, unreadable, "the check exited %d without findings" % proc.returncode
    return findings, unreadable, None


def main(env=None, out=None, run=subprocess.run, checker=CHECKER, policy_path=POLICY):
    env = os.environ if env is None else env
    out = sys.stdout if out is None else out
    requested = env.get("MCL_CHECK_MODE", "")
    repository = env.get("MCL_REPOSITORY", "")
    root = env.get("MCL_CHECK_ROOT", "") or "."
    # Until the mode is known, a failure is a refusal unless warn was asked
    # for: an unknown mode is not warn, and fails.
    mode = "warn" if requested.strip().lower() in ("", "warn") else "refuse"
    try:
        policy = load_policy(policy_path)
        mode = resolve_mode(requested, repository, policy)
        findings, unreadable, problem = run_checker(root, checker_args(policy, repository), run, checker)
    except Exception as e:  # noqa: BLE001 -- reported, and a refusal in refuse mode
        findings, unreadable, problem = [], [], "check-app-key-flow: %s" % e
    level = "error" if mode == "refuse" else "warning"
    title = "GitHub App key flow"
    for x in findings:
        path = os.path.normpath(os.path.join(root, x.get("file", "")))
        out.write("::%s file=%s,line=%s,title=%s::%s\n" % (
            level, escape_property(path), escape_property(x.get("line") or 1), title, escape_data(describe(x))))
    for p, e in unreadable:
        path = os.path.normpath(os.path.relpath(p))  # the checker names it under root
        out.write("::%s file=%s,title=%s::%s\n" % (level, escape_property(path), title, escape_data("unreadable: %s" % e)))
    if problem:
        out.write("::%s title=%s::%s\n" % (level, title, escape_data(problem)))
    summary = "check-app-key-flow: mode=%s repository=%s findings=%d unreadable=%d%s" % (
        mode, repository or "-", len(findings), len(unreadable), " (%s)" % problem if problem else "")
    out.write(summary + "\n")
    if env.get("GITHUB_STEP_SUMMARY"):
        with open(env["GITHUB_STEP_SUMMARY"], "a") as f:
            f.write(summary + "\n")
    if mode == "refuse" and (findings or unreadable or problem):
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
