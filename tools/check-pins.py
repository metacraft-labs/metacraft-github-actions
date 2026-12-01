#!/usr/bin/env python3
"""Validate the tooling pins under pins/.

Local checks (always, standard library only, no network):
  1. every pins/*.json parses and satisfies pins/pin.schema.json;
  2. its `tool` equals the file name without `.json`;
  3. `version` and `kind` are given together or not at all;
  4. `derived` names exactly the inputs DERIVED lists for the tool (none
      for a tool DERIVED does not name).

With `--flake-lock TOOL=FILE` (repeatable), also check that TOOL's `derived`
entries equal the inputs FILE locks (check 9 below) without the network: the
contract tests use it, and so can a reviewer holding the pinned flake.lock.
`--derive TOOL FILE` prints the `derived` object TOOL's pin must carry when
its flake.lock is FILE, as JSON, and checks nothing; tools/update-pin.sh
writes the pin with it.

Remote checks (`--remote`, needs `gh` and `nix` and a token that can read the
pinned repository):
  5. `rev` exists in owner/repo;
  6. the fetched tree's narHash equals `narHash`;
  7. when `flake` is true, every `attrs` value is a package of the flake on
      each of the pin's `systems` (default x86_64-linux and aarch64-darwin);
  8. when `kind` is given, `rev` qualifies as that kind (the rule of
      metacraft-pm how-to-distribute-new-reprobuild-versions-internally.md,
      "Which revision may be pinned"): an ancestor of the repository's `dev`
      (`dev-commit`) or `agents` (`agents-commit`), or the commit of the
      annotated tag `v<version>` whose GitHub release is published and not a
      draft (`release`);
  9. every `derived` entry equals what the fetched tree's flake.lock locks
      for that root input (see DERIVED): a pin whose derived reference
      drifted from its own lock fails. Read from the tree fetched for check
      6, so it needs no access beyond the pinned repository.

The remote checks read a token for each pinned owner from
GH_TOKEN_<OWNER> (the owner upper-cased, `-` as `_`), else GH_TOKEN. It is
handed to `gh` and to `nix` through their environment, never on a command line.

WHY A HAND-WRITTEN VALIDATOR. This runs on a stock runner with no pip step: a
guard must not share the failure modes of what it guards. It implements only
the keywords pin.schema.json uses (type, const, enum, pattern, minLength,
minItems, items, required, properties, additionalProperties as false or as a
schema, propertyNames), and refuses a
schema keyword it does not implement, so extending the schema cannot silently
weaken the check.

`--list-owners` prints the owners the pins name, and `--list-repos --owner
OWNER` the repositories of that owner's pins, comma-separated: the `pins`
workflow mints one token per owner, limited to those repositories.

Usage: tools/check-pins.py [--remote] [--owner OWNER] [--list-owners | --list-repos]
          [--flake-lock TOOL=FILE ...] [--pins-dir DIR]
  or:  tools/check-pins.py --derive TOOL FILE
Exit status 0 when every file passes, 1 when any fails, 2 on a usage error.
"""

import argparse
import json
import os
import pathlib
import re
import subprocess
import sys

SYSTEMS = ("x86_64-linux", "aarch64-darwin")
# Keywords the validator understands; anything else in the schema is refused.
KNOWN = {
    "$schema", "$id", "title", "description", "default",
    "type", "const", "enum", "pattern", "minLength", "minItems", "items",
    "required", "properties", "additionalProperties", "propertyNames",
}
# DERIVED: the flake inputs whose locked reference a tool's pin repeats under
# `derived`, read off the tool's own flake.lock at `rev`, so a consumer that
# needs one input fetches that input's tree directly instead of the whole
# pinned tree (`nix build --inputs-from <pin> <input>#...` unpacks all of it).
# Exactly these keys, no more and no fewer: each one is a promise to a named
# reader, so a key nobody reads is refused rather than carried, and a reader
# whose key disappeared fails here rather than in a consumer's job.
#   reprobuild / runquota-src: setup-dev-env realises the pinned RunQuota
#     client from it (`nix build "<ref>#default"`).
# The value is the input's locked flake reference,
# `github:<owner>/<repo>/<rev>?narHash=<narHash>`: one string, so no key in
# it can be mistaken for the pin's own `rev` or `owner` by a reader that
# matches `"rev": "…"` with a regular expression (setup-reprobuild's
# resolve-reprobuild-pin.sh does), and a consumer passes it to Nix as it is.
DERIVED = {"reprobuild": ("runquota-src",)}
TYPES = {
    "object": dict, "array": list, "string": str, "boolean": bool, "integer": int,
}


def validate(value, schema, where="$"):
    """Return a list of problems for `value` against `schema`."""
    unknown = set(schema) - KNOWN
    if unknown:
        return [f"{where}: schema uses unsupported keyword(s) {sorted(unknown)}"]
    problems = []
    if "const" in schema and (
        value != schema["const"] or type(value) is not type(schema["const"])
    ):
        problems.append(f"{where}: must be {schema['const']!r}")
    if "enum" in schema and value not in schema["enum"]:
        problems.append(f"{where}: {value!r} is not one of {schema['enum']}")
    if "type" in schema:
        expected = TYPES[schema["type"]]
        ok = isinstance(value, expected)
        if expected is int and isinstance(value, bool):
            ok = False
        if expected is not bool and isinstance(value, bool):
            ok = False
        if not ok:
            return problems + [f"{where}: must be of type {schema['type']}"]
    if isinstance(value, str):
        if "pattern" in schema and not re.search(schema["pattern"], value):
            problems.append(f"{where}: {value!r} does not match {schema['pattern']}")
        if len(value) < schema.get("minLength", 0):
            problems.append(f"{where}: is shorter than {schema['minLength']}")
    if isinstance(value, list):
        if len(value) < schema.get("minItems", 0):
            problems.append(f"{where}: needs at least {schema['minItems']} item(s)")
        for index, item in enumerate(value):
            problems += validate(item, schema.get("items", {}), f"{where}[{index}]")
    if isinstance(value, dict):
        if "propertyNames" in schema:
            for key in value:
                problems += validate(key, schema["propertyNames"], f"{where}[{key!r}]")
        for key in schema.get("required", []):
            if key not in value:
                problems.append(f"{where}: missing required field {key!r}")
        props = schema.get("properties", {})
        extra = schema.get("additionalProperties", True)
        for key, item in value.items():
            if key in props:
                problems += validate(item, props[key], f"{where}.{key}")
            elif extra is False:
                problems.append(f"{where}: unknown field {key!r}")
            elif isinstance(extra, dict):
                problems += validate(item, extra, f"{where}.{key}")
    return problems


def check_local(path, schema):
    try:
        pin = json.loads(path.read_text())
    except (OSError, ValueError) as err:
        return None, [f"{path}: cannot be read as JSON: {err}"]
    problems = [f"{path}: {p}" for p in validate(pin, schema)]
    if isinstance(pin, dict) and pin.get("tool") != path.stem:
        problems.append(f"{path}: tool {pin.get('tool')!r} must equal the file name {path.stem!r}")
    if isinstance(pin, dict) and ("version" in pin) != ("kind" in pin):
        problems.append(f"{path}: version and kind must be given together")
    if isinstance(pin, dict) and isinstance(pin.get("derived", {}), dict):
        want = set(DERIVED.get(pin.get("tool"), ()))
        have = set(pin.get("derived", {}))
        for key in sorted(want - have):
            problems.append(f"{path}: derived.{key} is missing (tools/update-pin.sh writes it)")
        for key in sorted(have - want):
            problems.append(f"{path}: derived.{key} is not an input DERIVED lists for"
                            f" {pin.get('tool')!r}; nothing reads it")
    return pin, problems


def derive(lock, keys):
    """The `derived` object for `keys` from a parsed flake.lock, and problems."""
    derived, problems = {}, []
    try:
        nodes = lock["nodes"]
        inputs = nodes[lock["root"]].get("inputs", {})
    except (KeyError, TypeError):
        return {}, ["flake.lock has no root node"]
    for key in keys:
        node = inputs.get(key)
        if not isinstance(node, str) or node not in nodes:
            problems.append(f"flake.lock has no root input {key!r} of its own"
                            f" (found {node!r}; a `follows` is not a pin)")
            continue
        locked = nodes[node].get("locked", {})
        fields = {name: locked.get(name) for name in ("owner", "repo", "rev", "narHash")}
        if locked.get("type") != "github" or not all(isinstance(v, str) and v for v in fields.values()):
            problems.append(f"flake.lock input {key!r} is not a locked github input: {locked!r}")
            continue
        derived[key] = "github:{owner}/{repo}/{rev}?narHash={narHash}".format(**fields)
    return derived, problems


def read_lock(lock_path):
    try:
        return json.loads(pathlib.Path(lock_path).read_text()), []
    except (OSError, ValueError) as err:
        return None, [f"cannot read {lock_path} as JSON: {err}"]


def check_derived(path, pin, lock_path):
    """Problems with `derived` against the pinned tree's flake.lock."""
    keys = DERIVED.get(pin.get("tool"), ())
    if not keys:
        return []
    lock, problems = read_lock(lock_path)
    if lock is None:
        return [f"{path}: {p}" for p in problems]
    expected, problems = derive(lock, keys)
    problems = [f"{path}: {p}" for p in problems]
    have = pin.get("derived", {})
    for key, value in sorted(expected.items()):
        if have.get(key) != value:
            problems.append(f"{path}: derived.{key} is {have.get(key)!r} but the flake.lock at"
                            f" rev {pin.get('rev')} locks {value!r} (run tools/update-pin.sh)")
    return problems


def token_environment(owner):
    """The environment for gh and nix with the owner's token, if any."""
    env = dict(os.environ)
    token = env.get("GH_TOKEN_" + owner.upper().replace("-", "_")) or env.get("GH_TOKEN")
    if token:
        env["GH_TOKEN"] = token
        config = env.get("NIX_CONFIG", "")
        env["NIX_CONFIG"] = (config + "\n" if config else "") + f"access-tokens = github.com={token}"
    return env


def run(cmd, env=None):
    return subprocess.run(cmd, capture_output=True, text=True, check=False, env=env)


def check_kind(path, pin, slug, env):
    """Problems with `rev` as the pinned `kind`; empty when it qualifies."""
    rev, kind = pin["rev"], pin["kind"]
    if kind in ("dev-commit", "agents-commit"):
        branch = kind.split("-", 1)[0]
        # compare/<branch>...<rev> is `behind` or `identical` exactly when rev
        # is an ancestor of the branch.
        got = run(["gh", "api", f"repos/{slug}/compare/{branch}...{rev}", "--jq", ".status"], env)
        status = got.stdout.strip()
        if got.returncode != 0 or status not in ("behind", "identical"):
            return [f"{path}: kind {kind} but rev {rev} is not an ancestor of {slug} {branch}"
                    f" (compare status {status or got.stderr.strip()[-200:]!r})"]
        return []
    tag = "v" + pin["version"]
    problems = []
    ref = run(["gh", "api", f"repos/{slug}/git/ref/tags/{tag}", "--jq", ".object.type"], env)
    if ref.returncode != 0 or ref.stdout.strip() != "tag":
        problems.append(f"{path}: kind release but {slug} has no annotated tag {tag}")
    commit = run(["gh", "api", f"repos/{slug}/commits/{tag}", "--jq", ".sha"], env)
    if commit.returncode != 0 or commit.stdout.strip() != rev:
        problems.append(f"{path}: kind release but tag {tag} is not rev {rev}"
                        f" ({commit.stdout.strip() or commit.stderr.strip()[-200:]})")
    release = run(["gh", "api", f"repos/{slug}/releases/tags/{tag}", "--jq", ".draft"], env)
    if release.returncode != 0 or release.stdout.strip() != "false":
        problems.append(f"{path}: kind release but {slug} has no published release {tag}")
    return problems


def check_remote(path, pin):
    """Network checks. Returns problems; never prints a token."""
    problems = []
    slug = f"{pin['owner']}/{pin['repo']}"
    env = token_environment(pin["owner"])
    got = run(["gh", "api", f"repos/{slug}/commits/{pin['rev']}", "--jq", ".sha"], env)
    if got.returncode != 0 or got.stdout.strip() != pin["rev"]:
        return [f"{path}: rev {pin['rev']} was not found in {slug}"]
    if "kind" in pin:
        problems += check_kind(path, pin, slug, env)
    ref = f"github:{slug}/{pin['rev']}"
    fetched = run(["nix", "flake", "prefetch", "--json", ref], env)
    if fetched.returncode != 0:
        return [f"{path}: {ref} is not fetchable: {fetched.stderr.strip()[-300:]}"]
    prefetched = json.loads(fetched.stdout)
    actual = prefetched.get("hash")
    if actual != pin["narHash"]:
        problems.append(f"{path}: narHash is {pin['narHash']} but the tree hashes to {actual}")
        return problems
    if DERIVED.get(pin["tool"]):
        tree = prefetched.get("storePath")
        if not tree:
            problems.append(f"{path}: nix flake prefetch reported no storePath for {ref}")
        else:
            problems += check_derived(path, pin, pathlib.Path(tree) / "flake.lock")
    if pin.get("flake", True):
        locked = f"{ref}?narHash={pin['narHash']}"
        for system in pin.get("systems", SYSTEMS):
            res = run(["nix", "eval", "--json", f"{locked}#packages.{system}",
                        "--apply", "builtins.attrNames"], env)
            if res.returncode != 0:
                problems.append(f"{path}: cannot list packages.{system}: {res.stderr.strip()[-300:]}")
                continue
            have = set(json.loads(res.stdout))
            for role, attr in sorted(pin.get("attrs", {}).items()):
                if attr not in have:
                    problems.append(f"{path}: attrs.{role} = {attr!r} is not in packages.{system}")
    return problems


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--remote", action="store_true")
    parser.add_argument("--owner", help="only the pins of this owner (with --remote)")
    parser.add_argument("--list-owners", action="store_true",
                        help="print the owners the pins name as a JSON list, and check nothing")
    parser.add_argument("--list-repos", action="store_true",
                        help="print the repositories the pins of --owner name, comma-separated, and check nothing")
    parser.add_argument("--flake-lock", action="append", default=[], metavar="TOOL=FILE",
                        help="also check TOOL's derived entries against FILE, a flake.lock")
    parser.add_argument("--derive", nargs=2, metavar=("TOOL", "FILE"),
                        help="print the derived object TOOL's pin must carry for the flake.lock FILE")
    parser.add_argument("--pins-dir", default=str(pathlib.Path(__file__).resolve().parent.parent / "pins"))
    args = parser.parse_args(argv)
    if args.derive:
        tool, lock_path = args.derive
        derived, problems, lock = {}, [], None
        # A tool with no derived inputs needs no flake.lock (nor a flake).
        if DERIVED.get(tool):
            lock, problems = read_lock(lock_path)
        if lock is not None:
            derived, problems = derive(lock, DERIVED.get(tool, ()))
        for problem in problems:
            print(f"error: {problem}", file=sys.stderr)
        if problems:
            return 1
        print(json.dumps(derived))
        return 0
    locks = {}
    for item in args.flake_lock:
        tool, sep, lock_path = item.partition("=")
        if not sep or not tool or not lock_path:
            print(f"error: --flake-lock takes TOOL=FILE, not {item!r}", file=sys.stderr)
            return 2
        locks[tool] = lock_path
    if args.list_repos and (not args.owner or args.list_owners or args.remote):
        print("error: --list-repos needs --owner, and neither --list-owners nor --remote",
              file=sys.stderr)
        return 2
    pins_dir = pathlib.Path(args.pins_dir)
    try:
        schema = json.loads((pins_dir / "pin.schema.json").read_text())
    except (OSError, ValueError) as err:
        print(f"error: cannot read the schema: {err}", file=sys.stderr)
        return 2
    files = sorted(p for p in pins_dir.glob("*.json") if p.name != "pin.schema.json")
    if not files:
        print(f"error: no pin files in {pins_dir}", file=sys.stderr)
        return 2
    if args.list_owners or args.list_repos:
        owners, repos = set(), set()
        for path in files:
            pin, problems = check_local(path, schema)
            if problems:
                for problem in problems:
                    print(f"FAIL {problem}", file=sys.stderr)
                return 1
            owners.add(pin["owner"])
            if pin["owner"] == args.owner:
                repos.add(pin["repo"])
        if args.list_owners:
            print(json.dumps(sorted(owners)))
            return 0
        if not repos:
            print(f"error: no pin names the owner {args.owner}", file=sys.stderr)
            return 1
        print(",".join(sorted(repos)))
        return 0
    failed = False
    checked = 0
    for path in files:
        pin, problems = check_local(path, schema)
        if args.owner and isinstance(pin, dict) and pin.get("owner") != args.owner:
            continue
        checked += 1
        if not problems and isinstance(pin, dict) and pin.get("tool") in locks:
            problems = check_derived(path, pin, locks[pin["tool"]])
        if not problems and args.remote:
            problems = check_remote(path, pin)
        for problem in problems:
            print(f"FAIL {problem}")
        failed = failed or bool(problems)
        if not problems:
            print(f"ok   {path.name}")
    if checked == 0:
        print(f"error: no pin names the owner {args.owner}", file=sys.stderr)
        return 1
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
