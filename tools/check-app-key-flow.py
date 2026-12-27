#!/usr/bin/env python3
"""Refuse a GitHub App private key anywhere but the input of one pinned minting step.

A secret whose name matches KEY_NAME may appear in exactly one place: the
key input of a step whose `uses:` is a minting action pinned by a 40-hex
commit (MINTERS). Everywhere else it is refused:

  * `env:` at workflow, job or step level;
  * `run:`;
  * `with:` of any other action (third-party, first-party or local composite),
    and any other input of a minting action;
  * `with:` of a reusable-workflow call;
  * `secrets:` of a reusable-workflow call, unless the callee is available and
    itself passes this check with the names it receives treated as keys
    (`secrets: inherit` included);
  * anywhere else in the file (`if:` value use, outputs, container credentials).

A presence test (`secrets.K != ''`, `secrets.K == ''`, `!secrets.K`) yields a
boolean, not the key, and is allowed anywhere. Using the `secrets` context
wholesale (`toJSON(secrets)`) or with a computed index is refused, because the
check cannot see which secrets it reaches.

A minting action referenced by a tag or a branch is refused whether or not it
receives a key in this file. With --allowed-ref, a minting action is accepted
only at the reviewed commits listed for it (an old revision of a minting
action can itself hand the key to unpinned code).

Composite actions (`runs.using: composite`) are checked too: an input whose
name looks like a key is refused as a declaration (a composite never receives
a key), and its use inside the composite follows the same rules.

Exit status: 0 clean, 1 findings, 2 a file could not be read or parsed
(fail closed). Standalone: python3 + PyYAML.
"""

import argparse
import json
import os
import re
import sys

import yaml

KEY_NAME = re.compile(r"(?i)(PRIVATE_KEY|_PEM$|APP_KEY)")
KEY_INPUT_NAME = re.compile(r"(?i)(private[-_]?key|_pem$|app[-_]?key)")
SHA40 = re.compile(r"^[0-9a-f]{40}$")

# action path (lower case, owner/repo[/sub]) -> the one input allowed to carry a key
MINTERS = {
    "actions/create-github-app-token": "private-key",
    "metacraft-labs/metacraft-github-actions/refresh-build-auth": "private-key",
}

EXPR = re.compile(r"\$\{\{(.*?)\}\}", re.S)
SECRET_REF = re.compile(
    r"\bsecrets\s*(?:\.\s*(?P<dot>[A-Za-z_][A-Za-z0-9_-]*)|\[\s*'(?P<sq>[^']+)'\s*\]|\[\s*\"(?P<dq>[^\"]+)\"\s*\])")
SECRETS_WORD = re.compile(r"\bsecrets\b")
INPUT_REF = re.compile(
    r"\binputs\s*(?:\.\s*(?P<dot>[A-Za-z_][A-Za-z0-9_-]*)|\[\s*'(?P<sq>[^']+)'\s*\]|\[\s*\"(?P<dq>[^\"]+)\"\s*\])")
PRESENCE_AFTER = re.compile(r"^\s*(==|!=)\s*''")
PRESENCE_BEFORE = re.compile(r"(''\s*(==|!=)\s*|!\s*)$")


def split_uses(uses):
    """'owner/repo/sub@ref' -> ('owner/repo/sub' lower, ref); local/docker -> (uses, None)."""
    if not isinstance(uses, str) or uses.startswith("./") or uses.startswith("docker://") or "@" not in uses:
        return uses, None
    path, ref = uses.rsplit("@", 1)
    return path.strip().lower(), ref.strip()


def minter_input(uses, minters, allowed_refs=None):
    """(key input name, accepted ref) for a minting action, else (None, False).

    A ref is accepted when it is a 40-hex commit and, if `allowed_refs` names
    commits for this action, one of them.
    """
    path, ref = split_uses(uses)
    if ref is None:
        return None, False
    if path in minters:
        ok = bool(SHA40.match(ref))
        if ok and allowed_refs and allowed_refs.get(path):
            ok = ref in allowed_refs[path]
        return minters[path], ok
    return None, False


def receiver_kind(uses, orgs):
    if not isinstance(uses, str) or not uses:
        return "run"
    if uses.startswith("./"):
        return "local composite/action"
    if uses.startswith("docker://"):
        return "docker action"
    owner = uses.split("/", 1)[0].lower()
    if owner in orgs:
        return "first-party action"
    if owner in ("actions", "github"):
        return "GitHub-owned action"
    return "third-party action"


class Node:
    """Plain view of a composed YAML node that keeps line numbers."""

    def __init__(self, n):
        self.n = n

    @property
    def line(self):
        return self.n.start_mark.line + 1

    def is_map(self):
        return isinstance(self.n, yaml.MappingNode)

    def is_seq(self):
        return isinstance(self.n, yaml.SequenceNode)

    def is_str(self):
        return isinstance(self.n, yaml.ScalarNode)

    def get(self, key):
        if not self.is_map():
            return None
        for k, v in self.n.value:
            if isinstance(k, yaml.ScalarNode) and k.value == key:
                return Node(v)
        return None

    def items(self):
        if not self.is_map():
            return []
        return [(k.value if isinstance(k, yaml.ScalarNode) else str(k), Node(v)) for k, v in self.n.value]

    def seq(self):
        return [Node(v) for v in self.n.value] if self.is_seq() else []

    def text(self):
        return self.n.value if self.is_str() else None


def scalars(node, path=()):
    """Yield (path, Node) for every scalar under node, keys excluded."""
    if node is None:
        return
    if node.is_str():
        yield path, node
    elif node.is_map():
        for k, v in node.items():
            yield from scalars(v, path + (k,))
    elif node.is_seq():
        for i, v in enumerate(node.seq()):
            yield from scalars(v, path + (i,))


def expressions(text, whole):
    """Expression bodies in a scalar. `if:` values are expressions without ${{ }}."""
    found = [m.group(1) for m in EXPR.finditer(text)]
    if whole and not found:
        found = [text]
    return found


def key_refs(expr, taint, not_app, input_keys):
    """Return (keys, wholesale): value (non-presence) references to keys in one expression."""
    keys = []
    for m in SECRET_REF.finditer(expr):
        name = m.group("dot") or m.group("sq") or m.group("dq")
        if name.upper() in not_app:
            continue
        if not (KEY_NAME.search(name) or name.upper() in taint):
            continue
        if PRESENCE_AFTER.match(expr[m.end():]) or PRESENCE_BEFORE.search(expr[:m.start()]):
            continue
        keys.append("secrets." + name)
    spans = [m.span() for m in SECRET_REF.finditer(expr)]
    wholesale = any(not any(s <= w.start() < e for s, e in spans) for w in SECRETS_WORD.finditer(expr))
    for m in INPUT_REF.finditer(expr):
        name = m.group("dot") or m.group("sq") or m.group("dq")
        if name in input_keys:
            if PRESENCE_AFTER.match(expr[m.end():]) or PRESENCE_BEFORE.search(expr[:m.start()]):
                continue
            keys.append("inputs." + name)
    return keys, wholesale


class Checker:
    def __init__(self, repo_root=None, callee_roots=None, not_app=(), minters=None,
                 trusted_impl=(), orgs=("metacraft-labs", "agent-harbor", "blocksense-network"), local_minters=(),
                 allowed_refs=None):
        self.repo_root = repo_root
        self.callee_roots = callee_roots or {}
        self.not_app = {n.upper() for n in not_app}
        self.minters = dict(MINTERS if minters is None else minters)
        self.trusted_impl = set(trusted_impl)
        self.orgs = set(o.lower() for o in orgs)
        self.local_minters = dict(local_minters)
        self.allowed_refs = {k.lower(): set(v) for k, v in (allowed_refs or {}).items()}
        self.unreadable = []

    # -- loading --------------------------------------------------------
    def load(self, path):
        try:
            with open(path, encoding="utf-8") as f:
                root = yaml.compose(f, Loader=yaml.SafeLoader)
        except Exception as ex:  # noqa: BLE001 - any parse failure fails closed
            self.unreadable.append((path, str(ex).splitlines()[0][:160]))
            return None
        return Node(root) if root is not None else None

    def resolve_callee(self, uses, caller_path):
        if uses.startswith("./"):
            base = self.repo_root or self._guess_root(caller_path)
            p = os.path.join(base, uses[2:]) if base else None
            return p if p and os.path.isfile(p) else None
        if "@" not in uses:
            return None
        path, ref = uses.rsplit("@", 1)
        parts = path.split("/")
        if len(parts) < 3:
            return None
        repo = "/".join(parts[:2]).lower()
        rel = "/".join(parts[2:])
        for key in (repo + "@" + ref, repo):
            if key in self.callee_roots:
                p = os.path.join(self.callee_roots[key], rel)
                if os.path.isfile(p):
                    return p
        return None

    @staticmethod
    def _guess_root(path):
        d = os.path.dirname(os.path.abspath(path))
        while d and d != "/":
            if os.path.basename(d) == ".github":
                return os.path.dirname(d)
            d = os.path.dirname(d)
        return None

    # -- the check ------------------------------------------------------
    def check_file(self, path, rel=None, taint=frozenset(), depth=0, seen=None):
        rel = rel or path
        doc = self.load(path)
        if doc is None or not doc.is_map():
            return []
        if doc.get("jobs") is not None:
            return self._workflow(doc, path, rel, taint, depth, seen or set())
        runs = doc.get("runs")
        if runs is not None and runs.get("using") is not None and runs.get("using").text() == "composite":
            return self._composite(doc, rel)
        return []

    def _finding(self, rel, line, category, keys, job=None, step=None, uses=None, name=None, detail=None):
        return {"file": rel, "line": line, "category": category, "keys": sorted(set(keys)),
                "job": job, "step": step, "uses": uses, "name": name, "detail": detail}

    def _unpinned(self, rel, uses_node, job, i, name):
        out = []
        if uses_node is None or not uses_node.is_str():
            return out
        uses = uses_node.text()
        path, ref = split_uses(uses)
        if ref is not None and path in self.minters and not SHA40.match(ref):
            out.append(self._finding(rel, uses_node.line, "minter-not-pinned", [], job, i, uses, name,
                                     "a minting action must be referenced by a 40-hex commit"))
        elif ref is not None and path in self.minters and not minter_input(uses, self.minters, self.allowed_refs)[1]:
            out.append(self._finding(rel, uses_node.line, "minter-commit-not-allowed", [], job, i, uses, name,
                                     "this commit is not in the reviewed list for the minting action"))
        return out

    def _classify_step_ref(self, sub, step, input_name_ok):
        """Category of a reference found at `sub` (path inside a step)."""
        uses_n = step.get("uses")
        uses = uses_n.text() if uses_n is not None else None
        head = sub[0] if sub else None
        if head == "run":
            return "run", uses
        if head == "env":
            return "step-env:" + receiver_kind(uses, self.orgs), uses
        if head == "with":
            if input_name_ok(uses, sub[1] if len(sub) > 1 else None):
                return None, uses
            mi, _ = minter_input(uses, self.minters, self.allowed_refs)
            if mi is not None:
                return "minter-other-input" if sub[1:2] != (mi,) else "minter-not-pinned-key", uses
            return "with:" + receiver_kind(uses, self.orgs), uses
        return "step-other:" + str(head), uses

    def _input_ok(self, uses, inp):
        if uses is None or inp is None:
            return False
        if uses in self.local_minters:
            return self.local_minters[uses] == inp
        mi, pinned = minter_input(uses, self.minters, self.allowed_refs)
        return mi is not None and pinned and inp == mi

    def _refs_in(self, node, path, taint, input_keys, whole_paths=("if",)):
        """Yield (subpath, scalar node, keys, wholesale) for every scalar holding a key reference."""
        for sub, sc in scalars(node, path):
            t = sc.text()
            if not isinstance(t, str) or ("secrets" not in t and "inputs" not in t):
                continue
            whole = bool(sub) and sub[-1] in whole_paths
            keys, wholesale = [], False
            for e in expressions(t, whole):
                k, w = key_refs(e, taint, self.not_app, input_keys)
                keys += k
                wholesale = wholesale or w
            if keys or wholesale:
                yield sub, sc, keys, wholesale

    def _steps(self, rel, steps, job, taint, input_keys):
        out = []
        for i, st in enumerate(steps.seq() if steps is not None else []):
            if not st.is_map():
                continue
            nm = st.get("name").text() if st.get("name") is not None else None
            out += self._unpinned(rel, st.get("uses"), job, i, nm)
            for sub, sc, keys, wholesale in self._refs_in(st, (), taint, input_keys):
                uses = st.get("uses").text() if st.get("uses") is not None else None
                if wholesale:
                    out.append(self._finding(rel, sc.line, "secrets-context-wholesale", keys, job, i, uses, nm,
                                             "toJSON(secrets) or a computed index reaches every secret"))
                if keys:
                    cat, uses = self._classify_step_ref(sub, st, self._input_ok)
                    if cat:
                        out.append(self._finding(rel, sc.line, cat, keys, job, i, uses, nm, "/".join(map(str, sub))))
        return out

    def _workflow(self, doc, path, rel, taint, depth, seen):
        out = []
        taint = frozenset(n.upper() for n in taint)
        for sub, sc, keys, wholesale in self._refs_in(doc.get("env"), ("env",), taint, set()):
            out.append(self._finding(rel, sc.line, "workflow-env", keys))
        jobs = doc.get("jobs")
        for jn, job in jobs.items():
            if not job.is_map():
                continue
            for key, node in job.items():
                if key in ("steps",):
                    continue
                if key == "secrets":
                    out += self._reusable_secrets(rel, path, jn, job, node, taint, depth, seen)
                    continue
                for sub, sc, keys, wholesale in self._refs_in(node, (key,), taint, set()):
                    if wholesale:
                        out.append(self._finding(rel, sc.line, "secrets-context-wholesale", keys, jn))
                    if not keys:
                        continue
                    cat = {"env": "job-env", "with": "reusable-with"}.get(key, "job-other:" + key)
                    out.append(self._finding(rel, sc.line, cat, keys, jn, None,
                                             job.get("uses").text() if job.get("uses") is not None else None,
                                             None, "/".join(map(str, sub))))
            out += self._steps(rel, job.get("steps"), jn, taint, set())
        return out

    def _reusable_secrets(self, rel, path, jn, job, node, taint, depth, seen):
        out = []
        uses_n = job.get("uses")
        uses = uses_n.text() if uses_n is not None else ""
        passed = set()
        inherit = node.is_str() and node.text() == "inherit"
        line = node.line
        if inherit:
            passed = set(taint)  # inherited names keep their names; KEY_NAME applies in the callee anyway
        else:
            for name, v in node.items():
                for sub, sc, keys, wholesale in self._refs_in(v, (name,), taint, set()):
                    if wholesale:
                        out.append(self._finding(rel, sc.line, "secrets-context-wholesale", keys, jn, None, uses))
                    if keys:
                        passed.add(name.upper())
                        line = sc.line
            if not passed:
                return out
        callee = self.resolve_callee(uses, path)
        what = "secrets: inherit" if inherit else "secrets: " + ",".join(sorted(passed))
        if callee is None:
            out.append(self._finding(rel, line, "reusable-secrets-unverified", sorted(passed) or ["(inherit)"], jn, None,
                                     uses, None, what + " to a callee this check cannot read"))
            return out
        cdoc = self.load(callee)
        if cdoc is None or not cdoc.is_map() or cdoc.get("jobs") is None:
            out.append(self._finding(rel, line, "reusable-secrets-unverified", sorted(passed) or ["(inherit)"], jn, None,
                                     uses, None, what + " to a callee that is not a readable workflow"))
            return out
        key = (os.path.abspath(callee), frozenset(passed))
        if key in seen or depth > 8:
            return out
        inner = self.check_file(callee, callee, taint=passed, depth=depth + 1, seen=seen | {key})
        if inner:
            first = ([f for f in inner if f["keys"]] or inner)[0]
            out.append(self._finding(rel, line, "reusable-secrets-callee-misuse", sorted(passed) or ["(inherit)"], jn,
                                     None, uses, None,
                                     "%s; callee %s:%s %s" % (what, os.path.basename(first["file"]), first["line"],
                                                              first["category"])))
        return out

    def _composite(self, doc, rel):
        out = []
        trusted = rel in self.trusted_impl or any(rel.endswith("/" + t) for t in self.trusted_impl)
        input_keys = set()
        inputs = doc.get("inputs")
        for name, node in (inputs.items() if inputs is not None else []):
            if KEY_INPUT_NAME.search(name):
                input_keys.add(name)
                if not trusted:
                    out.append(self._finding(rel, node.line, "composite-key-input", ["inputs." + name], "(composite)",
                                             None, None, None, "a composite action must not receive a key"))
        runs = doc.get("runs")
        steps = runs.get("steps") if runs is not None else None
        found = self._steps(rel, steps, "(composite)", frozenset(), input_keys)
        if trusted:
            found = [f for f in found if f["category"] == "minter-not-pinned"]
        return out + found


def default_files(root):
    files = []
    wf = os.path.join(root, ".github", "workflows")
    if os.path.isdir(wf):
        files += [os.path.join(wf, f) for f in sorted(os.listdir(wf)) if re.search(r"\.ya?ml$", f)]
    for d, dirs, fs in os.walk(root):
        dirs[:] = [x for x in dirs if x not in (".git", "node_modules")]
        for f in fs:
            if f in ("action.yml", "action.yaml"):
                files.append(os.path.join(d, f))
    return files


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("paths", nargs="*", help="workflow / action.yml files (default: everything under --repo-root)")
    ap.add_argument("--repo-root", help="repository root; resolves ./ reusable workflows")
    ap.add_argument("--callee-root", action="append", default=[], metavar="OWNER/REPO[@REF]=DIR",
                    help="where a remote reusable workflow's repository is checked out")
    ap.add_argument("--not-app-key", action="append", default=[], metavar="NAME",
                    help="a secret whose name matches the key pattern but is not a GitHub App key (exact name)")
    ap.add_argument("--extra-minter", action="append", default=[], metavar="OWNER/REPO[/SUB]:INPUT",
                    help="another minting action, accepted only when pinned by a 40-hex commit")
    ap.add_argument("--local-minter", action="append", default=[], metavar="./PATH:INPUT",
                    help="a minting action used by relative path from its own repository")
    ap.add_argument("--trusted-minter-impl", action="append", default=[], metavar="RELPATH",
                    help="a minting action's own action.yml (it receives the key by design)")
    ap.add_argument("--allowed-ref", action="append", default=[], metavar="OWNER/REPO[/SUB]=SHA",
                    help="accept a minting action only at these reviewed commits (repeatable; per action)")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args(argv)
    minters = dict(MINTERS)
    for m in a.extra_minter:
        p, i = m.rsplit(":", 1)
        minters[p.lower()] = i
    roots = {}
    for c in a.callee_root:
        k, d = c.split("=", 1)
        repo, _, ref = k.partition("@")
        roots[repo.lower() + ("@" + ref if ref else "")] = d
    allowed = {}
    for x in a.allowed_ref:
        k, v = x.split("=", 1)
        allowed.setdefault(k.lower(), set()).add(v)
    ck = Checker(a.repo_root, roots, a.not_app_key, minters, a.trusted_minter_impl,
                 local_minters=[tuple(x.rsplit(":", 1)) for x in a.local_minter], allowed_refs=allowed)
    files = a.paths or (default_files(a.repo_root) if a.repo_root else [])
    findings = []
    for f in files:
        rel = os.path.relpath(f, a.repo_root) if a.repo_root else f
        findings += ck.check_file(f, rel)
    if a.json:
        json.dump({"findings": findings, "unreadable": ck.unreadable}, sys.stdout, indent=1)
        print()
    else:
        for x in findings:
            where = "" if x["job"] is None else " [%s%s]" % (x["job"], "" if x["step"] is None else " step %d" % x["step"])
            print("%s:%s: %s: %s%s%s%s" % (x["file"], x["line"], x["category"], ",".join(x["keys"]) or "-",
                                           " -> " + x["uses"] if x["uses"] else "", where,
                                           " (" + x["detail"] + ")" if x["detail"] else ""))
        for p, e in ck.unreadable:
            print("%s: unreadable: %s" % (p, e))
        print("check-app-key-flow: %d finding(s), %d unreadable, %d file(s)" % (len(findings), len(ck.unreadable),
                                                                               len(files)), file=sys.stderr)
    if ck.unreadable:
        return 2
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
