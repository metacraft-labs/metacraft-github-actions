#!/usr/bin/env python3
"""Contract tests for tools/check-pins.py (local mode only, no network).

No mocks: each case writes real pin files into a temporary directory next to
the real schema and runs the real script as a subprocess. The remote checks
need a private repository and a token, and are exercised by the `pins`
workflow itself.
"""

import io
import contextlib
import hashlib
import importlib.util
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
GOOD = {
    "schema": 1, "tool": "demo", "owner": "some-owner", "repo": "some-repo",
    "rev": "0123456789abcdef0123456789abcdef01234567",
    "narHash": "sha256-" + "A" * 43 + "=",
}


def workflow_step(workflow, name):
    """The text of the pins.yml step called `name`, up to the next step."""
    start = workflow.index(f"      - name: {name}\n")
    end = workflow.find("\n      - ", start + 1)
    return workflow[start:] if end < 0 else workflow[start:end]


def owner_token_narrowing_defects(workflow):
    """What lets the `remote` job's owner token reach beyond contents:read on
    the owner's pinned repositories (pins/README.md, "Tokens"); empty when
    nothing does."""
    defects = []
    repos = workflow_step(workflow, "The owner's pinned repositories")
    mint = workflow_step(workflow, "Mint a read token for the owner")
    if workflow.index(repos) > workflow.index(mint):
        defects.append("the repositories are listed after the token is minted")
    if "        id: repos\n" not in repos:
        defects.append("the listing step is not `repos`")
    # An assignment fails the step under `bash -e` when the listing fails or
    # prints nothing; an empty `repositories:` input would widen the token.
    if ('          repos="$(python3 -I tools/check-pins.py --list-repos --owner "$OWNER")"\n'
            '          echo "repos=$repos" | tee -a "$GITHUB_OUTPUT"') not in repos:
        defects.append("the listing does not fail the step when check-pins.py fails")
    if "continue-on-error" in repos or "continue-on-error" in mint:
        defects.append("a failure of the listing or the minting is tolerated")
    if "          owner: ${{ matrix.owner }}\n" not in mint:
        defects.append("the token is not minted for the leg's owner")
    if "          repositories: ${{ steps.repos.outputs.repos }}\n" not in mint:
        defects.append("the token is not limited to the listed repositories")
    permissions = [
        line.strip() for line in mint.splitlines() if line.strip().startswith("permission-")]
    if permissions != ["permission-contents: read"]:
        defects.append(f"the token's permissions are {permissions}, not contents:read alone")
    return defects


class CheckPins(unittest.TestCase):
    def run_with(self, **files):
        with tempfile.TemporaryDirectory() as tmp:
            pins = pathlib.Path(tmp)
            shutil.copy(ROOT / "pins" / "pin.schema.json", pins)
            for name, body in files.items():
                (pins / f"{name}.json").write_text(
                    body if isinstance(body, str) else json.dumps(body))
            done = subprocess.run(
                [sys.executable, "-I", str(ROOT / "tools" / "check-pins.py"),
                  "--pins-dir", str(pins)], capture_output=True, text=True)
            return done.returncode, done.stdout + done.stderr

    def test_the_real_pins_pass(self):
        done = subprocess.run(
            [sys.executable, "-I", str(ROOT / "tools" / "check-pins.py")],
            capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_a_good_pin_passes(self):
        code, out = self.run_with(demo=GOOD)
        self.assertEqual(code, 0, out)

    def test_attrs_and_flake_are_accepted(self):
        code, out = self.run_with(demo={**GOOD, "flake": False, "attrs": {"a": "b"}})
        self.assertEqual(code, 0, out)

    def test_systems_must_be_known_and_nonempty(self):
        for systems in ([], ["vax"], "x86_64-linux"):
            code, _ = self.run_with(demo={**GOOD, "systems": systems})
            self.assertEqual(code, 1, systems)
        code, out = self.run_with(demo={**GOOD, "systems": ["x86_64-linux"]})
        self.assertEqual(code, 0, out)

    def test_tool_must_equal_the_file_name(self):
        code, out = self.run_with(other=GOOD)
        self.assertEqual(code, 1)
        self.assertIn("must equal the file name", out)

    def test_unknown_field_is_rejected(self):
        code, out = self.run_with(demo={**GOOD, "revv": "x"})
        self.assertEqual(code, 1)
        self.assertIn("unknown field 'revv'", out)

    def test_missing_required_field_is_rejected(self):
        bad = {k: v for k, v in GOOD.items() if k != "narHash"}
        code, out = self.run_with(demo=bad)
        self.assertEqual(code, 1)
        self.assertIn("missing required field 'narHash'", out)

    def test_a_branch_is_not_a_rev(self):
        code, out = self.run_with(demo={**GOOD, "rev": "agents"})
        self.assertEqual(code, 1)
        self.assertIn("rev", out)

    def test_a_short_or_uppercase_rev_is_rejected(self):
        for rev in (GOOD["rev"][:39], GOOD["rev"].upper()):
            code, _ = self.run_with(demo={**GOOD, "rev": rev})
            self.assertEqual(code, 1, rev)

    def test_a_non_sri_hash_is_rejected(self):
        code, _ = self.run_with(demo={**GOOD, "narHash": "sha1-" + "A" * 27})
        self.assertEqual(code, 1)

    def test_wrong_schema_version_is_rejected(self):
        code, _ = self.run_with(demo={**GOOD, "schema": 2})
        self.assertEqual(code, 1)

    def test_a_boolean_is_not_the_schema_integer(self):
        code, _ = self.run_with(demo={**GOOD, "schema": True})
        self.assertEqual(code, 1)

    def test_attrs_values_must_be_nonempty_strings(self):
        for attrs in ({"a": ""}, {"a": 3}):
            code, _ = self.run_with(demo={**GOOD, "attrs": attrs})
            self.assertEqual(code, 1, attrs)

    def test_invalid_json_is_a_failure_not_a_crash(self):
        code, out = self.run_with(demo="{not json")
        self.assertEqual(code, 1)
        self.assertIn("cannot be read as JSON", out)

    def test_version_and_kind_come_together(self):
        for extra in ({"version": "1.2.3"}, {"kind": "agents-commit"}):
            code, out = self.run_with(demo={**GOOD, **extra})
            self.assertEqual(code, 1, extra)
            self.assertIn("version and kind must be given together", out)
        code, out = self.run_with(demo={**GOOD, "version": "1.2.3", "kind": "release"})
        self.assertEqual(code, 0, out)

    def test_kind_and_version_values_are_checked(self):
        for extra in ({"version": "1.2.3", "kind": "branch"},
                      {"version": "dev", "kind": "agents-commit"}):
            code, _ = self.run_with(demo={**GOOD, **extra})
            self.assertEqual(code, 1, extra)

    def test_the_owners_are_listed_for_the_token_matrix(self):
        with tempfile.TemporaryDirectory() as tmp:
            pins = pathlib.Path(tmp)
            shutil.copy(ROOT / "pins" / "pin.schema.json", pins)
            for name, owner in (("demo", "b-owner"), ("other", "a-owner"), ("third", "b-owner")):
                (pins / f"{name}.json").write_text(json.dumps({**GOOD, "tool": name, "owner": owner}))
            done = subprocess.run(
                [sys.executable, "-I", str(ROOT / "tools" / "check-pins.py"),
                  "--pins-dir", str(pins), "--list-owners"], capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(json.loads(done.stdout), ["a-owner", "b-owner"])
            done = subprocess.run(
                [sys.executable, "-I", str(ROOT / "tools" / "check-pins.py"),
                  "--pins-dir", str(pins), "--owner", "nobody"], capture_output=True, text=True)
            self.assertEqual(done.returncode, 1)

    def test_each_owners_repositories_are_listed_for_its_token(self):
        # Each owner's token is limited to the repositories its pins name.
        with tempfile.TemporaryDirectory() as tmp:
            pins = pathlib.Path(tmp)
            shutil.copy(ROOT / "pins" / "pin.schema.json", pins)
            for name, owner, repo in (("demo", "b-owner", "zeta"), ("other", "a-owner", "solo"),
                                      ("third", "b-owner", "alpha"), ("fourth", "b-owner", "zeta")):
                (pins / f"{name}.json").write_text(
                    json.dumps({**GOOD, "tool": name, "owner": owner, "repo": repo}))
            def list_repos(*extra):
                return subprocess.run(
                    [sys.executable, "-I", str(ROOT / "tools" / "check-pins.py"),
                      "--pins-dir", str(pins), "--list-repos", *extra],
                    capture_output=True, text=True)
            done = list_repos("--owner", "b-owner")
            self.assertEqual((done.returncode, done.stdout), (0, "alpha,zeta\n"), done.stderr)
            done = list_repos("--owner", "a-owner")
            self.assertEqual((done.returncode, done.stdout), (0, "solo\n"), done.stderr)
            self.assertEqual(list_repos("--owner", "nobody").returncode, 1)
            self.assertEqual(list_repos().returncode, 2)
            self.assertEqual(list_repos("--owner", "a-owner", "--remote").returncode, 2)

    def test_the_owner_token_is_narrowed_to_contents_read_on_the_pinned_repositories(self):
        # The CI token provider App's agent-harbor installation covers every
        # repository of the organization (pins/README.md, "Tokens"), so the
        # minting step's inputs are the only limit on the owner's token: the
        # repositories --list-repos prints, and contents:read and no other
        # permission. A text check, because the steps run only in Actions.
        workflow = (ROOT / ".github" / "workflows" / "pins.yml").read_text()
        self.assertEqual(owner_token_narrowing_defects(workflow), [])
        # Negative controls: each way of widening the token is reported.
        widened = {
            "no repositories": ("          repositories: ${{ steps.repos.outputs.repos }}\n", ""),
            "a second permission": ("          permission-contents: read\n",
                                    "          permission-contents: read\n"
                                    "          permission-pull-requests: write\n"),
            "no permission": ("          permission-contents: read\n", ""),
            "write access": ("permission-contents: read", "permission-contents: write"),
            "another owner": ("          owner: ${{ matrix.owner }}\n          repositories",
                              "          owner: metacraft-labs\n          repositories"),
            "an echo that hides a failed listing": (
                '          repos="$(python3 -I tools/check-pins.py --list-repos --owner "$OWNER")"\n'
                '          echo "repos=$repos"',
                '          echo "repos=$(python3 -I tools/check-pins.py --list-repos --owner "$OWNER")"'),
            "a listing that may fail": ("        id: repos\n",
                                        "        id: repos\n        continue-on-error: true\n"),
        }
        # Each mutation is applied inside the `remote` job only: other jobs
        # mint tokens of their own (the Windows pin prerelease build narrows
        # its token to contents:read too), and the lines must be unique
        # where they are changed, not across the workflow.
        remote = workflow_job(workflow, "remote")
        for why, (old, new) in widened.items():
            with self.subTest(why):
                self.assertEqual(remote.count(old), 1, old)
                mutated = workflow.replace(remote, remote.replace(old, new))
                self.assertNotEqual(owner_token_narrowing_defects(mutated), [], why)

    def test_each_owner_gets_its_own_token(self):
        # The workflow mints one token per owner; a pin is checked with its
        # owner's token, handed to gh and nix only through the environment.
        spec = importlib.util.spec_from_file_location("check_pins", ROOT / "tools" / "check-pins.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        saved = dict(os.environ)
        self.addCleanup(lambda: (os.environ.clear(), os.environ.update(saved)))
        for name in [k for k in os.environ if k.startswith("GH_TOKEN") or k == "NIX_CONFIG"]:
            del os.environ[name]
        os.environ.update(GH_TOKEN="fallback", GH_TOKEN_AGENT_HARBOR="harbor")
        env = module.token_environment("agent-harbor")
        self.assertEqual(env["GH_TOKEN"], "harbor")
        self.assertEqual(env["NIX_CONFIG"], "access-tokens = github.com=harbor")
        env = module.token_environment("metacraft-labs")
        self.assertEqual(env["GH_TOKEN"], "fallback")
        os.environ["NIX_CONFIG"] = "sandbox = true"
        env = module.token_environment("agent-harbor")
        self.assertEqual(env["NIX_CONFIG"], "sandbox = true\naccess-tokens = github.com=harbor")
        del os.environ["GH_TOKEN"], os.environ["NIX_CONFIG"]
        env = module.token_environment("metacraft-labs")
        self.assertNotIn("GH_TOKEN", env)
        self.assertNotIn("NIX_CONFIG", env)

    def test_an_empty_directory_is_a_usage_error(self):
        code, _ = self.run_with()
        self.assertEqual(code, 2)


RQ_REV = "c2fef08f8516c4406955273867616467f1852cb6"
RQ_HASH = "sha256-1TU8R4koGsivH6Jm9DsaK5EPM1LwF5KptLuHLENVBj0="
RQ_REF = f"github:metacraft-labs/runquota/{RQ_REV}?narHash={RQ_HASH}"
REPROBUILD = {**GOOD, "tool": "reprobuild", "owner": "metacraft-labs", "repo": "reprobuild",
              "derived": {"runquota-src": RQ_REF}}


class PinRelease(unittest.TestCase):
    """`pinRelease`: the archive hashes setup-reprobuild holds the pin
    prerelease to. Each case runs the real check-pins.py on real files."""

    REV = "0123456789abcdef0123456789abcdef01234567"
    RECORD = {"commit": REV, "linux-x86_64": "a" * 64, "windows-x86_64": "b" * 64,
              "windows-aarch64": "c" * 64}

    def pin(self, **extra):
        return {**GOOD, "tool": "reprobuild", "owner": "metacraft-labs", "repo": "reprobuild",
                "rev": self.REV, "version": "0.2.38", "kind": "agents-commit",
                "derived": {"runquota-src": RQ_REF}, **extra}

    def run_with(self, **files):
        return CheckPins.run_with(self, **files)

    def test_a_record_of_the_pinned_commit_passes(self):
        code, out = self.run_with(reprobuild=self.pin(pinRelease=self.RECORD))
        self.assertEqual(code, 0, out)
        # Control: the same pin without a record passes too (the route is
        # then closed, which is not an error).
        code, out = self.run_with(reprobuild=self.pin())
        self.assertEqual(code, 0, out)

    def test_a_record_of_another_commit_fails(self):
        code, out = self.run_with(reprobuild=self.pin(pinRelease={**self.RECORD, "commit": "f" * 40}))
        self.assertEqual(code, 1, out)
        self.assertIn("pinRelease.commit", out)

    def test_a_record_without_a_commit_or_a_hash_fails(self):
        for record in [{"linux-x86_64": "a" * 64}, {"commit": self.REV}]:
            with self.subTest(record=record):
                code, out = self.run_with(reprobuild=self.pin(pinRelease=record))
                self.assertEqual(code, 1, out)

    def test_an_unknown_platform_or_a_malformed_hash_fails(self):
        for record in [{**self.RECORD, "darwin-aarch64": "c" * 64},
                        {**self.RECORD, "linux-x86_64": "A" * 64},
                        {**self.RECORD, "linux-x86_64": "a" * 63}]:
            with self.subTest(record=record):
                code, out = self.run_with(reprobuild=self.pin(pinRelease=record))
                self.assertEqual(code, 1, out)

    def test_another_tool_may_not_carry_a_record(self):
        code, out = self.run_with(demo={**GOOD, "pinRelease": self.RECORD})
        self.assertEqual(code, 1, out)
        self.assertIn("pinRelease is only for the tools", out)

    def test_a_key_the_bash_reader_matches_must_occur_once(self):
        # install-pin-release.sh finds `"linux-x86_64"` with a regular
        # expression; a second occurrence anywhere in the file could be the
        # one it reads.
        text = json.dumps(self.pin(pinRelease=self.RECORD, attrs={"linux-x86_64": "x"}))
        code, out = self.run_with(reprobuild=text)
        self.assertEqual(code, 1, out)
        self.assertIn("'linux-x86_64' occurs 2 times", out)

    def test_the_platforms_are_printed_for_update_pin(self):
        for tool, want in [("reprobuild", "linux-x86_64 windows-x86_64 windows-aarch64"), ("nix", "")]:
            done = subprocess.run([sys.executable, "-I", str(ROOT / "tools" / "check-pins.py"),
                                    "--pin-release-platforms", tool], capture_output=True, text=True)
            self.assertEqual((done.returncode, done.stdout.strip()), (0, want), done.stderr)


def flake_lock(runquota_src=None, **nodes):
    """A flake.lock whose root input `runquota-src` is `runquota_src` (a node
    name, a follows path, or None for absent), with `nodes` beside it. The
    default locks RunQuota at RQ_REV, as reprobuild 44152a6d's lock does."""
    default = {"runquota-src": {
        "inputs": {"nixpkgs": ["runquota-src", "nixos-modules", "nixpkgs-unstable"]},
        "locked": {
            "lastModified": 1795995401, "narHash": RQ_HASH, "owner": "metacraft-labs",
            "repo": "runquota", "rev": RQ_REV, "type": "github"},
        "original": {
            "owner": "metacraft-labs", "ref": "agents", "repo": "runquota", "type": "github"}}}
    inputs = {} if runquota_src is None else {"runquota-src": runquota_src}
    return {"nodes": {"root": {"inputs": inputs}, **default, **nodes},
            "root": "root", "version": 7}


class Derived(unittest.TestCase):
    """`derived`: the locked references of a pinned tool's flake inputs, read
    from its flake.lock at `rev` (tools/check-pins.py, DERIVED). The drift
    cases run the real script with --flake-lock, the offline twin of what
    --remote does with the fetched tree's flake.lock."""

    def run_with(self, pin, lock=None, *extra):
        with tempfile.TemporaryDirectory() as tmp:
            pins = pathlib.Path(tmp)
            shutil.copy(ROOT / "pins" / "pin.schema.json", pins)
            (pins / f"{pin['tool']}.json").write_text(json.dumps(pin))
            args = []
            if lock is not None:
                (pins / "flake.lock.fixture").write_text(
                    lock if isinstance(lock, str) else json.dumps(lock))
                args = ["--flake-lock", f"{pin['tool']}={pins / 'flake.lock.fixture'}"]
            done = subprocess.run(
                [sys.executable, "-I", str(ROOT / "tools" / "check-pins.py"),
                  "--pins-dir", str(pins), *args, *extra], capture_output=True, text=True)
            return done.returncode, done.stdout + done.stderr

    def derive(self, tool, lock):
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "flake.lock"
            path.write_text(json.dumps(lock))
            done = subprocess.run(
                [sys.executable, "-I", str(ROOT / "tools" / "check-pins.py"),
                  "--derive", tool, str(path)], capture_output=True, text=True)
            return done.returncode, done.stdout, done.stderr

    def test_the_real_reprobuild_pin_carries_runquota_src(self):
        pin = json.loads((ROOT / "pins" / "reprobuild.json").read_text())
        self.assertRegex(
            pin["derived"]["runquota-src"],
            r"^github:metacraft-labs/runquota/[0-9a-f]{40}\?narHash=sha256-")
        # Last key, so no line-oriented reader meets it before the pin's own
        # fields (see DERIVED in check-pins.py).
        self.assertEqual(list(pin)[-1], "derived")

    def test_a_derived_entry_matching_the_lock_passes(self):
        code, out = self.run_with(REPROBUILD, flake_lock("runquota-src"))
        self.assertEqual(code, 0, out)

    def test_a_wrong_rev_fails(self):
        pin = {**REPROBUILD, "derived": {"runquota-src": RQ_REF.replace(RQ_REV, "1" * 40)}}
        code, out = self.run_with(pin, flake_lock("runquota-src"))
        self.assertEqual(code, 1, out)
        self.assertIn("derived.runquota-src is", out)
        self.assertIn(f"locks '{RQ_REF}'", out)

    def test_a_wrong_nar_hash_fails(self):
        pin = {**REPROBUILD, "derived": {
            "runquota-src": RQ_REF.replace(RQ_HASH, "sha256-" + "A" * 43 + "=")}}
        code, out = self.run_with(pin, flake_lock("runquota-src"))
        self.assertEqual(code, 1, out)
        self.assertIn(f"locks '{RQ_REF}'", out)

    def test_another_repository_at_the_same_rev_fails(self):
        pin = {**REPROBUILD, "derived": {
            "runquota-src": RQ_REF.replace("/runquota/", "/runquota-fork/")}}
        code, out = self.run_with(pin, flake_lock("runquota-src"))
        self.assertEqual(code, 1, out)

    def test_a_missing_derived_field_fails_without_the_lock(self):
        pin = {k: v for k, v in REPROBUILD.items() if k != "derived"}
        code, out = self.run_with(pin)
        self.assertEqual(code, 1, out)
        self.assertIn("derived.runquota-src is missing", out)

    def test_an_empty_derived_object_fails(self):
        code, out = self.run_with({**REPROBUILD, "derived": {}})
        self.assertEqual(code, 1, out)
        self.assertIn("derived.runquota-src is missing", out)

    def test_an_extra_derived_key_fails_even_when_the_lock_has_it(self):
        # A key DERIVED does not list has no reader: refused, not carried.
        lock = flake_lock("runquota-src", **{"io-mon-src": {"locked": {
            "type": "github", "owner": "metacraft-labs", "repo": "io-mon",
            "rev": "2" * 40, "narHash": RQ_HASH}}})
        lock["nodes"]["root"]["inputs"]["io-mon-src"] = "io-mon-src"
        pin = {**REPROBUILD, "derived": {
            "runquota-src": RQ_REF,
            "io-mon-src": f"github:metacraft-labs/io-mon/{'2' * 40}?narHash={RQ_HASH}"}}
        code, out = self.run_with(pin, lock)
        self.assertEqual(code, 1, out)
        self.assertIn("derived.io-mon-src is not an input DERIVED lists", out)

    def test_a_tool_without_derived_inputs_may_not_carry_any(self):
        code, out = self.run_with({**GOOD, "derived": {"runquota-src": RQ_REF}})
        self.assertEqual(code, 1, out)
        self.assertIn("derived.runquota-src is not an input DERIVED lists for 'demo'", out)

    def test_the_value_must_be_a_locked_github_reference(self):
        for value in (f"github:metacraft-labs/runquota/agents?narHash={RQ_HASH}",
                      f"github:metacraft-labs/runquota/{RQ_REV}",
                      f"git+https://github.com/metacraft-labs/runquota?rev={RQ_REV}&narHash={RQ_HASH}",
                      {"rev": RQ_REV, "narHash": RQ_HASH}):
            with self.subTest(value=value):
                code, out = self.run_with({**REPROBUILD, "derived": {"runquota-src": value}})
                self.assertEqual(code, 1, out)

    def test_a_follows_or_absent_input_in_the_lock_fails(self):
        for lock in (flake_lock(["nixos-modules", "runquota-src"]), flake_lock(None)):
            with self.subTest(lock=lock["nodes"]["root"]):
                code, out = self.run_with(REPROBUILD, lock)
                self.assertEqual(code, 1, out)
                self.assertIn("has no root input 'runquota-src' of its own", out)

    def test_a_non_github_input_in_the_lock_fails(self):
        lock = flake_lock("runquota-src")
        lock["nodes"]["runquota-src"]["locked"] = {
            "type": "path", "path": "/src/runquota", "narHash": RQ_HASH}
        code, out = self.run_with(REPROBUILD, lock)
        self.assertEqual(code, 1, out)
        self.assertIn("is not a locked github input", out)

    def test_an_unreadable_lock_fails(self):
        code, out = self.run_with(REPROBUILD, "{not json")
        self.assertEqual(code, 1, out)
        self.assertIn("cannot read", out)

    def test_derive_prints_what_update_pin_writes(self):
        code, out, err = self.derive("reprobuild", flake_lock("runquota-src"))
        self.assertEqual((code, json.loads(out)), (0, {"runquota-src": RQ_REF}), err)
        code, out, err = self.derive("demo", {"not": "a lock"})
        self.assertEqual((code, json.loads(out)), (0, {}), err)
        code, out, err = self.derive("reprobuild", flake_lock(None))
        self.assertEqual(code, 1, out)
        self.assertIn("has no root input", err)

    def test_update_pin_writes_derived_from_the_fetched_tree(self):
        # The real update-pin.sh and check-pins.py, run against a copy of the
        # pins with a stand-in `nix` whose `flake prefetch --json` answers a
        # hash derived from the revision and a storePath whose flake.lock is
        # the fixture for that revision: `derived` must come from that lock,
        # move with the pin, be written last, and nothing else may change.
        self.assertIsNotNone(shutil.which("jq"), "update-pin.sh needs jq on PATH")
        other_rev, other_hash = "3" * 40, "sha256-" + "B" * 43 + "="
        with tempfile.TemporaryDirectory() as tmp:
            tmp = pathlib.Path(tmp)
            (tmp / "tools").mkdir()
            (tmp / "pins").mkdir()
            for name in ("update-pin.sh", "check-pins.py"):
                shutil.copy(ROOT / "tools" / name, tmp / "tools")
            shutil.copy(ROOT / "pins" / "pin.schema.json", tmp / "pins")
            real = json.loads((ROOT / "pins" / "reprobuild.json").read_text())
            # The prerelease of the pin's own rev, as a directory standing in
            # for `gh release download`; the record is its archives' hashes.
            release = tmp / "releases" / f"pin-{real['rev']}"
            release.mkdir(parents=True)
            sums, record = "", {"commit": real["rev"]}
            for platform, ext in (("linux-x86_64", "tar.gz"), ("windows-x86_64", "zip"),
                                  ("windows-aarch64", "zip")):
                name = f"reprobuild-{real['version']}-{platform}.{ext}"
                (release / name).write_bytes(platform.encode())
                record[platform] = hashlib.sha256(platform.encode()).hexdigest()
                sums += f"{record[platform]}  {name}\n"
            (release / "SHA256SUMS").write_text(sums)
            pin = {k: v for k, v in real.items() if k not in ("pinRelease", "derived")}
            pin.update(pinRelease=record, derived={"runquota-src": RQ_REF})
            pin_file = tmp / "pins" / "reprobuild.json"
            pin_file.write_text(json.dumps(pin, indent=2) + "\n")
            # The tree at the pin's own rev locks RQ_REF; any other rev locks
            # RunQuota at other_rev.
            for rev, lock in ((pin["rev"], flake_lock("runquota-src")),
                              (other_rev, flake_lock("runquota-src"))):
                if rev == other_rev:
                    lock["nodes"]["runquota-src"]["locked"].update(rev=other_rev, narHash=other_hash)
                (tmp / f"tree-{rev}").mkdir()
                (tmp / f"tree-{rev}" / "flake.lock").write_text(json.dumps(lock))
            (tmp / "tree-demo").mkdir()
            (tmp / "bin").mkdir()
            nix = tmp / "bin" / "nix"
            nix.write_text(textwrap.dedent(f"""\
                #!/usr/bin/env bash
                set -euo pipefail
                [ "$1 $2 $3" = "flake prefetch --json" ] || exit 64
                rev=${{4##*/}}
                case "$4" in
                  github:metacraft-labs/reprobuild/{pin["rev"]}) hash={pin["narHash"]} ;;
                  github:metacraft-labs/reprobuild/*) hash=sha256-{"C" * 43}= ;;
                  *) hash={GOOD["narHash"]}; rev=demo ;;
                esac
                printf '{{"hash": "%s", "storePath": "%s"}}\\n' "$hash" "{tmp}/tree-$rev"
                """))
            nix.chmod(0o755)
            env = {**os.environ, "PATH": f"{tmp / 'bin'}{os.pathsep}{os.environ['PATH']}",
                    "UPDATE_PIN_RELEASE_SOURCE": str(tmp / "releases")}

            def update(tool, rev, code=0):
                done = subprocess.run(["bash", str(tmp / "tools" / "update-pin.sh"), tool, rev],
                                      env=env, capture_output=True, text=True)
                self.assertEqual(done.returncode, code, done.stdout + done.stderr)
                return done.stdout + done.stderr

            before = pin_file.read_bytes()
            update("reprobuild", pin["rev"])
            self.assertEqual(pin_file.read_bytes(), before, "a re-run at the same rev must be a no-op")

            # The same rev with its prerelease gone keeps the record (it is
            # not re-read at an unchanged rev).
            shutil.move(str(release), str(tmp / "hidden"))
            update("reprobuild", pin["rev"])
            self.assertEqual(pin_file.read_bytes(), before)
            shutil.move(str(tmp / "hidden"), str(release))

            # A new rev whose prerelease is not published drops the record:
            # the old commit's hashes must not reach the new commit.
            update("reprobuild", other_rev)
            moved = json.loads(pin_file.read_text())
            self.assertEqual(moved["derived"], {
                "runquota-src": f"github:metacraft-labs/runquota/{other_rev}?narHash={other_hash}"})
            self.assertEqual(list(moved)[-1], "derived")
            self.assertNotIn("pinRelease", moved)
            moving = ("rev", "narHash", "derived", "pinRelease")
            self.assertEqual({k: v for k, v in moved.items() if k not in moving},
                {k: v for k, v in pin.items() if k not in moving})
            self.assertEqual((moved["rev"], moved["narHash"]), (other_rev, "sha256-" + "C" * 43 + "="))

            # Its prerelease published later: --pin-release records it.
            other = tmp / "releases" / f"pin-{other_rev}"
            shutil.copytree(release, other)
            done = subprocess.run(["bash", str(tmp / "tools" / "update-pin.sh"), "--pin-release",
                                    "reprobuild"], env=env, capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            recorded = json.loads(pin_file.read_text())
            self.assertEqual(recorded["pinRelease"], {**record, "commit": other_rev})
            self.assertEqual(list(recorded)[-2:], ["pinRelease", "derived"])

            # An archive its own SHA256SUMS disagrees with is not recorded.
            (other / f"reprobuild-{real['version']}-linux-x86_64.tar.gz").write_bytes(b"swapped")
            done = subprocess.run(["bash", str(tmp / "tools" / "update-pin.sh"), "--pin-release",
                                    "reprobuild"], env=env, capture_output=True, text=True)
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            self.assertIn("not recording it", done.stderr)
            self.assertEqual(json.loads(pin_file.read_text()), recorded)

            update("reprobuild", pin["rev"])
            self.assertEqual(pin_file.read_bytes(), before, "moving back must restore the file")

            # A tool DERIVED does not list loses a stale `derived` (written
            # here, after the runs above, whose closing check would refuse it).
            demo = tmp / "pins" / "demo.json"
            demo.write_text(json.dumps({**GOOD, "derived": {"runquota-src": RQ_REF}}, indent=2) + "\n")
            update("demo", GOOD["rev"])
            self.assertNotIn("derived", json.loads(demo.read_text()))

    def test_the_remote_job_has_a_derived_drift_negative_control(self):
        remote = workflow_job(WORKFLOW.read_text(), "remote")
        self.assertIn("Negative control: a derived reference that drifted from the lock fails",
                      remote)
        self.assertIn("grep -q 'derived.runquota-src is' \"$control/out\"", remote)


WORKFLOW = ROOT / ".github" / "workflows" / "pins.yml"


def workflow_job(workflow, job):
    """The text of the pins.yml job `job`, up to the next job."""
    start = workflow.index(f"\n  {job}:\n") + 1
    end = workflow.find("\n  ", start + 1)
    while end >= 0 and workflow[end + 3] in " #":
        end = workflow.find("\n  ", end + 1)
    return workflow[start:] if end < 0 else workflow[start:end]


def gate_script(workflow):
    """The Python `pins-gate` runs, exactly as the step's heredoc holds it."""
    step = workflow_step(workflow, "Every needed job passed")
    body = step[step.index("<<'PY'\n") + len("<<'PY'\n"):step.index("\n          PY")]
    return textwrap.dedent(body) + "\n"


class TokensOutliveLongBuilds(unittest.TestCase):
    """An installation token expires one hour after it is minted. In the jobs
    whose build can take longer, every step after the build must use the token
    minted after it, `steps.token_after_build`, and never the one minted
    before. Run 45687602690 failed because a step used the earlier token after
    a 65-minute build."""

    # job -> (the long build step's name, the fresh token's mint step's name)
    JOBS = {
        "reprobuild-package": (
            "Section 0: the pinned package builds",
            "Mint a fresh read token for the steps after the build",
        ),
        "windows-pin-release-build": (
            "Build the pinned commit from source",
            "Mint a fresh read token for the steps after the build",
        ),
    }

    @classmethod
    def setUpClass(cls):
        cls.workflow = WORKFLOW.read_text()

    def test_steps_after_the_build_use_the_token_minted_after_it(self):
        for job, (build, mint) in self.JOBS.items():
            with self.subTest(job=job):
                text = workflow_job(self.workflow, job)
                # A name with a colon is quoted in the YAML, so match the name
                # itself rather than the whole `- name:` line.
                build_at = text.index(build)
                mint_at = text.index(mint)
                self.assertLess(
                    build_at, mint_at, f"{job}: the fresh token is minted before the build")
                after = text[mint_at:]
                self.assertNotIn(
                    "steps.token.outputs.token", after,
                    f"{job}: a step after the build uses the token minted before it")
                self.assertIn(
                    "steps.token_after_build.outputs.token", after,
                    f"{job}: no step uses the fresh token")


class PinsGate(unittest.TestCase):
    """The `pins-gate` step's own Python, run on the `needs` context Actions
    would hand it. The script is executed as written in pins.yml, so a change
    to the gate is what these cases measure."""

    @classmethod
    def setUpClass(cls):
        cls.workflow = WORKFLOW.read_text()
        cls.script = gate_script(cls.workflow)

    def needs(self, codetracer=True, mac=("success", "confirmed"), nix=False,
              nix_jobs=("skipped", "skipped")):
        flags = {"pins": "true", "reprobuild": "false", "nix": str(nix).lower(),
                  "codetracer": str(codetracer).lower()}
        needs = {
            "changes": {"result": "success", "outputs": dict(flags, owners='["metacraft-labs"]')},
            "local": {"result": "success", "outputs": {}},
            "resolver-windows": {"result": "skipped", "outputs": {}},
            "remote": {"result": "success", "outputs": {}},
            "reprobuild-package": {"result": "skipped", "outputs": {}},
            "setup-reprobuild": {"result": "skipped", "outputs": {}},
            "nix-pin": {"result": nix_jobs[0], "outputs": {}},
            "setup-nix-pin": {"result": nix_jobs[1], "outputs": {}},
        }
        if mac is not None:
            result, outcome = mac
            needs["codetracer-mac-lock"] = {
                "result": result, "outputs": {} if outcome is None else {"outcome": outcome}}
        return needs

    def gate(self, needs):
        done = subprocess.run(
            [sys.executable, "-I", "-"], input=self.script, capture_output=True, text=True,
            env=dict(os.environ, NEEDS=json.dumps(needs)), check=False)
        return done.returncode, done.stdout + done.stderr

    def test_the_lock_job_is_in_the_gates_needs_and_runs_only_for_codetracer_changes(self):
        gate = workflow_job(self.workflow, "pins-gate")
        self.assertIn("        codetracer-mac-lock,\n", gate)
        job = workflow_job(self.workflow, "codetracer-mac-lock")
        self.assertIn("    if: ${{ needs.changes.outputs.codetracer == 'true' }}\n", job)
        self.assertIn("    uses: ./.github/workflows/codetracer-mac-lock.yml\n", job)
        # Exactly the four keys it declares; the rest of the repository's stay here.
        passed = ("CI_CLONE_APP_ID", "CI_CLONE_APP_PRIVATE_KEY", "CI_TOKEN_PROVIDER_APP_ID", "CI_TOKEN_PROVIDER_PRIVATE_KEY")
        self.assertIn("    secrets:\n" + "".join(f"      {name}: ${{{{ secrets.{name} }}}}\n" for name in passed), job)
        self.assertEqual(job.count("secrets."), len(passed))
        # Called with no inputs: it solves the pin and expects the solve to succeed.
        self.assertNotIn("    with:", job)
        self.assertNotIn("  # codetracer-mac-lock:", self.workflow)

    def test_a_solved_lock_passes(self):
        for outcome in ("confirmed", "produced"):
            with self.subTest(outcome):
                code, out = self.gate(self.needs(mac=("success", outcome)))
                self.assertEqual(code, 0, out)

    def test_every_other_outcome_fails_even_beside_a_successful_result(self):
        # The reusable workflow's result job fails on each of these; the gate
        # must not rely on that alone.
        for outcome in ("unsolvable", "failed-checks", "invalid-pin", "failed", "skipped",
                        "solved-unexpectedly", "unverified", "", None):
            for result in ("success", "failure"):
                with self.subTest(outcome=outcome, result=result):
                    code, out = self.gate(self.needs(mac=(result, outcome)))
                    self.assertEqual(code, 1, out)

    def test_a_failed_or_cancelled_job_fails_whatever_its_outcome(self):
        for result in ("failure", "cancelled"):
            with self.subTest(result):
                code, out = self.gate(self.needs(mac=(result, "confirmed")))
                self.assertEqual(code, 1, out)

    def test_a_skipped_lock_job_fails_a_codetracer_change(self):
        code, out = self.gate(self.needs(mac=("skipped", None)))
        self.assertEqual(code, 1, out)

    def test_a_codetracer_change_without_the_job_in_needs_fails(self):
        code, out = self.gate(self.needs(mac=None))
        self.assertEqual(code, 1, out)
        self.assertIn("not in needs", out)

    def test_an_unrelated_change_passes_with_the_lock_job_skipped(self):
        code, out = self.gate(self.needs(codetracer=False, mac=("skipped", None)))
        self.assertEqual(code, 0, out)

    def test_an_unrelated_change_does_not_accept_a_failed_lock_job(self):
        code, out = self.gate(self.needs(codetracer=False, mac=("failure", "failed")))
        self.assertEqual(code, 1, out)

    def test_a_nix_change_needs_both_nix_jobs_to_pass(self):
        gate = workflow_job(self.workflow, "pins-gate")
        for job in ("nix-pin", "setup-nix-pin"):
            self.assertIn(f"        {job},\n", gate)
            self.assertIn(f"    if: ${{{{ needs.changes.outputs.nix == 'true' }}}}\n",
                          workflow_job(self.workflow, job))
        code, out = self.gate(self.needs(nix=True, nix_jobs=("success", "success")))
        self.assertEqual(code, 0, out)
        for results in (("skipped", "success"), ("success", "skipped"),
                        ("failure", "success"), ("success", "failure")):
            with self.subTest(results):
                code, out = self.gate(self.needs(nix=True, nix_jobs=results))
                self.assertEqual(code, 1, out)

    def test_an_unrelated_change_passes_with_the_nix_jobs_skipped(self):
        code, out = self.gate(self.needs(nix=False, nix_jobs=("skipped", "skipped")))
        self.assertEqual(code, 0, out)
        code, out = self.gate(self.needs(nix=False, nix_jobs=("failure", "skipped")))
        self.assertEqual(code, 1, out)

    def test_the_fleet_comparison_is_outside_the_gate_and_arm64_linux_only_reports(self):
        gate = workflow_job(self.workflow, "pins-gate")
        self.assertNotIn("nix-fleet", gate)
        legs = workflow_job(self.workflow, "setup-nix-pin")
        self.assertIn("    continue-on-error: ${{ !matrix.gate }}\n", legs)
        legs_expected = (
            ("ubuntu-latest", "true"), ("macos-latest", "true"), ("ubuntu-24.04-arm", "false"))
        for os_name, gated in legs_expected:
            self.assertIn(f"          - os: {os_name}\n            gate: {gated}\n", legs)


def changes_script(workflow):
    """The shell the `changes` job's diff step runs, as pins.yml holds it."""
    step = workflow_step(workflow, "Which parts of the gate this change needs")
    body = step[step.index("        run: |\n") + len("        run: |\n"):]
    return textwrap.dedent(body)


# A stand-in for `gh api` on the two endpoints the CodeTracer proof reads: it
# answers from the JSON files a case writes into $FAKE_GH, and fails like gh
# does for any other request. Every call is logged.
FAKE_GH = r"""#!/usr/bin/env python3
import os, re, sys
d = os.environ["FAKE_GH"]
with open(os.path.join(d, "calls"), "a") as log:
    log.write(" ".join(sys.argv[1:]) + "\n")
url = sys.argv[2] if len(sys.argv) > 2 and sys.argv[1] == "api" else ""
m = re.match(r"repos/[^/]+/[^/]+/actions/workflows/pins\.yml/runs\?.*head_sha=([0-9a-f]{40})", url)
n = re.match(r"repos/[^/]+/[^/]+/actions/runs/(\d+)/jobs", url)
name = f"runs-{m.group(1)}.json" if m else f"jobs-{n.group(1)}.json" if n else None
if m and not all(q in url for q in ("event=pull_request", "status=success")):
    name = None
path = os.path.join(d, name) if name else None
if not path or not os.path.exists(path):
    print("gh: HTTP 404", file=sys.stderr); sys.exit(1)
sys.stdout.write(open(path).read())
"""


class ChangesJob(unittest.TestCase):
    """The `changes` job's shell, run as pins.yml holds it, on real Git
    histories: which parts of the gate each event and change needs, above all
    when the hosted Mac (`codetracer` flag) runs."""

    @classmethod
    def setUpClass(cls):
        cls.script = changes_script(WORKFLOW.read_text())

    def setUp(self):
        tmp = tempfile.mkdtemp(prefix="pins-changes-")
        self.addCleanup(shutil.rmtree, tmp)
        self.tmp = pathlib.Path(tmp)
        self.repo = self.tmp / "repo"
        self.gh = self.tmp / "gh"
        for d in (self.repo, self.gh, self.tmp / "bin", self.tmp / "runner"):
            d.mkdir()
        (self.tmp / "bin" / "gh").write_text(FAKE_GH)
        (self.tmp / "bin" / "gh").chmod(0o755)
        (self.tmp / "script.sh").write_text(self.script)
        self.git("init", "-q", "-b", "agents")
        self.base = self.commit({"pins/codetracer.json": "v1\n", "README.md": "readme\n"}, "base")

    def git(self, *args):
        env = dict(
            os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@example.com",
            GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@example.com")
        return subprocess.run(["git", "-C", str(self.repo), "-c", "commit.gpgsign=false", *args],
                              check=True, capture_output=True, text=True, env=env).stdout.strip()

    def commit(self, files, message):
        for name, text in files.items():
            path = self.repo / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
            self.git("add", name)
        self.git("commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD")

    def branch(self, files):
        """A branch off base carrying `files`, merged into base with a merge
        commit, as a pull request merges (and as its test merge looks):
        (branch head, merge commit)."""
        self.git("checkout", "-q", "-b", "feature", self.base)
        head = self.commit(files, "feature")
        self.git("checkout", "-q", "agents")
        self.git("merge", "-q", "--no-ff", "-m", "merge", head)
        return head, self.git("rev-parse", "HEAD")

    def prove(self, sha, jobs=None, run=7):
        """Record a successful pull_request run of pins.yml on `sha`."""
        jobs = {"codetracer-mac-lock / result": "success", "pins-gate": "success"} \
            if jobs is None else jobs
        (self.gh / f"runs-{sha}.json").write_text(json.dumps({"workflow_runs": [{"id": run}]}))
        (self.gh / f"jobs-{run}.json").write_text(json.dumps(
            {"jobs": [{"name": k, "conclusion": v} for k, v in jobs.items()]}))

    def run_changes(self, event, base="", dispatch=""):
        out = self.tmp / "runner" / "output"
        out.write_text("")
        env = dict(
            os.environ, EVENT=event, BASE=base, DISPATCH_CODETRACER=dispatch,
            GH_TOKEN="unused", GITHUB_REPOSITORY="metacraft-labs/metacraft-github-actions",
            GITHUB_OUTPUT=str(out), RUNNER_TEMP=str(self.tmp / "runner"),
            FAKE_GH=str(self.gh), PATH=f"{self.tmp / 'bin'}{os.pathsep}{os.environ['PATH']}")
        # Actions runs a `run:` step with no `shell:` as `bash -e {0}`.
        done = subprocess.run(["bash", "--noprofile", "--norc", "-e", str(self.tmp / "script.sh")],
                              cwd=self.repo, env=env, capture_output=True, text=True, check=False)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        flags = dict(line.split("=", 1) for line in out.read_text().splitlines())
        self.log = done.stdout + done.stderr
        self.nix = flags["nix"]
        return {k: flags[k] for k in ("pins", "reprobuild", "codetracer")}

    def gh_calls(self):
        calls = self.gh / "calls"
        return calls.read_text().splitlines() if calls.exists() else []

    NONE = {"pins": "false", "reprobuild": "false", "codetracer": "false"}
    CT = {"pins": "true", "reprobuild": "false", "codetracer": "true"}
    CT_PROVEN = {"pins": "true", "reprobuild": "false", "codetracer": "false"}
    EVERYTHING_BUT_CT = {"pins": "true", "reprobuild": "true", "codetracer": "false"}
    EVERYTHING = {"pins": "true", "reprobuild": "true", "codetracer": "true"}

    def test_a_pull_request_runs_the_mac_for_a_codetracer_change_only(self):
        self.branch({"pins/codetracer.json": "v2\n"})
        # The test merge's second parent is the pull request itself, so the
        # push-only proof must not apply here even though one exists.
        self.prove(self.git("rev-parse", "HEAD^2"))
        self.assertEqual(self.run_changes("pull_request", self.base), self.CT)
        self.assertEqual(self.gh_calls(), [])

    def test_each_codetracer_file_is_a_codetracer_change(self):
        names = (
            "pins/codetracer.json", ".github/workflows/codetracer-mac-lock.yml",
            "tools/codetracer-mac-lock.py")
        for name in names:
            with self.subTest(name):
                self.commit({name: f"changed {name}\n"}, name)
                flags = self.run_changes("pull_request", self.git("rev-parse", "HEAD^"))
                self.assertEqual(flags["codetracer"], "true")

    def test_the_nix_pin_setup_nix_and_the_checker_are_nix_changes(self):
        for index, name in enumerate(("pins/nix.json", "setup-nix/pinned-nix.sh",
                                      "setup-nix/action.yml", "tools/check-pins.py",
                                      "pins/pin.schema.json")):
            with self.subTest(name):
                self.git("checkout", "-q", "-b", f"nix-{index}", self.base)
                self.commit({name: f"changed {name}\n"}, name)
                self.run_changes("pull_request", self.base)
                self.assertEqual(self.nix, "true")
        self.git("checkout", "-q", "-b", "unrelated", self.base)
        self.commit({"pins/reprobuild.json": "v2\n", "README.md": "other\n"}, "unrelated")
        self.run_changes("pull_request", self.base)
        self.assertEqual(self.nix, "false")
        self.run_changes("schedule")
        self.assertEqual(self.nix, "true")

    def test_an_unrelated_pull_request_runs_nothing(self):
        self.branch({"README.md": "changed\n"})
        self.assertEqual(self.run_changes("pull_request", self.base), self.NONE)

    def test_a_reprobuild_pin_change_does_not_run_the_mac(self):
        self.branch({"pins/reprobuild.json": "{}\n"})
        self.assertEqual(
            self.run_changes("pull_request", self.base),
            {"pins": "true", "reprobuild": "true", "codetracer": "false"})

    def test_a_merge_push_proven_on_its_pull_request_skips_the_mac(self):
        head, _ = self.branch({"pins/codetracer.json": "v2\n"})
        self.prove(head)
        self.assertEqual(self.run_changes("push", self.base), self.CT_PROVEN)
        self.assertIn(f"proven by pull request run 7 on {head}", self.log)

    def test_a_merge_push_without_a_proof_runs_the_mac(self):
        # Positive controls for the skip above: each missing piece of the
        # proof runs the Mac.
        cases = {
            "no pull request run": None,
            "the lock job did not succeed": {
                "codetracer-mac-lock / result": "skipped", "pins-gate": "success"},
            "the lock job is absent": {"pins-gate": "success"},
            "the gate failed": {
                "codetracer-mac-lock / result": "success", "pins-gate": "failure"},
        }
        head, _ = self.branch({"pins/codetracer.json": "v2\n"})
        for why, jobs in cases.items():
            with self.subTest(why):
                for f in self.gh.iterdir():
                    f.unlink()
                if jobs is not None:
                    self.prove(head, jobs)
                self.assertEqual(self.run_changes("push", self.base), self.CT)
                self.assertNotEqual(self.gh_calls(), [])

    def test_a_merge_push_whose_files_differ_from_the_proven_branch_runs_the_mac(self):
        # The merge itself changed the pin (a conflict resolution, an amended
        # merge): the merged branch's proof is not about these bytes.
        head, _ = self.branch({"pins/codetracer.json": "v2\n"})
        self.prove(head)
        (self.repo / "pins/codetracer.json").write_text("v3\n")
        self.git("commit", "-q", "--amend", "-a", "--no-edit")
        self.assertEqual(self.run_changes("push", self.base), self.CT)
        self.assertEqual(self.gh_calls(), [])

    def test_a_direct_push_runs_the_mac(self):
        self.commit({"pins/codetracer.json": "v2\n"}, "direct")
        self.assertEqual(self.run_changes("push", self.base), self.CT)

    def test_an_unrelated_push_runs_nothing_and_asks_no_api(self):
        self.branch({"README.md": "changed\n"})
        self.assertEqual(self.run_changes("push", self.base), self.NONE)
        self.assertEqual(self.gh_calls(), [])

    def test_a_push_with_no_before_runs_the_mac_unless_proven(self):
        self.commit({"pins/codetracer.json": "v2\n"}, "direct")
        zero = "0" * 40
        self.assertEqual(self.run_changes("push", zero), self.EVERYTHING)
        self.git("reset", "-q", "--keep", self.base)
        head, _ = self.branch({"pins/codetracer.json": "v2\n"})
        self.prove(head)
        self.assertEqual(self.run_changes("push", zero), self.EVERYTHING_BUT_CT)

    def test_a_diff_that_fails_runs_everything(self):
        self.commit({"README.md": "changed\n"}, "readme")
        self.assertEqual(self.run_changes("pull_request", "f" * 40), self.EVERYTHING)

    def test_the_schedule_never_runs_the_mac(self):
        self.commit({"pins/codetracer.json": "v2\n"}, "direct")
        self.assertEqual(self.run_changes("schedule"), self.EVERYTHING_BUT_CT)

    def test_a_dispatch_runs_the_mac_only_when_its_input_asks(self):
        self.assertEqual(self.run_changes("workflow_dispatch", dispatch=""), self.EVERYTHING_BUT_CT)
        self.assertEqual(
            self.run_changes("workflow_dispatch", dispatch="false"), self.EVERYTHING_BUT_CT)
        self.assertEqual(self.run_changes("workflow_dispatch", dispatch="true"), self.EVERYTHING)

    def test_the_dispatch_input_and_the_api_permission_are_declared(self):
        workflow = WORKFLOW.read_text()
        trigger = workflow[workflow.index("on:\n"):workflow.index("\npermissions:\n")]
        self.assertIn("      codetracer-mac-lock:\n", trigger)
        self.assertIn("        type: boolean\n        default: false\n", trigger)
        job = workflow_job(workflow, "changes")
        self.assertIn("    permissions:\n      contents: read\n", job)
        self.assertIn("      actions: read\n", job)
        self.assertIn("          DISPATCH_CODETRACER: ${{ inputs.codetracer-mac-lock }}\n", job)



def step_script(workflow, name):
    """The shell a pins.yml step called `name` runs, as the workflow holds it."""
    step = workflow_step(workflow, name)
    body = step[step.index("        run: |\n") + len("        run: |\n"):]
    return textwrap.dedent(body)


# A stand-in for the few `nix` commands the reprobuild-cache job runs. It
# answers from $FAKE_NIX: `system` (the runner's system), `ref` (the flake
# reference `pins` evaluates to), `cached` (the store paths the cache holds,
# one per line), `locked-nixpkgs` (the only Nixpkgs it builds attic-client
# from). Every call is logged to `calls`, with the XDG_CONFIG_HOME it
# saw (nix reads its user nix.conf from there).
FAKE_NIX = r"""#!/usr/bin/env python3
import os, sys
d = os.environ["FAKE_NIX"]
args = sys.argv[1:]
with open(os.path.join(d, "calls"), "a") as log:
    log.write(" ".join(args) + " XDG_CONFIG_HOME=" + os.environ.get("XDG_CONFIG_HOME", "") + "\n")
read = lambda name: open(os.path.join(d, name)).read().strip()
if args[:2] == ["eval", "--raw"]:
    if args[2:] == ["--impure", "--expr", "builtins.currentSystem"]:
        print(read("system"), end="")
    elif args[2:] == ["--no-write-lock-file", ".#pins.reprobuild.flakeRef"]:
        print(read("ref"), end="")
    elif (len(args) == 5 and args[2:4] == ["--impure", "--expr"]
          and args[4].startswith('(builtins.fromJSON (builtins.readFile "')
          and args[4].endswith('")).rev')):
        import json
        path = args[4][len('(builtins.fromJSON (builtins.readFile "'):-len('")).rev')]
        print(json.load(open(path))["rev"], end="")
    elif len(args) == 3 and args[2].endswith(".outPath"):
        attr = args[2].split("#packages.", 1)[1].split(".")[1]
        print(f"/nix/store/{'a' * 32}-{attr}", end="")
    else:
        sys.exit(f"fake nix: unexpected eval {args}")
elif args[:2] == ["path-info", "--store"] and len(args) == 4:
    cached = read("cached").split() if os.path.exists(os.path.join(d, "cached")) else []
    if args[3] not in cached:
        print(f"error: path '{args[3]}' is not valid", file=sys.stderr)
        sys.exit(1)
    print(args[3])
elif args[:1] == ["build"] and args[-1] == read("locked-nixpkgs") + "#attic-client":
    print(os.path.join(d, "attic-client"))
else:
    sys.exit(f"fake nix: unexpected {args}")
"""

# A stand-in attic: logs each call with its XDG_CONFIG_HOME, and `login`
# writes the token where the real client does, $XDG_CONFIG_HOME/attic/config.toml.
FAKE_ATTIC = r"""#!/usr/bin/env python3
import os, sys
config = os.environ.get("XDG_CONFIG_HOME", "")
with open(os.path.join(os.environ["FAKE_NIX"], "attic-calls"), "a") as log:
    log.write(" ".join(sys.argv[1:]) + " XDG_CONFIG_HOME=" + config + "\n")
if sys.argv[1:2] == ["login"]:
    os.makedirs(os.path.join(config, "attic"), exist_ok=True)
    with open(os.path.join(config, "attic", "config.toml"), "w") as f:
        f.write("token = " + repr(sys.argv[-1]) + "\n")
"""


class ReprobuildCacheJob(unittest.TestCase):
    """The `reprobuild-cache` job publishes the pinned outputs to the
    organisation's Attic cache from runners that reach it. The hosted
    `reprobuild-package` job used to push instead; cache.metacraft-labs.com is
    a NetBird overlay address hosted runners cannot reach, so every push timed
    out (runs 45667796580, 45879841961) and, being continue-on-error, failed
    nothing. Its steps' shell runs here as written, against a stand-in nix."""

    PLAN = "Which pinned outputs the cache lacks"
    PUSH = "Push the missing outputs to the organisation cache"
    VERIFY = "The cache holds every pinned output"

    @classmethod
    def setUpClass(cls):
        cls.workflow = WORKFLOW.read_text()
        # workflow_job keeps the comment block that heads the next job.
        job = workflow_job(cls.workflow, "reprobuild-cache")
        cls.job = job[:job.find("\n  # ")] if "\n  # " in job else job
        cls.rev = json.loads((ROOT / "pins" / "reprobuild.json").read_text())["rev"]

    def setUp(self):
        tmp = tempfile.mkdtemp(prefix="pins-cache-")
        self.addCleanup(shutil.rmtree, tmp)
        self.tmp = pathlib.Path(tmp)
        self.nix = self.tmp / "nix-state"
        for d in (self.nix, self.tmp / "bin", self.tmp / "runner", self.nix / "attic-client" / "bin"):
            d.mkdir(parents=True)
        fakes = (
            (self.tmp / "bin" / "nix", FAKE_NIX),
            (self.nix / "attic-client" / "bin" / "attic", FAKE_ATTIC),
        )
        for path, text in fakes:
            path.write_text(text)
            path.chmod(0o755)
        (self.nix / "system").write_text("x86_64-linux\n")
        (self.nix / "ref").write_text(
            f"github:metacraft-labs/reprobuild/{self.rev}?narHash=sha256-x\n")
        # The only Nixpkgs the fake answers for: the fleet's locked one, so a
        # step that builds attic-client from the registry's `nixpkgs` fails.
        (self.nix / "locked-nixpkgs").write_text(
            json.loads((ROOT / "pins" / "nix.json").read_text())["fleet"]["nixpkgs"] + "\n")

    @staticmethod
    def out(attr):
        return f"/nix/store/{'a' * 32}-{attr}"

    def cache(self, *attrs):
        (self.nix / "cached").write_text("".join(self.out(a) + "\n" for a in attrs))

    def run_step(self, name, **env):
        script = self.tmp / "step.sh"
        script.write_text(step_script(self.workflow, name))
        output, summary = self.tmp / "runner" / "output", self.tmp / "runner" / "summary"
        output.write_text("")
        env = dict(
            os.environ, FAKE_NIX=str(self.nix), GITHUB_OUTPUT=str(output),
            GITHUB_STEP_SUMMARY=str(summary), RUNNER_TEMP=str(self.tmp / "runner"),
            # The checkout the steps run in, as the runner sets it: they
            # source refresh-build-auth/step-token-env.sh from it.
            GITHUB_WORKSPACE=str(ROOT),
            ATTIC_SUBSTITUTER="https://cache.example/c",
            PATH=f"{self.tmp / 'bin'}{os.pathsep}{os.environ['PATH']}", **env)
        done = subprocess.run(["bash", "--noprofile", "--norc", "-e", str(script)],
                              cwd=ROOT, env=env, capture_output=True, text=True, check=False)
        outputs = dict(line.split("=", 1) for line in output.read_text().splitlines())
        return done.returncode, done.stdout + done.stderr, outputs

    def plan(self, attrs="reprobuild repro-binary-cache", system="x86_64-linux"):
        return self.run_step(self.PLAN, SYSTEM=system, ATTRS=attrs)

    # -- the plan ----------------------------------------------------------

    def test_nothing_is_missing_when_the_cache_holds_every_output(self):
        self.cache("reprobuild", "repro-binary-cache")
        code, log, outputs = self.plan()
        self.assertEqual(code, 0, log)
        self.assertEqual(outputs["missing"], "")
        self.assertTrue(outputs["ref"].startswith(f"github:metacraft-labs/reprobuild/{self.rev}?"))

    def test_only_the_outputs_the_cache_lacks_are_missing(self):
        self.cache("reprobuild")
        code, log, outputs = self.plan()
        self.assertEqual(code, 0, log)
        self.assertEqual(outputs["missing"], "repro-binary-cache")
        self.cache()
        code, log, outputs = self.plan()
        self.assertEqual(outputs["missing"], "reprobuild repro-binary-cache")
        planned = (self.tmp / "runner" / "pin-cache-outs").read_text().split("\n")
        self.assertEqual(planned[:2], [
            f"reprobuild {self.out('reprobuild')}",
            f"repro-binary-cache {self.out('repro-binary-cache')}",
        ])

    def test_a_leg_on_the_wrong_system_fails(self):
        code, log, _ = self.plan(system="aarch64-darwin")
        self.assertEqual(code, 1, log)
        self.assertIn("this leg publishes aarch64-darwin but its runner is x86_64-linux", log)

    def test_the_plan_reads_the_pin_without_python(self):
        # The self-hosted macOS runners have no python3 on PATH: run
        # 45938970667's aarch64-darwin leg died in the plan with exit 127.
        code = [line for line in self.job.splitlines()
                if not line.lstrip().startswith("#")]
        self.assertEqual([line for line in code if "python" in line], [])

    def test_a_flake_reference_that_is_not_the_pinned_rev_fails(self):
        (self.nix / "ref").write_text("github:metacraft-labs/reprobuild/" + "0" * 40 + "?narHash=x\n")
        code, log, _ = self.plan()
        self.assertEqual(code, 1, log)
        self.assertIn("unexpected flakeRef", log)

    # -- the push ----------------------------------------------------------

    def test_only_the_missing_outputs_are_pushed_and_attic_config_stays_in_the_job(self):
        self.cache("reprobuild")
        self.assertEqual(self.plan()[0], 0)
        code, log, _ = self.run_step(
            self.PUSH, MISSING="repro-binary-cache", ATTIC_TOKEN="t0ken",
            ATTIC_CACHE="the-cache", ATTIC_ENDPOINT="https://cache.example/")
        self.assertEqual(code, 0, log)
        calls = (self.nix / "attic-calls").read_text().splitlines()
        config = f"XDG_CONFIG_HOME={self.tmp / 'runner' / 'attic-config'}"
        self.assertEqual(calls, [
            f"login --set-default pins https://cache.example/ t0ken {config}",
            f"push the-cache {self.out('repro-binary-cache')} {config}",
        ])
        # The token does not outlive the step on a persistent runner.
        self.assertFalse((self.tmp / "runner" / "attic-config").exists())
        # nix keeps the user nix.conf setup-nix wrote: only attic is pointed
        # at the job's attic configuration.
        calls = (self.nix / "calls").read_text().splitlines()
        nix_build = [c for c in calls if c.startswith("build ")]
        self.assertEqual(len(nix_build), 1, nix_build)
        self.assertNotIn("attic-config", nix_build[0])

    def test_a_failed_push_still_removes_the_attic_configuration(self):
        (self.nix / "attic-client" / "bin" / "attic").write_text(
            FAKE_ATTIC + 'if sys.argv[1:2] == ["push"]:\n    sys.exit(3)\n')
        self.cache("reprobuild")
        self.assertEqual(self.plan()[0], 0)
        code, log, _ = self.run_step(
            self.PUSH, MISSING="repro-binary-cache", ATTIC_TOKEN="t0ken",
            ATTIC_CACHE="the-cache", ATTIC_ENDPOINT="https://cache.example/")
        self.assertEqual(code, 3, log)
        self.assertFalse((self.tmp / "runner" / "attic-config").exists())

    # -- the verification --------------------------------------------------

    def test_the_job_passes_only_when_the_cache_holds_every_planned_output(self):
        self.cache()
        self.assertEqual(self.plan()[0], 0)
        code, log, _ = self.run_step(self.VERIFY, SYSTEM="x86_64-linux")
        self.assertEqual(code, 1, log)
        self.assertIn("does not hold reprobuild", log)
        self.cache("reprobuild")
        code, log, _ = self.run_step(self.VERIFY, SYSTEM="x86_64-linux")
        self.assertEqual(code, 1, log)
        self.assertIn("does not hold repro-binary-cache", log)
        self.cache("reprobuild", "repro-binary-cache")
        code, log, _ = self.run_step(self.VERIFY, SYSTEM="x86_64-linux")
        self.assertEqual(code, 0, log)
        summary = (self.tmp / "runner" / "summary").read_text()
        self.assertIn(self.out("repro-binary-cache"), summary)

    def test_an_empty_plan_fails_the_verification(self):
        code, log, _ = self.run_step(self.VERIFY, SYSTEM="x86_64-linux")
        self.assertEqual(code, 1, log)
        self.assertIn("no pinned outputs were planned", log)

    # -- the job's shape ---------------------------------------------------

    def test_it_runs_after_a_landed_reprobuild_change_never_on_a_pull_request(self):
        self.assertIn(
            "    if: ${{ (github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name"
            " == github.repository) && github.event_name != 'pull_request' && (github.ref == 'refs/heads/agents'"
            " || github.ref == 'refs/heads/dev') && needs.changes.outputs.reprobuild == 'true' }}\n",
            self.job)
        self.assertIn("    needs: [changes, local]\n", self.job)

    def test_each_leg_runs_on_a_self_hosted_runner_and_publishes_what_consumers_use(self):
        self.assertIn("    runs-on: ${{ matrix.runner }}\n", self.job)
        legs = {
            "x86_64-linux": ("[self-hosted, linux, x64, ephemeral, x86-64-v3]", "reprobuild repro-binary-cache"),
        }
        for system, (runner, attrs) in legs.items():
            with self.subTest(system):
                self.assertIn(
                    f"          - system: {system}\n            runner: {runner}\n"
                    f"            attrs: {attrs}\n", self.job)
        self.assertEqual(self.job.count("          - system: "), len(legs))
        for other in ("ubuntu-", "macos-1", "macos, arm64", "windows-20"):
            self.assertNotIn(other, self.job)

    def test_a_failure_is_visible_and_the_gate_does_not_wait_for_it(self):
        self.assertNotIn("continue-on-error:", self.job)
        gate = workflow_job(self.workflow, "pins-gate")
        self.assertNotIn("reprobuild-cache", gate)
        self.assertNotIn("reprobuild-cache", gate_script(self.workflow))

    def test_the_build_is_memory_bounded(self):
        build = step_script(self.workflow, "Build or substitute the missing outputs")
        self.assertIn("nix build --no-link --print-out-paths --max-jobs 1 --cores 4 ", build)

    def test_the_cache_is_read_with_a_failing_preflight_and_no_watch_store(self):
        self.assertIn("          substituter-preflight: fail\n", self.job)
        self.assertIn("          attic-token: ${{ secrets.ATTIC_TOKEN }}\n", self.job)
        self.assertNotIn("attic-cache:", self.job)

    def test_no_hosted_job_pushes_to_the_cache(self):
        package = workflow_job(self.workflow, "reprobuild-package")
        for word in ("attic push", "ATTIC_TOKEN", "continue-on-error:"):
            self.assertNotIn(word, package)


class PinArchivesOnlyByHand(unittest.TestCase):
    """No push, schedule or plain dispatch builds or publishes a pin archive.

    The jobs' own `if:` conditions, as pins.yml holds them, are evaluated for
    every way the workflow starts, with every archive missing.
    """

    FAMILIES = ("linux-pin-release", "windows-pin-release", "windows-arm64-pin-release")
    ASKED = "github.event_name == 'workflow_dispatch' && inputs.publish-pin-archives"

    def setUp(self):
        self.workflow = WORKFLOW.read_text()

    def condition(self, job):
        found = re.findall(r"^    if: \$\{\{ (.*) \}\}$", workflow_job(self.workflow, job), re.M)
        self.assertEqual(len(found), 1, f"{job} has {len(found)} conditions")
        return found[0]

    def holds(self, job, values):
        text = self.condition(job)
        python, end = [], 0
        token = re.compile(r"\s+|&&|\|\||==|!=|!(?!=)|[()]|'[^']*'|cancelled\(\)|[A-Za-z_][\w.-]*")
        while end < len(text):
            match = token.match(text, end)
            self.assertTrue(match, f"{job}: cannot read {text[end:]!r}")
            word, end = match.group(), match.end()
            if word in ("&&", "||", "!"):
                word = {"&&": " and ", "||": " or ", "!": " not "}[word]
            elif word == "cancelled()":
                word = "False"
            elif word.startswith("'"):
                word = word.lower()  # GitHub compares strings without case.
            elif re.match(r"[A-Za-z_]", word):
                value = values.get(word, "")
                word = repr(value.lower() if isinstance(value, str) else value)
            python.append(word)
        return bool(eval("".join(python), {"__builtins__": {}}))

    def needs(self, job):
        found = re.search(r"^    needs:\s*(\[[^\]]*\]|\S+)$", workflow_job(self.workflow, job), re.M)
        self.assertTrue(found, f"{job} needs nothing")
        return re.findall(r"[a-z0-9-]+", found.group(1))

    def started(self, event, ref, asked=False, fork=False, missing=FAMILIES, without_arm64=False):
        """The build and publish jobs that run, when `missing` archives are missing."""
        values = {
            "github.event_name": event, "github.ref": ref, "github.repository": "o/r",
            "github.event.pull_request.head.repo.full_name":
                ("x/r" if fork else "o/r") if event == "pull_request" else "",
            "inputs.publish-pin-archives": asked,
            "inputs.without-windows-arm64": without_arm64,
            "needs.changes.outputs.reprobuild": "true",
        }
        ran = set()
        for family in self.FAMILIES:
            for part in ("plan", "build", "publish"):
                job = f"{family}-{part}"
                # Without a status function a job needs every job it names.
                ready = all(values.get(f"needs.{n}.result", "success") == "success" for n in self.needs(job))
                runs = (ready or "cancelled()" in self.condition(job)) and self.holds(job, values)
                values[f"needs.{job}.result"] = "success" if runs else "skipped"
                if not runs:
                    continue
                if part == "plan":
                    # The worst answer a plan can give, whatever its script says.
                    answer = str(family in missing).lower()
                    values[f"needs.{job}.outputs.needed"] = answer
                    values[f"needs.{job}.outputs.publish"] = answer
                else:
                    ran.add(job)
        return ran

    def test_nothing_is_built_or_published_unasked(self):
        for ref in ("refs/heads/agents", "refs/heads/dev", "refs/heads/other"):
            for event in ("push", "schedule", "workflow_dispatch"):
                with self.subTest(event=event, ref=ref):
                    self.assertEqual(self.started(event, ref), set())

    def test_a_dispatch_that_asks_builds_and_publishes(self):
        linux = {"linux-pin-release-build", "linux-pin-release-publish"}
        everything = {f"{f}-{part}" for f in self.FAMILIES for part in ("build", "publish")}
        self.assertEqual(self.started("workflow_dispatch", "refs/heads/agents", True), linux)
        self.assertEqual(self.started("workflow_dispatch", "refs/heads/dev", True), everything)
        self.assertEqual(self.started("workflow_dispatch", "refs/heads/other", True), set())

    def test_a_dispatch_can_leave_out_windows_arm64(self):
        dev = "refs/heads/dev"
        arm64 = {"windows-arm64-pin-release-build", "windows-arm64-pin-release-publish"}
        everything = self.started("workflow_dispatch", dev, True)
        self.assertLess(arm64, everything)
        self.assertEqual(self.started("workflow_dispatch", dev, True, without_arm64=True), everything - arm64)
        # On its own the input asks for nothing.
        self.assertEqual(self.started("workflow_dispatch", dev, without_arm64=True), set())

    def test_the_windows_archives_are_built_on_hosted_machines(self):
        machines = {"windows-pin-release-build": "windows-2025", "windows-arm64-pin-release-build": "windows-11-arm"}
        for job, machine in machines.items():
            self.assertEqual(re.findall(r"^    runs-on: (.*)$", workflow_job(self.workflow, job), re.M), [machine])

    def test_the_linux_archive_is_built_on_a_hosted_machine_without_shared_caches(self):
        job = workflow_job(self.workflow, "linux-pin-release-build")
        self.assertEqual(re.findall(r"^    runs-on: (.*)$", job, re.M), ["ubuntu-24.04"])
        steps = job[job.index("    steps:\n"):]
        first = steps[:steps.index("\n      - ", steps.index("\n      - ") + 1)]
        self.assertIn("REPRO_CACHE_DISABLE=1", first)
        self.assertIn("REPRO_STORE_ROOT=", first)
        self.assertIn("GITHUB_ENV", first)
        self.assertNotIn("ATTIC", job)
        self.assertNotIn("substituters:", job)

    def test_only_the_job_that_pushes_holds_the_cache_upload_key(self):
        # Counted over the whole file, so a job's name or spelling cannot hide it.
        key = re.compile(r"secrets\W+ATTIC_TOKEN\b", re.I)
        uses = len(key.findall(self.workflow))
        self.assertGreater(uses, 0)
        self.assertEqual(len(key.findall(workflow_job(self.workflow, "reprobuild-cache"))), uses)
        # The key belongs to an environment that admits only `agents` and `dev`.
        self.assertIn("\n    environment: attic-push\n", workflow_job(self.workflow, "reprobuild-cache"))
        self.assertNotRegex(self.workflow, r"(?m)^\s*secrets\s*:\s*['\"]?inherit")
        self.assertNotRegex(self.workflow, r"(?i)toJSON\(\s*secrets\s*\)")

    def test_one_missing_archive_does_not_wait_for_the_others(self):
        for family in self.FAMILIES:
            with self.subTest(family):
                self.assertEqual(self.started("workflow_dispatch", "refs/heads/dev", True, missing=(family,)),
                                  {f"{family}-build", f"{family}-publish"})

    def test_a_pull_request_builds_linux_and_publishes_nothing(self):
        ref = "refs/pull/1/merge"
        self.assertEqual(self.started("pull_request", ref), {"linux-pin-release-build"})
        self.assertEqual(self.started("pull_request", ref, fork=True), set())

    def writers(self, workflow):
        """(job, line) for each grant of write access to contents, however it is written."""
        job, found = "(workflow)", []
        for line in workflow.splitlines():
            line = re.sub(r"(^|\s)#.*", "", line).rstrip()
            header = re.match(r"  ([A-Za-z0-9_-]+):$", line)
            job = header.group(1) if header else job
            for value in re.findall(r"contents[\"']?\s*:\s*[\"']?([^\s\"',}]*)", line):
                if value not in ("read", "none"):
                    found.append((job, line.strip()))
            if "write-all" in line:
                found.append((job, line.strip()))
        return found

    def test_every_job_that_can_write_a_release_must_be_asked(self):
        publish = [f"{f}-publish" for f in self.FAMILIES]
        self.assertCountEqual(self.writers(self.workflow), [(job, "contents: write") for job in publish])
        for job in publish:
            self.assertIn(self.ASKED, self.condition(job))
        self.assertIn("\npermissions:\n  contents: read\n", self.workflow)
        self.assertRegex(self.workflow, r"publish-pin-archives:\n +description: .*\n +type: boolean\n +default: false\n")
        # The one other workflow that writes contents runs only when called.
        others = {p.name for p in WORKFLOW.parent.glob("*.y*ml") if self.writers(p.read_text())}
        self.assertEqual(others, {"pins.yml", "release-tools.yml"})

    def test_the_writers_are_found_however_they_are_written(self):
        for grant in ("contents: write", 'contents: "write"', "contents: write # x", "'contents': write",
                      "permissions: { actions: read, contents: write }", "permissions: write-all",
                      "permission-contents: write"):
            with self.subTest(grant):
                self.assertEqual(len(self.writers(f"jobs:\n  a:\n    {grant}\n")), 1)
        self.assertEqual(self.writers("jobs:\n  a:\n    # contents: write\n    contents: read # x\n"), [])

    def test_the_linux_check_waits_for_an_archive(self):
        """A pushed pin whose prerelease has no archive yet is not a red check."""
        plan, build, publish = (f"needs.linux-pin-release-{p}" for p in ("plan", "build", "publish"))
        base = {f"{plan}.result": "success", f"{plan}.outputs.kind": "agents-commit",
                "needs.changes.outputs.reprobuild": "true", f"{publish}.result": "skipped"}
        for carried, build_result, needed, expected in (
                ("false", "skipped", "false", False), ("true", "skipped", "false", True),
                ("false", "success", "true", True), ("false", "failure", "true", False)):
            with self.subTest(carried=carried, build=build_result):
                values = dict(base, **{f"{plan}.outputs.carried": carried, f"{build}.result": build_result,
                                        f"{plan}.outputs.needed": needed})
                self.assertEqual(self.holds("linux-pin-release-check", values), expected)

    def test_the_linux_plan_publishes_only_when_asked(self):
        for family in self.FAMILIES:
            self.assertIn("          ASKED: ${{ " + self.ASKED + " }}\n",
                          workflow_job(self.workflow, f"{family}-plan"))
        job = workflow_job(self.workflow, "linux-pin-release-plan")
        script = textwrap.dedent(job[job.index("        run: |\n") + len("        run: |\n"):])
        pin = json.loads((ROOT / "pins" / "reprobuild.json").read_text())
        for event, asked, missing, expected in (
                ("push", "false", True, ("false", "false", "false")),
                ("schedule", "false", True, ("false", "false", "false")),
                ("workflow_dispatch", "false", True, ("false", "false", "false")),
                ("workflow_dispatch", "true", True, ("true", "true", "false")),
                ("pull_request", "false", True, ("true", "false", "false")),
                ("push", "false", False, ("false", "false", "true"))):
            if pin["kind"] == "release":
                self.skipTest("the pin is a release and has no prerelease")
            with self.subTest(event=event, asked=asked, missing=missing), tempfile.TemporaryDirectory() as tmp:
                asset = f"reprobuild-{pin['version']}-linux-x86_64.tar.gz"
                gh = pathlib.Path(tmp) / "gh"
                gh.write_text("#!/bin/sh\necho 'release not found' >&2\nexit 1\n" if missing else
                              "#!/bin/sh\ncase \"$2\" in\n"
                              f"view) printf '%s\\n' {asset} SHA256SUMS ;;\n"
                              f"download) echo '{'0' * 64}  {asset}' ;;\nesac\n")
                gh.chmod(0o755)
                output = pathlib.Path(tmp) / "output"
                done = subprocess.run(
                    ["bash", "-c", script], cwd=ROOT, text=True, capture_output=True,
                    env=dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}", EVENT=event, ASKED=asked,
                              GITHUB_REPOSITORY="o/r", GITHUB_OUTPUT=str(output), RUNNER_TEMP=tmp, GH_TOKEN=""))
                self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
                values = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertEqual((values["needed"], values["publish"], values["carried"]), expected)


NIX_GOOD = {
    "schema": 1, "tool": "nix", "owner": "NixOS", "repo": "nix",
    "rev": "f3f1c3c5b8ad91850e0f7c590cf177f7ab022024",
    "narHash": "sha256-" + "B" * 43 + "=",
    "flake": False, "version": "2.34.8", "kind": "tag",
    "fleet": {
        "nixpkgs": "github:NixOS/nixpkgs/" + "1" * 40 + "?narHash=sha256-" + "C" * 43 + "=",
        "attr": "nixVersions.stable",
    },
    "tarballs": {
        "x86_64-linux": "a" * 64, "aarch64-linux": "b" * 64, "aarch64-darwin": "c" * 64,
    },
    "installer": {
        "tag": "v3.25.0", "nix-installer-x86_64-linux": "d" * 64,
        "nix-installer-aarch64-linux": "e" * 64, "nix-installer-aarch64-darwin": "f" * 64,
    },
}


class NixPin(unittest.TestCase):
    """The Nix pin's own fields (pins/README.md, "The Nix pin"), locally."""

    run_with = CheckPins.run_with

    def load_module(self):
        spec = importlib.util.spec_from_file_location("check_pins", ROOT / "tools" / "check-pins.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def test_the_real_nix_pin_is_a_tagged_nix_with_fleet_and_tarballs(self):
        pin = json.loads((ROOT / "pins" / "nix.json").read_text())
        self.assertEqual((pin["owner"], pin["repo"], pin["kind"]), ("NixOS", "nix", "tag"))
        self.assertIs(pin["flake"], False)
        for system in ("x86_64-linux", "aarch64-linux", "aarch64-darwin"):
            self.assertRegex(pin["tarballs"][system], r"^[0-9a-f]{64}$")
        self.assertEqual(pin["fleet"]["attr"], "nixVersions.stable")

    def test_a_good_nix_pin_passes(self):
        code, out = self.run_with(nix=NIX_GOOD)
        self.assertEqual(code, 0, out)

    def test_the_real_nix_pin_names_a_tagged_installer_for_each_system(self):
        pin = json.loads((ROOT / "pins" / "nix.json").read_text())
        self.assertRegex(pin["installer"]["tag"], r"^v[0-9]+\.[0-9]+\.[0-9]+$")
        for system in ("x86_64-linux", "aarch64-linux", "aarch64-darwin"):
            self.assertRegex(pin["installer"][f"nix-installer-{system}"], r"^[0-9a-f]{64}$")

    def test_installer_tag_systems_and_hashes_are_checked(self):
        record = NIX_GOOD["installer"]
        bad = (
            {**record, "tag": "v3"},
            {**record, "tag": "latest"},
            {**record, "nix-installer-x86_64-linux": "D" * 64},
            {**record, "nix-installer-x86_64-linux": "d" * 63},
            {**record, "nix-installer-x86_64-darwin": "d" * 64},
            {k: v for k, v in record.items() if k != "nix-installer-aarch64-linux"},
            {k: v for k, v in record.items() if k != "tag"},
        )
        for installer in bad:
            with self.subTest(installer):
                code, out = self.run_with(nix={**NIX_GOOD, "installer": installer})
                self.assertEqual(code, 1, out)

    def test_an_installer_key_the_bash_reader_matches_must_occur_once(self):
        text = json.dumps(NIX_GOOD, indent=2)
        for key in ("tag", "nix-installer-x86_64-linux"):
            with self.subTest(key):
                bad = text.replace(f'"{key}":', f'"{key}": "x",\n    "{key}":', 1)
                self.assertNotEqual(bad, text)
                code, out = self.run_with(nix=bad)
                self.assertEqual(code, 1, out)
                self.assertIn(f"the key '{key}' occurs 2 times", out)

    def test_setup_nix_downloads_the_installer_the_checker_verifies(self):
        module = self.load_module()
        pin = json.loads((ROOT / "pins" / "nix.json").read_text())
        record = pin["installer"]
        for system in ("x86_64-linux", "aarch64-linux", "aarch64-darwin"):
            with self.subTest(system):
                done = subprocess.run(
                    ["bash", str(ROOT / "setup-nix" / "pinned-nix.sh"), "describe-installer"],
                    env=dict(os.environ, SETUP_NIX_SYSTEM=system,
                              SETUP_NIX_NIX_PIN=str(ROOT / "pins" / "nix.json")),
                    capture_output=True, text=True)
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual(done.stdout.split(), [
                    record["tag"], system, record[f"nix-installer-{system}"],
                    module.INSTALLERS["nix"].format(tag=record["tag"], system=system)])

    def test_the_nix_pin_needs_fleet_and_tarballs(self):
        for field in ("fleet", "tarballs", "installer"):
            with self.subTest(field):
                code, out = self.run_with(nix={k: v for k, v in NIX_GOOD.items() if k != field})
                self.assertEqual(code, 1, out)
                self.assertIn(f"nix must carry {field}", out)

    def test_another_tool_may_not_carry_fleet_or_tarballs(self):
        for field in ("fleet", "tarballs", "installer"):
            with self.subTest(field):
                code, out = self.run_with(demo={**GOOD, field: NIX_GOOD[field]})
                self.assertEqual(code, 1, out)
                self.assertIn(f"{field} is only for the tools", out)

    def test_every_system_setup_nix_installs_on_needs_a_tarball(self):
        for system in ("x86_64-linux", "aarch64-linux", "aarch64-darwin"):
            with self.subTest(system):
                tarballs = {k: v for k, v in NIX_GOOD["tarballs"].items() if k != system}
                code, out = self.run_with(nix={**NIX_GOOD, "tarballs": tarballs})
                self.assertEqual(code, 1, out)
                self.assertIn(f"tarballs has no {system}", out)
        code, out = self.run_with(nix={**NIX_GOOD, "tarballs": {
            **NIX_GOOD["tarballs"], "x86_64-darwin": "d" * 64}})
        self.assertEqual(code, 0, out)

    def test_tarball_hashes_and_systems_are_checked(self):
        bad = (
            {**NIX_GOOD["tarballs"], "x86_64-linux": "A" * 64},
            {**NIX_GOOD["tarballs"], "x86_64-linux": "a" * 63},
            {**NIX_GOOD["tarballs"], "riscv64-linux": "e" * 64},
            {},
        )
        for tarballs in bad:
            with self.subTest(tarballs):
                code, out = self.run_with(nix={**NIX_GOOD, "tarballs": tarballs})
                self.assertEqual(code, 1, out)

    def test_fleet_names_a_locked_nixpkgs_and_an_attribute(self):
        someone = "github:someone/nixpkgs/" + "1" * 40 + "?narHash=sha256-" + "C" * 43 + "="
        bad = (
            {**NIX_GOOD["fleet"], "nixpkgs": "github:NixOS/nixpkgs/nixos-26.05"},
            {**NIX_GOOD["fleet"], "nixpkgs": someone},
            {**NIX_GOOD["fleet"], "attr": "nixVersions stable"},
            {"nixpkgs": NIX_GOOD["fleet"]["nixpkgs"]},
            {**NIX_GOOD["fleet"], "extra": "x"},
            {**NIX_GOOD["fleet"], "ahead": {"of": "2.34.7"}},
            {**NIX_GOOD["fleet"], "ahead": {"of": "2.34.7", "reason": "because"}},
            {**NIX_GOOD["fleet"], "ahead": {"of": "stable", "reason": "a reason that says enough"}},
        )
        for fleet in bad:
            with self.subTest(fleet):
                code, out = self.run_with(nix={**NIX_GOOD, "fleet": fleet})
                self.assertEqual(code, 1, out)

    def fleet_problems(self, version, runs, source, of=None):
        """check_fleet for a pin of VERSION, the fleet running RUNS."""
        module = self.load_module()
        module.run = lambda cmd, env=None: subprocess.CompletedProcess(
            cmd, 0, json.dumps({"version": runs, "src": source}), "")
        fleet = dict(NIX_GOOD["fleet"])
        if of:
            fleet["ahead"] = {"of": of, "reason": "a reason that says enough"}
        return module.check_fleet("nix.json", {**NIX_GOOD, "version": version, "fleet": fleet}, None)

    def test_a_pin_ahead_of_the_fleet_names_the_version_the_fleet_runs(self):
        good, other = NIX_GOOD["narHash"], "sha256-" + "Z" * 43 + "="
        self.assertEqual(self.fleet_problems("2.35.5", "2.34.8", other, of="2.34.8"), [])
        self.assertEqual(self.fleet_problems("2.35.5", "2.34.8+1", other, of="2.34.8"), [])
        self.assertEqual(self.fleet_problems("2.34.8", "2.34.8", good), [])
        for case in (
            ("2.35.5", "2.34.8", other),            # ahead, and doesn't say so
            ("2.34.8", "2.34.8", other),            # another tree of the same version
            ("2.35.5", "2.35.5", good, "2.34.8"),   # the fleet has caught up
            ("2.35.5", "2.34.9", other, "2.34.8"),  # the fleet has moved elsewhere
            ("2.34.7", "2.34.8", other, "2.34.8"),  # behind, not ahead
            ("2.35.5", "2.35.5", good, "2.35.5"),   # not ahead at all
            ("2.9.1", "2.34.8", other, "2.34.8"),   # compared as numbers, not as text
        ):
            with self.subTest(case):
                self.assertTrue(self.fleet_problems(*case))

    def test_the_fleet_lock_holds_the_fleet_to_the_version_the_pin_is_ahead_of(self):
        module = self.load_module()
        locked = {"type": "github", "owner": "NixOS", "repo": "nixpkgs",
                  "rev": "2" * 40, "narHash": "sha256-" + "D" * 43 + "="}
        ahead = {**NIX_GOOD["fleet"], "ahead": {"of": "2.34.8", "reason": "a reason that says enough"}}
        schema = json.loads((ROOT / "pins" / "pin.schema.json").read_text())
        for version, fleet, runs, want in (
            ("2.34.8", NIX_GOOD["fleet"], "2.34.8", 0), ("2.35.5", NIX_GOOD["fleet"], "2.34.8", 1),
            ("2.35.5", ahead, "2.34.8", 0), ("2.35.5", ahead, "2.35.5", 1), ("2.35.5", ahead, "2.34.9", 1),
        ):
            with self.subTest((version, runs, want)), tempfile.TemporaryDirectory() as tmp:
                lock = pathlib.Path(tmp) / "flake.lock"
                (pathlib.Path(tmp) / "nix.json").write_text(
                    json.dumps({**NIX_GOOD, "version": version, "fleet": fleet}))
                lock.write_text(json.dumps({"root": "root", "nodes": {
                    "root": {"inputs": {"nixpkgs": "n"}}, "n": {"locked": locked}}}))
                module.run = lambda cmd, env=None: subprocess.CompletedProcess(cmd, 0, runs, "")
                out = io.StringIO()
                with contextlib.redirect_stdout(out):
                    # flake.lock lies beside the pin and isn't one (*.json).
                    code = module.check_fleet_lock(tmp, schema, lock)
                self.assertEqual(code, want, out.getvalue())

    def test_a_key_the_bash_reader_matches_must_occur_once(self):
        # setup-nix/pinned-nix.sh takes the first match; a repeated key in the
        # text (JSON keeps the last) would make it read another value.
        text = json.dumps(NIX_GOOD, indent=2)
        dups = (
            ("version", '"version": "2.34.7",\n  "version"'),
            ("x86_64-linux", '"x86_64-linux": "' + "f" * 64 + '",\n    "x86_64-linux"'),
            # pinned-nix.sh `nixpkgs` reads the first; the fallbacks build from it.
            ("nixpkgs", '"nixpkgs": "github:NixOS/nixpkgs/' + "e" * 40
              + '?narHash=sha256-' + "A" * 43 + '=",\n    "nixpkgs"'),
        )
        for key, dup in dups:
            with self.subTest(key):
                bad = text.replace(f'"{key}"', dup, 1)
                self.assertNotEqual(bad, text)
                code, out = self.run_with(nix=bad)
                self.assertEqual(code, 1, out)
                self.assertIn(f"the key '{key}' occurs 2 times", out)

    def test_tag_is_a_kind(self):
        code, out = self.run_with(demo={**GOOD, "version": "1.2.3", "kind": "tag"})
        self.assertEqual(code, 0, out)

    def test_a_public_owner_gets_no_app_token(self):
        with tempfile.TemporaryDirectory() as tmp:
            pins = pathlib.Path(tmp)
            shutil.copy(ROOT / "pins" / "pin.schema.json", pins)
            (pins / "nix.json").write_text(json.dumps(NIX_GOOD))
            (pins / "demo.json").write_text(json.dumps({**GOOD, "owner": "metacraft-labs"}))
            done = subprocess.run(
                [sys.executable, "-I", str(ROOT / "tools" / "check-pins.py"),
                  "--pins-dir", str(pins), "--list-owners"], capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(json.loads(done.stdout), ["metacraft-labs"])
        self.assertIn("NixOS", self.load_module().PUBLIC_OWNERS)
        nix_job = workflow_job(WORKFLOW.read_text(), "nix-pin")
        self.assertIn("--remote --owner NixOS", nix_job)
        self.assertNotIn("create-github-app-token", nix_job)

    def test_setup_nix_downloads_the_url_and_hash_the_checker_verifies(self):
        # Two readers of the same file: check-pins.py (TARBALLS) and
        # setup-nix's bash reader. They must name the same tarball.
        module = self.load_module()
        pin = json.loads((ROOT / "pins" / "nix.json").read_text())
        for system in sorted(pin["tarballs"]):
            with self.subTest(system):
                done = subprocess.run(
                    ["bash", str(ROOT / "setup-nix" / "pinned-nix.sh"), "describe"],
                    env=dict(os.environ, SETUP_NIX_SYSTEM=system,
                              SETUP_NIX_NIX_PIN=str(ROOT / "pins" / "nix.json")),
                    capture_output=True, text=True)
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertEqual(done.stdout.split(), [
                    pin["version"], system, pin["tarballs"][system],
                    module.TARBALLS["nix"].format(version=pin["version"], system=system)])

    def test_the_fleet_lock_follows_a_follows_path_to_nixpkgs(self):
        module = self.load_module()
        locked = {"type": "github", "owner": "NixOS", "repo": "nixpkgs",
                  "rev": "2" * 40, "narHash": "sha256-" + "D" * 43 + "="}
        lock = {"root": "root", "nodes": {
            "root": {"inputs": {"nixpkgs": ["nixos-2605"], "nixos-2605": "nixos-2605",
                                "deep": ["mid", "inner"], "mid": "mid"}},
            "nixos-2605": {"locked": locked},
            "mid": {"inputs": {"inner": ["nixos-2605"]}},
        }}
        self.assertEqual(module.resolve_input(lock, "nixpkgs"), {"locked": locked})
        self.assertEqual(module.resolve_input(lock, "deep"), {"locked": locked})
        self.assertIsNone(module.resolve_input(lock, "absent"))
        # A lock whose nixpkgs is not a locked github input fails before any
        # evaluation, so this needs no Nix.
        with tempfile.TemporaryDirectory() as tmp:
            bad = pathlib.Path(tmp) / "flake.lock"
            bad.write_text(json.dumps({"root": "root", "nodes": {
                "root": {"inputs": {"nixpkgs": "n"}}, "n": {"locked": {"type": "path"}}}}))
            done = subprocess.run(
                [sys.executable, "-I", str(ROOT / "tools" / "check-pins.py"),
                  "--fleet-lock", str(bad)], capture_output=True, text=True)
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            self.assertIn("is not a locked github input", done.stdout)


if __name__ == "__main__":
    unittest.main()
