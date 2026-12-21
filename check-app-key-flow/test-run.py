#!/usr/bin/env python3
"""Tests for check-app-key-flow/run.py, with a mutation run.

    python3 test-run.py            # the suite
    python3 test-run.py --mutants  # the suite against each mutant of run.py; every one must be killed

They run the real tools/check-app-key-flow.py (python3 with PyYAML) over
fixture repositories, through run.py's main() with the action's
environment, and read its exit status and its workflow commands.
"""

import importlib.util
import io
import json
import os
import sys
import tempfile
import textwrap
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
RUN_PATH = os.path.join(HERE, "run.py")
POLICY = os.path.join(HERE, "policy.json")
CHECKER = os.path.join(REPO, "tools", "check-app-key-flow.py")
RUN = None

REV2 = "7f91be6b9a76ee20dc4e031abee13879fe5adc3c"
V340 = "f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc"
V222 = "fee1f7d63c2ff003460e3d139729b119787bc349"
OTHER = "0123456789abcdef0123456789abcdef01234567"
SELF = "metacraft-labs/metacraft-github-actions"
SDE = "metacraft-labs/metacraft-github-actions/setup-dev-env"


def load(path):
    spec = importlib.util.spec_from_file_location("run_under_test", path)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def workflow(step):
    return textwrap.dedent("""\
        on: push
        jobs:
          j:
            runs-on: ubuntu-latest
            steps:
        """) + textwrap.indent(textwrap.dedent(step), " " * 6)


def setup_dev_env(ref):
    return workflow("""\
        - uses: %s@%s
          with:
            app-id: ${{ vars.CI_TOKEN_PROVIDER_APP_ID }}
            app-private-key: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}
            repositories: runquota
        """ % (SDE, ref))


def mint(ref):
    return workflow("""\
        - id: token
          uses: actions/create-github-app-token@%s
          with:
            client-id: Iv23linVdZiqmRzFNI5E
            private-key: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}
            repositories: runquota
            permission-contents: read
        """ % ref)


PLANTED = setup_dev_env("dev")


class Case(unittest.TestCase):
    def tree(self, files):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        for rel, text in files.items():
            p = os.path.join(d.name, rel)
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with open(p, "w") as f:
                f.write(text)
        return d.name

    def policy(self, **changes):
        with open(POLICY) as f:
            p = json.load(f)
        p.update(changes)
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        path = os.path.join(d.name, "policy.json")
        with open(path, "w") as f:
            json.dump(p, f)
        return path

    def check(self, files, mode="warn", repository="metacraft-labs/caller", policy_path=POLICY, **kw):
        root = self.tree(files) if isinstance(files, dict) else files
        out = io.StringIO()
        summary = os.path.join(self.tree({"s": ""}), "s")
        env = {
            "MCL_CHECK_MODE": mode, "MCL_CHECK_ROOT": root, "MCL_REPOSITORY": repository,
            "GITHUB_STEP_SUMMARY": summary,
        }
        kw.setdefault("checker", CHECKER)
        rc = RUN.main(env=env, out=out, policy_path=policy_path, **kw)
        with open(summary) as f:
            self.assertIn("check-app-key-flow: mode=", f.read())
        return rc, out.getvalue()


class Modes(Case):
    def test_warn_annotates_a_planted_key_and_never_fails(self):
        rc, out = self.check({".github/workflows/a.yml": PLANTED}, mode="warn")
        self.assertEqual(rc, 0, out)
        self.assertRegex(out, r"::warning file=[^,]*\.github/workflows/a\.yml,line=\d+,title=GitHub App key flow::")
        self.assertNotIn("::error", out)
        self.assertIn("mode=warn", out)

    def test_an_empty_mode_is_warn(self):
        rc, out = self.check({".github/workflows/a.yml": PLANTED}, mode="")
        self.assertEqual(rc, 0, out)
        self.assertIn("::warning ", out)

    def test_refuse_fails_on_a_planted_dev_key(self):
        rc, out = self.check({".github/workflows/a.yml": PLANTED}, mode="refuse")
        self.assertEqual(rc, 1, out)
        self.assertRegex(out, r"::error file=[^,]*\.github/workflows/a\.yml,line=\d+,")
        self.assertIn(SDE + "@dev", out)

    def test_refuse_passes_a_clean_tree(self):
        rc, out = self.check({".github/workflows/a.yml": mint(V340)}, mode="refuse")
        self.assertEqual(rc, 0, out)
        self.assertIn("findings=0 unreadable=0", out)

    def test_a_listed_repository_is_refused_whatever_the_input_says(self):
        listed = self.policy(refuse=["metacraft-labs/listed"])
        for mode in ("warn", "", "bogus"):
            rc, out = self.check(
                {".github/workflows/a.yml": PLANTED}, mode=mode,
                repository="metacraft-labs/Listed", policy_path=listed)
            self.assertEqual(rc, 1, (mode, out))
            self.assertIn("::error ", out)
        rc, out = self.check(
            {".github/workflows/a.yml": PLANTED}, mode="warn",
            repository="metacraft-labs/other", policy_path=listed)
        self.assertEqual(rc, 0, out)

    def test_this_repository_is_listed(self):
        self.assertIn(SELF, RUN.load_policy(POLICY)["refuse"])

    def test_an_unknown_mode_fails(self):
        rc, out = self.check({".github/workflows/a.yml": mint(V340)}, mode="block")
        self.assertEqual(rc, 1, out)
        self.assertIn("mode must be warn or refuse", out)

    def test_unreadable_yaml(self):
        files = {".github/workflows/a.yml": "jobs: [unclosed\n"}
        rc, out = self.check(files, mode="warn")
        self.assertEqual(rc, 0, out)
        self.assertRegex(out, r"::warning file=[^,]*a\.yml,title=GitHub App key flow::unreadable")
        rc, out = self.check(files, mode="refuse")
        self.assertEqual(rc, 1, out)

    def test_a_check_that_cannot_run(self):
        broken = os.path.join(self.tree({"c.py": "import yaml_that_is_not_installed\n"}), "c.py")
        for mode, want in (("warn", 0), ("refuse", 1)):
            rc, out = self.check({".github/workflows/a.yml": PLANTED}, mode=mode, checker=broken)
            self.assertEqual(rc, want, out)
            self.assertRegex(out, "the check did not run|the check gave no readable answer")

    def test_a_check_that_answers_nonsense(self):
        def fake(argv, **kw):
            class P:
                returncode, stdout, stderr = 0, "not json", ""
            return P()
        for mode, want in (("warn", 0), ("refuse", 1)):
            rc, out = self.check({".github/workflows/a.yml": PLANTED}, mode=mode, run=fake)
            self.assertEqual(rc, want, out)
            self.assertIn("no readable answer", out)

    def test_a_check_whose_exit_status_disagrees_with_its_findings(self):
        def fake(code, findings):
            def run(argv, **kw):
                class P:
                    returncode, stdout, stderr = code, json.dumps({"findings": findings, "unreadable": []}), ""
                return P()
            return run
        one = [{"file": "a.yml", "line": 1, "category": "run", "keys": ["secrets.K"]}]
        rc, out = self.check({}, mode="refuse", run=fake(1, []))
        self.assertEqual(rc, 1, out)
        self.assertIn("exited 1 without findings", out)
        rc, out = self.check({}, mode="refuse", run=fake(0, one))
        self.assertEqual(rc, 1, out)

    def test_a_broken_policy(self):
        bad = self.policy(minters={"actions/create-github-app-token": {"input": "private-key", "allowed": ["v3.4.0"]}})
        rc, out = self.check({".github/workflows/a.yml": mint(V340)}, mode="warn", policy_path=bad)
        self.assertEqual(rc, 0, out)
        self.assertIn("is not a full commit", out)
        rc, out = self.check({".github/workflows/a.yml": mint(V340)}, mode="refuse", policy_path=bad)
        self.assertEqual(rc, 1, out)

    def test_annotations_escape_workflow_command_text(self):
        def run(argv, **kw):
            class P:
                returncode, stderr = 1, ""
                stdout = json.dumps({
                    "findings": [{
                        "file": "a,b:c.yml", "line": 3, "category": "run",
                        "keys": ["secrets.K"], "detail": "50%\nnext::error::x",
                    }],
                    "unreadable": [],
                })
            return P()
        rc, out = self.check({}, mode="refuse", run=run)
        self.assertEqual(rc, 1)
        line = [x for x in out.splitlines() if x.startswith("::error file=")][0]
        self.assertIn("a%2Cb%3Ac.yml", line)
        self.assertIn("50%25%0Anext::error::x", line)
        self.assertEqual(len([x for x in out.splitlines() if x.startswith("::")]), 1)


class Minters(Case):
    def test_setup_dev_env_is_a_minter_only_at_a_listed_full_commit(self):
        policy = RUN.load_policy(POLICY)
        listed = policy["minters"][SDE]["allowed"]
        self.assertIn(REV2, listed)
        for ref in listed:
            rc, out = self.check({".github/workflows/a.yml": setup_dev_env(ref)}, mode="refuse")
            self.assertEqual(rc, 0, (ref, out))
        for ref in ("dev", "v1", "agents", REV2[:12], REV2.upper(), OTHER):
            rc, out = self.check({".github/workflows/a.yml": setup_dev_env(ref)}, mode="refuse")
            self.assertEqual(rc, 1, (ref, out))
            self.assertIn("::error ", out)

    def test_create_github_app_token_only_at_v3_4_0(self):
        rc, out = self.check({".github/workflows/a.yml": mint(V340)}, mode="refuse")
        self.assertEqual(rc, 0, out)
        for ref in ("v3.4.0", "v3", "v2", V222, OTHER):
            rc, out = self.check({".github/workflows/a.yml": mint(ref)}, mode="refuse")
            self.assertEqual(rc, 1, (ref, out))

    def test_refresh_build_auth_only_at_a_listed_full_commit(self):
        def step(ref):
            return workflow("""\
                - uses: metacraft-labs/metacraft-github-actions/refresh-build-auth@%s
                  with:
                    app-id: ${{ vars.CI_TOKEN_PROVIDER_APP_ID }}
                    private-key: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}
                    repositories: runquota
                    run: make
                """ % ref)
        rc, out = self.check({".github/workflows/a.yml": step(REV2)}, mode="refuse")
        self.assertEqual(rc, 0, out)
        for ref in ("dev", OTHER, "24155c68b2084a6fc60767c203e3d1d8505198ca"):
            rc, out = self.check({".github/workflows/a.yml": step(ref)}, mode="refuse")
            self.assertEqual(rc, 1, (ref, out))

    def test_local_minters_count_only_in_this_repository(self):
        files = {
            "refresh-build-auth/action.yml": textwrap.dedent("""\
                name: r
                inputs:
                  private-key: {required: true}
                runs:
                  using: composite
                  steps:
                    - uses: actions/github-script@f28e40c7f34bde8b3046d885e986cb6290c5673b
                      env:
                        KEY: ${{ inputs.private-key }}
                      with:
                        script: x
                """),
            ".github/workflows/a.yml": workflow("""\
                - uses: ./refresh-build-auth
                  with:
                    private-key: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}
                """),
        }
        rc, out = self.check(files, mode="refuse", repository=SELF)
        self.assertEqual(rc, 0, out)
        rc, out = self.check(files, mode="refuse", repository="metacraft-labs/caller")
        self.assertEqual(rc, 1, out)
        self.assertIn("composite", out)

    def test_policy_refuses_a_minter_at_anything_but_full_commits(self):
        for allowed in ([], ["v3.4.0"], [V340[:39]], [V340.upper()], "f418"):
            bad = self.policy(minters={"actions/create-github-app-token": {"input": "private-key", "allowed": allowed}})
            with self.assertRaises(RUN.PolicyError, msg=allowed):
                RUN.load_policy(bad)


class ThisRepository(Case):
    def test_this_repository_passes_in_refuse_mode(self):
        rc, out = self.check(REPO, mode="refuse", repository=SELF)
        self.assertEqual(rc, 0, out)
        self.assertIn("findings=0 unreadable=0", out)


MUTANTS = [
    ("warn fails on findings",
        'if mode == "refuse" and (findings or unreadable or problem):',
        "if findings or unreadable or problem:"),
    ("refuse passes", "        return 1\n    return 0", "        return 0\n    return 0"),
    ("refuse ignores a check that did not run",
        "(findings or unreadable or problem)", "(findings or unreadable)"),
    ("refuse ignores unreadable files",
        "(findings or unreadable or problem)", "(findings or problem)"),
    ("the list does not override the input",
        'if repository.lower() in policy.get("refuse", []):\n        return "refuse"',
        "if False:\n        pass"),
    ("an unknown mode warns",
        'mode = "warn" if requested.strip().lower() in ("", "warn") else "refuse"', 'mode = "warn"'),
    ("no allowed-ref",
        'args += ["--allowed-ref", "%s=%s" % (action, sha)]', "pass"),
    ("no extra-minter",
        'args += ["--extra-minter", "%s:%s" % (action, m["input"])]', "pass"),
    ("local minters everywhere",
        'if repository.lower() == self_["repository"]:', "if True:"),
    ("policy accepts any ref",
        "if not isinstance(sha, str) or not SHA40.match(sha):", "if not isinstance(sha, str):"),
    ("policy accepts no commits", "if not isinstance(allowed, list) or not allowed:",
        "if not isinstance(allowed, list):"),
    ("a failing exit without findings passes",
        "    if proc.returncode != 0 and not (findings or unreadable):", "    if False:"),
    ("no escaping", 'return str(s).replace("%", "%25").replace("\\r", "%0D").replace("\\n", "%0A")', "return str(s)"),
]


def run_suite(path):
    global RUN
    RUN = load(path)
    suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
    result = unittest.TextTestRunner(stream=io.StringIO(), verbosity=0).run(suite)
    return result.wasSuccessful()


def run_mutants():
    with open(RUN_PATH) as f:
        source = f.read()
    survived = 0
    with tempfile.TemporaryDirectory() as d:
        for name, old, new in MUTANTS:
            if source.count(old) != 1:
                print("MUTANT TARGET NOT FOUND (exactly once): %s" % name)
                survived += 1
                continue
            p = os.path.join(d, "run.py")
            with open(p, "w") as f:
                f.write(source.replace(old, new))
            try:
                ok = run_suite(p)
            except Exception:  # a mutant that does not even load is killed
                ok = False
            print("%s: %s" % ("SURVIVED" if ok else "killed", name))
            survived += ok
    print("%d mutants, %d survived" % (len(MUTANTS), survived))
    return survived == 0


if __name__ == "__main__":
    if "--mutants" in sys.argv:
        if not run_suite(RUN_PATH):
            print("the suite fails on the unmutated run.py; mutants not run")
            sys.exit(1)
        sys.exit(0 if run_mutants() else 1)
    RUN = load(RUN_PATH)
    unittest.main()
