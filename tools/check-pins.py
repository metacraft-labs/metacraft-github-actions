#!/usr/bin/env python3
"""Validate the tooling pins under pins/.

Local checks (always, standard library only, no network):
  1. every pins/*.json parses and satisfies pins/pin.schema.json;
  2. its `tool` equals the file name without `.json`;
  3. `version` and `kind` are given together or not at all;
  4. `derived` names exactly the inputs DERIVED lists for the tool (none
      for a tool DERIVED does not name);
  4b. `fleet` and `tarballs` are given exactly for the tools FLEET and
      TARBALLS list, `tarballs` covers every system SETUP_NIX_SYSTEMS names,
      and the file holds each key setup-nix's bash reader
      (setup-nix/pinned-nix.sh) matches exactly once;
  4c. `archives` is given only for the tools ARCHIVES lists: each name is an
      archive of the pinned `version` with its platform's extension, a
      `dev-commit` or `agents-commit` pin records exactly the archives the
      `pins` workflow publishes in its prerelease `pin-<rev>`, and the file
      holds the `archives` key and each name exactly once (setup-reprobuild's
      bash reader, resolve-reprobuild-pin.sh, matches them). A pin may still
      record none; setup-reprobuild then refuses its prebuilt archives.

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
  8. when `kind` is given, `rev` qualifies as that kind (the rule
      pins/README.md states for `kind`: a pinned revision is immutable and
      published): an ancestor of the repository's `dev`
      (`dev-commit`) or `agents` (`agents-commit`), or the commit of the
      annotated tag `v<version>` whose GitHub release is published and not a
      draft (`release`);
  9. every `derived` entry equals what the fetched tree's flake.lock locks
      for that root input (see DERIVED): a pin whose derived reference
      drifted from its own lock fails. Read from the tree fetched for check
      6, so it needs no access beyond the pinned repository;
  10. `fleet`: on every system of `tarballs`, `fleet.attr` at
      `fleet.nixpkgs` reports `version` (a `+N` suffix, which Nixpkgs adds
      when it patches the tool, aside) and was built from the pinned tree
      (its source's hash is `narHash`);
  11. `tarballs`: each upstream tarball downloads, hashes to its value,
      matches the `.sha256` file published beside it, and unpacks into one
      `<tool>-<version>-<system>/` directory;
  12. `archives`: each archive downloads from the release it is an asset of
      (this repository's `pin-<rev>` for a commit pin, the tool's own
      `v<version>` for a release pin), hashes to its recorded digest, and
      that release's SHA256SUMS states the same digest.

With `--fleet-lock FILE` (needs `nix`), compare every FLEET tool's pin with
the Nixpkgs the fleet takes it from today: FILE is devops-modules'
flake.lock, whose root input `nixpkgs` is the Nixpkgs every host's
configuration evaluates. Each attribute FLEET lists, and the pin's
`fleet.attr`, must report the pinned `version` there on x86_64-linux. This
is the check that the fleet's Nix and the pin still move together; it reads
a moving target, so the `pins` workflow runs it outside the gate.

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

`--list-owners` prints the owners the pins name, except the PUBLIC_OWNERS,
and `--list-repos --owner OWNER` the repositories of that owner's pins,
comma-separated: the `pins` workflow mints one token per listed owner, limited
to those repositories. A pin of a PUBLIC_OWNERS owner is checked with the
workflow's own token instead (the CI token provider App is not installed
there).

Usage: tools/check-pins.py [--remote] [--owner OWNER] [--list-owners | --list-repos]
          [--flake-lock TOOL=FILE ...] [--pins-dir DIR]
  or:  tools/check-pins.py --derive TOOL FILE
  or:  tools/check-pins.py --fleet-lock FILE [--pins-dir DIR]
Exit status 0 when every file passes, 1 when any fails, 2 on a usage error.
"""

import argparse
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

SYSTEMS = ("x86_64-linux", "aarch64-darwin")
# Keywords the validator understands; anything else in the schema is refused.
KNOWN = {
    "$schema", "$id", "title", "description", "default",
    "type", "const", "enum", "pattern", "minLength", "minItems", "items",
    "required", "properties", "additionalProperties", "propertyNames",
    "minProperties",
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
# FLEET: the tools whose pin must equal what the fleet's hosts run, with the
# attributes of the fleet's Nixpkgs those hosts take the tool from (besides
# the pin's own `fleet.attr`). Each one is a promise to the fleet.
#   nix: infra's default server configuration sets `nix.package` to the
#     `nix` of devops-modules' `nixpkgs`; the pin records the same Nix as
#     `nixVersions.stable`, which is what `nix` is.
FLEET = {"nix": ("nix",)}
# TARBALLS: the tools whose pin carries upstream binary tarballs, with the URL
# of each, from `version` and the system. setup-nix/pinned-nix.sh derives the
# same URL (its `describe` mode prints it; tools/test-check-pins.py holds the
# two to the same template).
TARBALLS = {
    "nix": "https://releases.nixos.org/nix/nix-{version}/nix-{version}-{system}.tar.xz",
}
# The systems setup-nix installs on: GitHub-hosted Linux x64 and arm64 and
# macOS arm64. A Nix pin that lacks one would fail every job there.
SETUP_NIX_SYSTEMS = ("x86_64-linux", "aarch64-linux", "aarch64-darwin")
# ARCHIVES: the tools whose pin may record the reviewed SHA-256 of prebuilt
# archives (`archives`), with the archive names their installer downloads.
#   reprobuild: setup-reprobuild/install-release.sh downloads
#     reprobuild-<version>-<platform>-<arch>.<ext> (zip on Windows, tar.gz
#     elsewhere) and installs it only when it hashes to the recorded digest.
#     A commit pin's archives are the assets of this repository's prerelease
#     `pin-<rev>`, which the `pins` workflow publishes for exactly the
#     platforms PIN_RELEASE_ARCHIVES names; a release pin's are assets of the
#     release `v<version>`.
ARCHIVES = {
    "reprobuild": re.compile(
        r"reprobuild-(?P<version>.+)-(?P<platform>linux|darwin|windows)"
        r"-(?P<arch>x86_64|aarch64)\.(?P<ext>tar\.gz|zip)"),
}
ARCHIVE_EXTENSIONS = {"linux": "tar.gz", "darwin": "tar.gz", "windows": "zip"}
PIN_RELEASE_ARCHIVES = ("linux-x86_64.tar.gz", "windows-x86_64.zip")
# Where the prereleases `pin-<rev>` live (setup-reprobuild/install-pin-release.sh
# REPRO_PIN_RELEASE_REPO's default), and the host releases are downloaded
# from; the contract tests point the latter at a local server.
PIN_RELEASE_REPOSITORY = "metacraft-labs/metacraft-github-actions"
RELEASE_DOWNLOAD_HOST = "https://github.com"
# Owners whose pinned repositories are public and outside the CI token
# provider App's installations: the `remote` job mints no token for them, and
# the `nix-pin` job checks their pins with the workflow's own GITHUB_TOKEN.
PUBLIC_OWNERS = ("NixOS",)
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
        if len(value) < schema.get("minProperties", 0):
            problems.append(f"{where}: needs at least {schema['minProperties']} field(s)")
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


def check_tool_fields(path, pin, text):
    """Problems with the tool-specific `fleet` and `tarballs` fields."""
    problems = []
    tool = pin.get("tool")
    for field, table in (("fleet", FLEET), ("tarballs", TARBALLS)):
        if tool in table and field not in pin:
            problems.append(f"{path}: {tool} must carry {field}")
        if tool not in table and field in pin:
            problems.append(f"{path}: {field} is only for the tools {sorted(table)}; nothing reads it for {tool!r}")
    if tool not in ARCHIVES and "archives" in pin:
        problems.append(f"{path}: archives is only for the tools {sorted(ARCHIVES)};"
                        f" nothing reads it for {tool!r}")
    if tool in ARCHIVES and isinstance(pin.get("archives"), dict):
        problems += check_archive_names(path, pin, text)
    if tool in TARBALLS:
        if "version" not in pin:
            problems.append(f"{path}: tarballs need version, from which their URLs are derived")
        tarballs = pin.get("tarballs", {})
        if isinstance(tarballs, dict):
            for system in SETUP_NIX_SYSTEMS:
                if system not in tarballs:
                    problems.append(f"{path}: tarballs has no {system}, where setup-nix installs")
        # setup-nix/pinned-nix.sh reads the file with bash regular expressions
        # (a runner's PATH need not carry python3 or jq): the first
        # `"version": "…"` and the first `"<system>": "<hex>"`. Each must
        # therefore be the only one.
        for key in ["version", *sorted(tarballs if isinstance(tarballs, dict) else ())]:
            count = len(re.findall(r'"' + re.escape(key) + r'"\s*:', text))
            if count != 1:
                problems.append(f"{path}: the key {key!r} occurs {count} times; setup-nix's"
                                " bash reader needs it exactly once")
    return problems


def check_archive_names(path, pin, text):
    """Problems with the names `archives` records (check 4c)."""
    problems = []
    archives = pin["archives"]
    if "version" not in pin:
        return [f"{path}: archives need version, which every archive name carries"]
    pattern = ARCHIVES[pin["tool"]]
    for name in archives:
        match = pattern.fullmatch(name)
        if match is None:
            problems.append(f"{path}: archives.{name} is not a {pin['tool']}-<version>-<platform>-<arch>"
                            " archive")
            continue
        if match["version"] != pin["version"]:
            problems.append(f"{path}: archives.{name} is not of the pinned version {pin['version']}")
        extension = ARCHIVE_EXTENSIONS[match["platform"]]
        if match["ext"] != extension:
            problems.append(f"{path}: archives.{name} does not have its platform's extension .{extension}")
    if pin.get("kind") in ("dev-commit", "agents-commit"):
        published = {f"{pin['tool']}-{pin['version']}-{suffix}" for suffix in PIN_RELEASE_ARCHIVES}
        for name in sorted(published - set(archives)):
            problems.append(f"{path}: archives has no {name}, which the pins workflow publishes"
                            f" in pin-{pin['rev']}")
        for name in sorted(set(archives) - published):
            problems.append(f"{path}: archives.{name} is not an archive the pins workflow publishes"
                            f" in pin-{pin['rev']}")
    # setup-reprobuild/resolve-reprobuild-pin.sh reads the object with bash
    # regular expressions (the first `"archives": {...}`, then each
    # `"<name>": "<digest>"` in it): each must therefore be the only one.
    keys = re.findall(r'"([^"\\]*)"\s*:', text)
    for key in ["archives", *sorted(archives)]:
        count = keys.count(key)
        if count != 1:
            problems.append(f"{path}: the key {key!r} occurs {count} times; setup-reprobuild's"
                            " bash reader needs it exactly once")
    return problems


def check_local(path, schema):
    try:
        text = path.read_text()
        pin = json.loads(text)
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
    if isinstance(pin, dict) and not problems:
        problems += check_tool_fields(path, pin, text)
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
    if kind == "tag":
        tag = pin["version"]
        ref = run(["gh", "api", f"repos/{slug}/git/ref/tags/{tag}", "--jq", ".object.type"], env)
        if ref.returncode != 0 or ref.stdout.strip() not in ("tag", "commit"):
            return [f"{path}: kind tag but {slug} has no tag {tag}"]
        commit = run(["gh", "api", f"repos/{slug}/commits/refs/tags/{tag}", "--jq", ".sha"], env)
        if commit.returncode != 0 or commit.stdout.strip() != rev:
            return [f"{path}: kind tag but tag {tag} is not rev {rev}"
                    f" ({commit.stdout.strip() or commit.stderr.strip()[-200:]})"]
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


def base_version(version):
    """`version` without the `+N` Nixpkgs appends when it patches a tool
    (aarch64-darwin's Nix 2.34.8 is `2.34.8+1`: a test-only patch)."""
    return version.split("+", 1)[0]


# The fleet attribute's version and the hash of the tree it was built from.
# Nixpkgs wraps a patched source in a second derivation whose `src` is the
# fetched tree (aarch64-darwin's Nix), so look one level down for it.
FLEET_APPLY = (
    "p: { version = p.version; src = let s = p.src; in"
    " if s ? outputHash then s.outputHash else s.src.outputHash; }")


def check_fleet(path, pin, env):
    """Problems with `fleet`: the fleet's package reports `version` and was
    built from the pinned tree, on every system the pin has a tarball for."""
    problems = []
    fleet = pin["fleet"]
    for system in sorted(pin.get("tarballs", {})):
        attr = f"{fleet['nixpkgs']}#legacyPackages.{system}.{fleet['attr']}"
        res = run(["nix", "eval", "--json", attr, "--apply", FLEET_APPLY], env)
        if res.returncode != 0:
            problems.append(f"{path}: cannot evaluate {fleet['attr']} for {system} at the fleet's"
                            f" Nixpkgs: {res.stderr.strip()[-300:]}")
            continue
        got = json.loads(res.stdout)
        if base_version(got["version"]) != pin["version"]:
            problems.append(f"{path}: version is {pin['version']} but {fleet['attr']} at the fleet's"
                            f" Nixpkgs is {got['version']} on {system}")
        if got["src"] != pin["narHash"]:
            problems.append(f"{path}: {fleet['attr']} on {system} is built from a tree hashing to"
                            f" {got['src']}, not the pinned {pin['narHash']}")
    return problems


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
    return digest.hexdigest()


def fetch(url, dest):
    request = urllib.request.Request(url, headers={"User-Agent": "check-pins"})
    with urllib.request.urlopen(request, timeout=120) as response, open(dest, "wb") as out:
        while True:
            block = response.read(1 << 20)
            if not block:
                return
            out.write(block)


def check_tarballs(path, pin):
    """Problems with `tarballs`: each downloads, hashes as pinned, matches
    upstream's published `.sha256`, and unpacks into one directory named for
    the tool, version and system."""
    problems = []
    template = TARBALLS[pin["tool"]]
    with tempfile.TemporaryDirectory() as tmp:
        for system, want in sorted(pin["tarballs"].items()):
            url = template.format(version=pin["version"], system=system)
            dest = pathlib.Path(tmp) / f"{system}.tar.xz"
            try:
                fetch(url, dest)
            except OSError as err:
                problems.append(f"{path}: tarballs.{system}: cannot download {url}: {err}")
                continue
            got = sha256_file(dest)
            if got != want:
                problems.append(f"{path}: tarballs.{system} is {want} but {url} hashes to {got}")
                continue
            try:
                stated = pathlib.Path(tmp, "sha256")
                fetch(url + ".sha256", stated)
                published = stated.read_text().split()[0] if stated.read_text().split() else ""
            except OSError as err:
                published = f"unreadable ({err})"
            if published != want:
                problems.append(f"{path}: tarballs.{system}: {url}.sha256 states {published},"
                                f" not the pinned {want}")
            top = f"{pin['tool']}-{pin['version']}-{system}"
            try:
                with tarfile.open(dest, "r:xz") as archive:
                    names = archive.getnames()
            except (tarfile.TarError, OSError) as err:
                problems.append(f"{path}: tarballs.{system}: {url} is not a tar.xz: {err}")
                continue
            stray = [n for n in names if n != top and not n.startswith(top + "/")]
            if not names or stray:
                problems.append(f"{path}: tarballs.{system}: {url} does not unpack into {top}/"
                                f" (first stray entry: {stray[0] if stray else '(empty archive)'})")
    return problems


def check_archives(path, pin):
    """Problems with `archives` (check 12): each recorded archive downloads
    from the release it is an asset of, hashes to its recorded digest, and
    that release's SHA256SUMS states the same digest, as the installer
    requires of it."""
    if pin.get("kind") == "release":
        base = f"{RELEASE_DOWNLOAD_HOST}/{pin['owner']}/{pin['repo']}/releases/download/v{pin['version']}"
    else:
        base = f"{RELEASE_DOWNLOAD_HOST}/{PIN_RELEASE_REPOSITORY}/releases/download/pin-{pin['rev']}"
    problems = []
    with tempfile.TemporaryDirectory() as tmp:
        sums = pathlib.Path(tmp) / "SHA256SUMS"
        stated = {}
        try:
            fetch(f"{base}/SHA256SUMS", sums)
        except OSError as err:
            problems.append(f"{path}: archives: cannot download {base}/SHA256SUMS: {err}")
        else:
            for line in sums.read_text(errors="replace").splitlines():
                fields = line.split()
                if len(fields) == 2:
                    stated[fields[1].lstrip("*")] = fields[0]
        for name, want in sorted(pin["archives"].items()):
            dest = pathlib.Path(tmp) / "archive"
            try:
                fetch(f"{base}/{name}", dest)
            except OSError as err:
                problems.append(f"{path}: archives.{name}: cannot download {base}/{name}: {err}")
                continue
            got = sha256_file(dest)
            if got != want:
                problems.append(f"{path}: archives.{name} is {want} but {base}/{name} hashes to {got}")
            if sums.exists() and stated.get(name) != want:
                problems.append(f"{path}: archives.{name}: {base}/SHA256SUMS states"
                                f" {stated.get(name) or 'nothing'}, not the recorded {want}")
    return problems


def resolve_input(lock, name):
    """The node a root input of a parsed flake.lock resolves to, following
    `follows` paths (lists of input names, read from the root node); None
    when it resolves to nothing."""
    nodes, root = lock.get("nodes", {}), lock.get("root")

    def resolve(ref, depth=0):
        if depth > 32:
            return None
        if isinstance(ref, str):
            return ref
        if not isinstance(ref, list):
            return None
        node = root
        for step in ref:
            node = resolve(nodes.get(node, {}).get("inputs", {}).get(step), depth + 1)
            if node is None:
                return None
        return node

    key = resolve(nodes.get(root, {}).get("inputs", {}).get(name))
    return nodes.get(key) if key else None


def check_fleet_lock(pins_dir, schema, lock_path):
    """Compare every FLEET tool's pin with the fleet's Nixpkgs today."""
    lock, problems = read_lock(lock_path)
    if lock is None:
        for problem in problems:
            print(f"FAIL {problem}")
        return 1
    node = resolve_input(lock, "nixpkgs")
    locked = (node or {}).get("locked", {})
    fields = {k: locked.get(k) for k in ("owner", "repo", "rev", "narHash")}
    if locked.get("type") != "github" or not all(isinstance(v, str) and v for v in fields.values()):
        print(f"FAIL {lock_path}: the root input nixpkgs is not a locked github input: {locked!r}")
        return 1
    ref = "github:{owner}/{repo}/{rev}?narHash={narHash}".format(**fields)
    print(f"the fleet's Nixpkgs ({lock_path}): {ref}")
    failed = False
    checked = 0
    for path in sorted(p for p in pathlib.Path(pins_dir).glob("*.json") if p.name != "pin.schema.json"):
        pin, problems = check_local(path, schema)
        if not isinstance(pin, dict) or pin.get("tool") not in FLEET:
            continue
        checked += 1
        if not problems:
            if pin["fleet"]["nixpkgs"] != ref:
                print(f"note {path.name}: fleet.nixpkgs is {pin['fleet']['nixpkgs']}; the fleet"
                      f" has moved on to {ref} (only the version below must agree)")
            for attr in sorted({*FLEET[pin["tool"]], pin["fleet"]["attr"]}):
                res = run(["nix", "eval", "--raw", f"{ref}#legacyPackages.x86_64-linux.{attr}.version"])
                if res.returncode != 0:
                    problems.append(f"{path}: cannot evaluate {attr} at the fleet's Nixpkgs:"
                                    f" {res.stderr.strip()[-300:]}")
                elif base_version(res.stdout.strip()) != pin["version"]:
                    problems.append(f"{path}: the fleet's {attr} is {res.stdout.strip()}, the pin is"
                                    f" {pin['version']}: move the pin and the fleet together")
                else:
                    print(f"ok   {path.name}: the fleet's {attr} is {res.stdout.strip()}")
        for problem in problems:
            print(f"FAIL {problem}")
        failed = failed or bool(problems)
    if checked == 0:
        print("error: no pin is a FLEET tool", file=sys.stderr)
        return 1
    return 1 if failed else 0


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
    if "fleet" in pin:
        problems += check_fleet(path, pin, env)
    if "tarballs" in pin:
        problems += check_tarballs(path, pin)
    if "archives" in pin:
        problems += check_archives(path, pin)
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
    parser.add_argument("--fleet-lock", metavar="FILE",
                        help="compare every FLEET pin with the fleet's Nixpkgs, the root input"
                        " nixpkgs of FILE (devops-modules' flake.lock), and check nothing else")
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
    if args.fleet_lock:
        return check_fleet_lock(pins_dir, schema, args.fleet_lock)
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
            if pin["owner"] not in PUBLIC_OWNERS:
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
