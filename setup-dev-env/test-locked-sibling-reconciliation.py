#!/usr/bin/env python3
"""Real Git controls for leftover CI siblings on the repro.lock path.

On a self-hosted runner the directory beside the consumer outlives the job,
so a checkout found at a locked sibling's path may be any earlier job's, with
any Git configuration. Git honours a repository's own configuration: a
`core.fsmonitor` or hook runs a command, an `http.proxy` sees the job's
traffic. So in CI, inside the runner workspace, setup-dev-env removes what is
at the path without running Git in it, `repro develop` clones the locked
revision afresh, and the new checkout's HEAD must be that revision.

The fixture uses an actual local bare remote and checkouts; no Git or
credential process is mocked. Where `repro develop` itself is needed it is a
stand-in that clones the remote and checks out a revision, as the real one
materialises a locked sibling.
"""
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import threading
import unittest

ROOT = Path(__file__).resolve().parents[1]
PROXY_VARIABLES = ("http_proxy", "https_proxy", "all_proxy", "no_proxy")


class ProxyListener:
    """A TCP listener standing in for a proxy; records whatever connects."""

    def __init__(self, test):
        self.server = socket.socket()
        self.server.bind(("127.0.0.1", 0))
        self.server.listen(8)
        self.server.settimeout(0.2)
        self.port = self.server.getsockname()[1]
        self.seen = []
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()
        test.addCleanup(self.close)

    def serve(self):
        while not self.stop.is_set():
            try:
                connection, _ = self.server.accept()
            except OSError:
                continue
            with connection:
                connection.settimeout(2)
                try:
                    self.seen.append(connection.recv(200))
                except OSError:
                    self.seen.append(b"")

    def close(self):
        self.stop.set()
        self.thread.join()
        self.server.close()


class Fixture(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="locked-sibling-")
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.home = self.base / "home"
        self.home.mkdir()
        self.scope = self.base / "runner"
        self.scope.mkdir()
        self.consumer = self.scope / "consumer"
        self.consumer.mkdir()
        self.remote = self.base / "remote.git"
        self.seed = self.base / "seed"
        self.target = self.scope / "dependency"
        self.marker = self.base / "planted-command-ran"
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(("GIT_", "GH_", "GITHUB_", "SSH_", "RUNNER_"))
                    and k.lower() not in PROXY_VARIABLES}
        self.env.update(HOME=str(self.home), GIT_CONFIG_NOSYSTEM="1",
                        GIT_CONFIG_GLOBAL=os.devnull, GIT_TEMPLATE_DIR="",
                        GITHUB_ACTIONS="true", RUNNER_WORKSPACE=str(self.scope))
        self.git("init", "--bare", "-q", str(self.remote))
        self.git("init", "-q", str(self.seed))
        self.git("-C", str(self.seed), "config", "user.name", "Control")
        self.git("-C", str(self.seed), "config", "user.email", "control@example.invalid")
        self.git("-C", str(self.seed), "config", "commit.gpgsign", "false")
        self.git("-C", str(self.seed), "config", "core.hooksPath", str(self.home))
        self.commit("first")
        self.old = self.git("-C", str(self.seed), "rev-parse", "HEAD").strip()
        self.git("-C", str(self.seed), "remote", "add", "origin", self.remote.as_uri())
        self.git("-C", str(self.seed), "push", "-q", "origin", "HEAD:refs/heads/main")
        # What an earlier job left: a clone of the sibling, at an older commit.
        self.git("clone", "-q", "--branch", "main", self.remote.as_uri(), str(self.target))
        self.commit("second")
        self.new = self.git("-C", str(self.seed), "rev-parse", "HEAD").strip()
        self.git("-C", str(self.seed), "push", "-q", "origin", "HEAD:refs/heads/main")
        self.write_lock(self.remote.as_uri())

    def write_lock(self, url):
        (self.consumer / "repro.lock").write_text(
            'schema = "reprobuild.solved-graph-lock.v3"\n'
            'deps = [{ name = "dependency", url = "' + url +
            '", revision = "' + self.new + '" }]\n', encoding="utf-8")

    def git(self, *args):
        return subprocess.run(["git", *args], env=self.env, check=True,
                              capture_output=True, text=True).stdout

    def commit(self, value):
        (self.seed / "payload").write_text(value, encoding="utf-8")
        self.git("-C", str(self.seed), "add", "payload")
        self.git("-C", str(self.seed), "commit", "-qm", value)

    def library(self, call, *args):
        # As provision-siblings-from-lock.sh has it: the scoped Git credential
        # helpers loaded, then this library.
        command = ('source "$1/git-auth/scoped-git-auth.sh"; '
                   'source "$1/setup-dev-env/reconcile-locked-sibling.sh"; '
                   + call + ' "$2" dependency "$3" "$4"')
        return subprocess.run(["bash", "-c", command, "control", str(ROOT), *args],
                              env=self.env, capture_output=True, text=True, timeout=60)

    def reconcile(self, success, target=None, name=None):
        args = [str(self.consumer), self.new, str(target or self.target)]
        if name:
            command = ('source "$1/git-auth/scoped-git-auth.sh"; '
                       'source "$1/setup-dev-env/reconcile-locked-sibling.sh"; '
                       'reconcile_locked_sibling "$2" "$5" "$3" "$4"')
            result = subprocess.run(["bash", "-c", command, "control", str(ROOT), *args, name],
                                    env=self.env, capture_output=True, text=True, timeout=60)
        else:
            result = self.library("reconcile_locked_sibling", *args)
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result

    def verify(self, success):
        result = self.library("verify_locked_sibling", str(self.consumer), self.new,
                              str(self.target))
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result

    def develop(self, revision=None):
        """Stand-in for `repro develop --all`: a fresh clone at a revision."""
        self.git("clone", "-q", "--no-checkout", self.remote.as_uri(), str(self.target))
        self.git("-C", str(self.target), "checkout", "-q", "--detach", revision or self.new)

    def head(self, checkout=None):
        return self.git("-C", str(checkout or self.target), "rev-parse", "HEAD").strip()

    def assert_reason(self, result, reason):
        self.assertIn("setup-dev-env: locked sibling refusal reason=" + reason,
                      result.stderr)

    def plant_fsmonitor(self, checkout=None):
        """A core.fsmonitor command that records that it ran."""
        script = self.base / "fsmonitor"
        script.write_text('#!/bin/sh\necho "fsmonitor $*" >> "%s"\nexit 1\n' % self.marker)
        script.chmod(0o755)
        self.git("-C", str(checkout or self.target), "config", "core.fsmonitor", str(script))

    def assert_removed(self, result):
        self.assertFalse(self.target.exists() or self.target.is_symlink(), result.stderr)
        self.assertIn("setup-dev-env: locked sibling dependency: removed what an earlier "
                      "job left at " + str(self.target), result.stderr)


class LockedSiblingReconciliation(Fixture):
    def test_a_leftover_checkout_is_replaced_by_the_locked_revision(self):
        self.assertEqual(self.head(), self.old)
        (self.target / ".git" / "left-by-an-earlier-job").write_text("stale")
        result = self.reconcile(True)
        self.assert_removed(result)
        self.develop()
        self.verify(True)
        self.assertEqual(self.head(), self.new)
        self.assertFalse((self.target / ".git" / "left-by-an-earlier-job").exists())

    def test_a_planted_fsmonitor_never_runs(self):
        self.plant_fsmonitor()
        self.git("-C", str(self.target), "config", "core.hooksPath", str(self.base / "hooks"))
        result = self.library("reconcile_locked_sibling", str(self.consumer), self.new,
                              str(self.target))
        self.assertFalse(self.marker.exists(), self.marker.exists() and self.marker.read_text())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_removed(result)

    def test_a_leftover_already_at_the_locked_revision_is_replaced_too(self):
        # A checkout at the locked commit is no more this job's than any
        # other: its configuration and working tree are an earlier job's.
        self.git("-C", str(self.target), "fetch", "-q", "origin")
        self.git("-C", str(self.target), "checkout", "-q", "--detach", self.new)
        self.plant_fsmonitor()
        result = self.library("reconcile_locked_sibling", str(self.consumer), self.new,
                              str(self.target))
        self.assertFalse(self.marker.exists(), self.marker.exists() and self.marker.read_text())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_removed(result)

    def test_a_leftover_with_an_extra_commit_is_replaced_by_the_locked_revision(self):
        self.git("-C", str(self.target), "fetch", "-q", "origin")
        self.git("-C", str(self.target), "checkout", "-q", "--detach", self.new)
        self.git("-C", str(self.target), "-c", "user.name=Control", "-c",
                 "user.email=control@example.invalid", "-c", "commit.gpgsign=false",
                 "-c", "core.hooksPath=" + str(self.home), "commit", "--allow-empty",
                 "-qm", "extra")
        self.assertNotEqual(self.head(), self.new)
        result = self.reconcile(True)
        self.assert_removed(result)
        self.develop()
        self.verify(True)
        self.assertEqual(self.head(), self.new)

    def test_a_planted_http_proxy_is_not_honoured(self):
        listener = ProxyListener(self)
        url = "https://github.com/fixture/dependency"
        self.write_lock(url)
        self.git("-C", str(self.target), "remote", "set-url", "origin", url)
        self.git("-C", str(self.target), "config", "http.proxy",
                 "http://127.0.0.1:%d" % listener.port)
        result = self.library("reconcile_locked_sibling", str(self.consumer), self.new,
                              str(self.target))
        listener.close()
        self.assertEqual(listener.seen, [])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assert_removed(result)

    def test_develop_leaving_another_revision_is_refused(self):
        self.reconcile(True)
        self.develop(self.old)
        result = self.verify(False)
        self.assert_reason(result, "head-mismatch")

    def test_develop_leaving_no_checkout_of_its_own_is_refused(self):
        self.reconcile(True)
        parked = self.base / "parked"
        self.git("clone", "-q", self.remote.as_uri(), str(parked))
        self.target.symlink_to(parked, target_is_directory=True)
        self.assert_reason(self.verify(False), "develop-layout")
        self.target.unlink()
        self.assert_reason(self.verify(False), "develop-layout")

    def test_a_link_at_the_selected_path_is_removed_not_followed(self):
        parked = self.base / "parked"
        self.target.rename(parked)
        self.target.symlink_to(parked, target_is_directory=True)
        self.plant_fsmonitor(parked)
        result = self.reconcile(True)
        self.assert_removed(result)
        self.assertEqual(self.head(parked), self.old)
        self.assertEqual((parked / "payload").read_text(), "first")
        self.assertFalse(self.marker.exists())

    def test_outside_ci_nothing_is_touched(self):
        self.env.pop("GITHUB_ACTIONS")
        self.plant_fsmonitor()
        result = self.reconcile(True)
        self.assertEqual(result.stderr, "")
        self.assertEqual(self.head(), self.old)
        self.marker.unlink(missing_ok=True)
        self.verify(True)
        self.assertFalse(self.marker.exists())

    def test_a_consumer_outside_the_runner_workspace_refuses_without_touching(self):
        self.env["RUNNER_WORKSPACE"] = str(self.home)
        self.plant_fsmonitor()
        result = self.reconcile(False)
        self.assert_reason(result, "runner-scope")
        self.marker.unlink(missing_ok=True)
        self.assertEqual(self.head(), self.old)
        # Nothing was replaced there, so nothing is judged after develop.
        self.assertEqual(self.verify(True).stderr, "")

    def test_a_selected_path_elsewhere_is_refused_without_touching(self):
        elsewhere = self.scope / "nested" / "dependency"
        elsewhere.parent.mkdir()
        self.target.rename(elsewhere)
        result = self.reconcile(False, target=elsewhere)
        self.assert_reason(result, "checkout-location")
        self.assertEqual(self.head(elsewhere), self.old)
        # Beside the consumer, but under another name than the selected one.
        other = self.scope / "other"
        elsewhere.rename(other)
        result = self.reconcile(False, target=other)
        self.assert_reason(result, "checkout-location")
        self.assertEqual(self.head(other), self.old)

    def test_the_consumer_is_never_removed(self):
        (self.consumer / "work").write_text("the commit under test")
        result = self.reconcile(False, target=self.consumer, name="consumer")
        self.assert_reason(result, "checkout-location")
        self.assertEqual((self.consumer / "work").read_text(), "the commit under test")

    def test_the_lock_reader_takes_both_lock_layouts(self):
        # The layout reprobuild writes (codetracer's repro.lock since
        # 2dc82b868): `deps = [` alone, one inline table per line, a `#`
        # comment after the self entry, `]` alone; and the one-line layout.
        multi = self.base / "multi.lock"
        multi.write_text(
            'schema = "reprobuild.solved-graph-lock.v3"\n'
            'deps = [\n'
            '  { name = "consumer", self = "true", revision = "' + self.old + '" },\n'
            '  # The entry above is this repository itself.\n'
            '  { name = "dependency", url = "' + self.remote.as_uri() +
            '", revision = "' + self.new + '" }\n'
            ']\n', encoding="utf-8")
        for lock in (multi, self.consumer / "repro.lock"):
            for revision, expected in ((self.new, self.remote.as_uri() + "\n"), (self.old, None)):
                result = subprocess.run(
                    ["bash", "-c", 'source "$1"; locked_sibling_url "$2" dependency "$3"',
                     "control", str(ROOT / "setup-dev-env/reconcile-locked-sibling.sh"),
                     str(lock), revision], env=self.env, capture_output=True, text=True)
                if expected is None:
                    self.assertNotEqual(result.returncode, 0, (lock, result.stdout))
                else:
                    self.assertEqual(result.stdout, expected, (lock, result.stderr))


class ProvisionStep(Fixture):
    """The repro.lock provisioning script end to end, in CI: the leftover is
    removed before `repro develop --all`, and its result is checked after."""

    def setUp(self):
        super().setUp()
        self.bin = self.base / "bin"
        self.bin.mkdir()
        repro = self.bin / "repro"
        repro.write_text(
            '#!/usr/bin/env bash\nset -eu\n'
            'case "$*" in\n'
            '"develop --list --json") cat "$CONTROL_LIST" ;;\n'
            '"develop --all")\n'
            '  [ ! -e "$CONTROL_TARGET" ] || { echo "develop: path exists" >&2; exit 3; }\n'
            '  git clone -q --no-checkout "$CONTROL_REMOTE" "$CONTROL_TARGET"\n'
            '  git -C "$CONTROL_TARGET" checkout -q --detach "$CONTROL_DEVELOP_REVISION" ;;\n'
            '*) exit 91 ;;\nesac\n')
        repro.chmod(0o755)
        self.output = self.base / "output"
        self.env.update(PATH=str(self.bin) + os.pathsep + self.env["PATH"],
                        GITHUB_WORKSPACE=str(self.consumer),
                        GITHUB_REPOSITORY="metacraft-labs/consumer",
                        GITHUB_SHA="a" * 40, GITHUB_EVENT_NAME="workflow_dispatch",
                        RUNNER_TEMP=str(self.base), LOCK_STORE="committed",
                        GIT_AUTH_DIR=str(ROOT / "git-auth"), GH_TOKEN="",
                        GITHUB_OUTPUT=str(self.output),
                        GITHUB_ENV=str(self.base / "env"),
                        GITHUB_STEP_SUMMARY=str(self.base / "summary"),
                        SIBLING_STRATEGY="repro-lock", SIBLINGS_INPUT="",
                        CONTROL_REMOTE=self.remote.as_uri(),
                        CONTROL_TARGET=str(self.target),
                        CONTROL_DEVELOP_REVISION=self.new)

    def provision(self, state="develop"):
        listing = {"schemaId": "reprobuild.develop-list.v1", "exitCode": 0,
                   "repos": [{"name": "dependency", "backend": "committed-lock",
                              "revision": self.new, "path": str(self.target),
                              "state": state}],
                   "backends": [{"kind": "committed-lock", "reachable": True,
                                 "records": 1,
                                 "location": str(self.consumer / "repro.lock")}],
                   "errors": []}
        source = self.base / "list.json"
        source.write_text(json.dumps(listing, indent=2) + "\n")
        self.env["CONTROL_LIST"] = str(source)
        return subprocess.run(["bash", str(ROOT / "setup-dev-env/provision-siblings-from-lock.sh")],
                              cwd=self.consumer, env=self.env, capture_output=True,
                              text=True, timeout=120)

    def test_the_step_replaces_a_leftover_and_develop_clones_the_locked_revision(self):
        self.plant_fsmonitor()
        result = self.provision()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.head(), self.new)
        self.assertFalse(self.marker.exists())
        self.assertIn("removed what an earlier job left at " + str(self.target), result.stderr)

    def test_the_step_fails_when_develop_leaves_another_revision(self):
        self.env["CONTROL_DEVELOP_REVISION"] = self.old
        result = self.provision()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("reason=head-mismatch", result.stderr)
        self.assertIn("is not a checkout of its own at the locked revision", result.stderr)

    def test_a_pinned_row_is_left_to_clone_siblings(self):
        # Bulk develop skips a `pinned` row; only a declared one is cloned,
        # later, by clone-siblings. Its leftover is still removed.
        self.env["CONTROL_TARGET"] = str(self.base / "unused")
        result = self.provision(state="pinned")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(self.target.exists())



if __name__ == "__main__":
    unittest.main()
