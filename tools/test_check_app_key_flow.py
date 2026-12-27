#!/usr/bin/env python3
"""Tests for check-app-key-flow.py, with a mutation run.

    python3 test_check_app_key_flow.py            # the suite
    python3 test_check_app_key_flow.py --mutants  # the suite against each mutant; every one must be killed
"""

import contextlib
import importlib.util
import io
import os
import sys
import tempfile
import textwrap
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
CHK_PATH = os.path.join(HERE, "check-app-key-flow.py")
SHA = "a" * 40
SHA2 = "0123456789abcdef0123456789abcdef01234567"
CHK = None


def load(path):
    spec = importlib.util.spec_from_file_location("chk_under_test", path)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def write_tree(root, files):
    for rel, text in files.items():
        p = os.path.join(root, rel)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w") as f:
            f.write(textwrap.dedent(text))


def scan(files, callees=None, **kw):
    """Write `files` as a repository, run the checker over it, return the findings."""
    with tempfile.TemporaryDirectory() as root:
        write_tree(root, files)
        roots = {}
        for repo, tree in (callees or {}).items():
            d = os.path.join(root, "_callee", repo.replace("/", "_").replace("@", "_"))
            write_tree(d, tree)
            roots[repo.lower()] = d
        ck = CHK.Checker(root, roots, **kw)
        out = []
        for f in CHK.default_files(root):
            if "/_callee/" in f:
                continue
            out += ck.check_file(f, os.path.relpath(f, root))
        if ck.unreadable:
            out.append({"category": "UNREADABLE", "keys": []})
        return out


def wf(steps="", jobs_extra="", top=""):
    """A workflow with one job `j` whose steps are `steps` (indented YAML list items)."""
    return ("on: push\n" + textwrap.dedent(top) + "jobs:\n  j:\n    runs-on: x\n" +
            textwrap.indent(textwrap.dedent(jobs_extra), "    ") +
            "    steps:\n" + textwrap.indent(textwrap.dedent(steps), "      "))


def cats(findings):
    return sorted(f["category"] for f in findings)


MINT = """\
- id: t
  uses: actions/create-github-app-token@%s
  with:
    app-id: ${{ vars.CI_TOKEN_PROVIDER_APP_ID }}
    private-key: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}
    permission-contents: read
""" % SHA

CLEAN_CALLEE = """\
on:
  workflow_call:
    secrets:
      K_PRIVATE_KEY: {required: false}
      TOKEN: {required: false}
jobs:
  c:
    runs-on: x
    steps:
      - id: t
        uses: actions/create-github-app-token@%s
        with:
          app-id: ${{ vars.ID }}
          private-key: ${{ secrets.K_PRIVATE_KEY || secrets.TOKEN }}
      - run: echo ok
        env:
          GH_TOKEN: ${{ steps.t.outputs.token }}
""" % SHA

BAD_CALLEE = """\
on:
  workflow_call:
    secrets:
      K_PRIVATE_KEY: {required: false}
      TOKEN: {required: false}
jobs:
  c:
    runs-on: x
    steps:
      - run: ./mint.sh
        env:
          KEY: ${{ secrets.K_PRIVATE_KEY }}
          TOK: ${{ secrets.TOKEN }}
"""


def caller(secrets_block, uses="./.github/workflows/callee.yml"):
    return "on: push\njobs:\n  call:\n    uses: %s\n%s" % (uses, textwrap.indent(textwrap.dedent(secrets_block), "    "))


class Refuses(unittest.TestCase):
    """Every way a key can leave the minting step's input is refused."""

    def one(self, files, category, **kw):
        f = scan(files, **kw)
        self.assertIn(category, cats(f), f)
        return f

    def test_run(self):
        self.one({".github/workflows/a.yml": wf("- run: echo '${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}' > k\n")}, "run")

    def test_step_env_on_run_step(self):
        self.one({".github/workflows/a.yml": wf("- run: ./x\n  env:\n    K: ${{ secrets.GH_GOVERNANCE_APP_PRIVATE_KEY }}\n")},
                 "step-env:run")

    def test_job_env(self):
        self.one({".github/workflows/a.yml": wf("- run: ./x\n", jobs_extra="env:\n  K: ${{ secrets.APP_PRIVATE_KEY }}\n")},
                 "job-env")

    def test_workflow_env(self):
        self.one({".github/workflows/a.yml": wf("- run: ./x\n", top="env:\n  K: ${{ secrets.APP_PRIVATE_KEY }}\n")},
                 "workflow-env")

    def test_third_party_tag(self):
        self.one({".github/workflows/a.yml": wf("- uses: tibdex/github-app-token@v2.1.0\n  with:\n    app_id: ${{ secrets.APP_ID }}\n"
                                                "    private_key: ${{ secrets.NIX_FLAKE_UPDATE_PR_BOT_APP_PRIVATE_KEY }}\n")},
                 "with:third-party action")

    def test_third_party_even_pinned(self):
        self.one({".github/workflows/a.yml": wf("- uses: tibdex/github-app-token@%s\n  with:\n    private_key: ${{ secrets.APP_PRIVATE_KEY }}\n" % SHA2)},
                 "with:third-party action")

    def test_dispatch_workflow(self):
        self.one({".github/workflows/a.yml": wf("- uses: lidofinance/dispatch-workflow@v1\n  with:\n    app_id: ${{ secrets.APP_ID }}\n"
                                                "    app_private_key: ${{ secrets.APP_PRIVATE_KEY }}\n")},
                 "with:third-party action")

    def test_local_composite(self):
        self.one({".github/workflows/a.yml": wf("- uses: ./.github/actions/refresh-github-token\n  with:\n"
                                                "    private-key: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}\n")},
                 "with:local composite/action")

    def test_first_party_non_minter(self):
        self.one({".github/workflows/a.yml": wf("- uses: metacraft-labs/metacraft-github-actions/setup-dev-env@%s\n  with:\n"
                                                "    app-private-key: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}\n" % SHA)},
                 "with:first-party action")

    def test_github_owned_non_minter(self):
        self.one({".github/workflows/a.yml": wf("- uses: actions/github-script@%s\n  env:\n    K: ${{ secrets.APP_PRIVATE_KEY }}\n"
                                                "  with:\n    script: x\n" % SHA)},
                 "step-env:GitHub-owned action")

    def test_docker_action(self):
        self.one({".github/workflows/a.yml": wf("- uses: docker://alpine:3\n  with:\n    args: ${{ secrets.APP_PRIVATE_KEY }}\n")},
                 "with:docker action")

    def test_minter_by_tag(self):
        f = self.one({".github/workflows/a.yml": wf(MINT.replace(SHA, "v2"))}, "minter-not-pinned")
        self.assertIn("minter-not-pinned-key", cats(f))

    def test_minter_by_branch_without_key(self):
        self.one({".github/workflows/a.yml": wf("- uses: actions/create-github-app-token@main\n  with:\n    app-id: '1'\n")},
                 "minter-not-pinned")

    def test_refresh_build_auth_by_branch(self):
        self.one({".github/workflows/a.yml": wf("- uses: metacraft-labs/metacraft-github-actions/refresh-build-auth@dev\n  with:\n"
                                                "    private-key: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}\n    run: make\n")},
                 "minter-not-pinned-key")

    def test_minter_other_input(self):
        self.one({".github/workflows/a.yml": wf("- uses: actions/create-github-app-token@%s\n  with:\n"
                                                "    app-id: ${{ secrets.APP_PRIVATE_KEY }}\n    private-key: x\n" % SHA)},
                 "minter-other-input")

    def test_minter_step_env(self):
        self.one({".github/workflows/a.yml": wf(MINT + "  env:\n    K: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}\n")},
                 "step-env:GitHub-owned action")

    def test_minter_look_alikes(self):
        for uses in ("actions/create-github-app-token-fork@" + SHA, "evil/create-github-app-token@" + SHA,
                     "actions/create-github-app-token/sub@" + SHA, "actions/create-github-app-token@" + SHA[:39],
                     "actions/create-github-app-token@" + "A" * 40,
                     "metacraft-labs/metacraft-github-actions/refresh-build-authx@" + SHA):
            f = scan({".github/workflows/a.yml": wf(MINT.replace("actions/create-github-app-token@" + SHA, uses))})
            self.assertTrue(any(x["keys"] for x in f), (uses, f))

    def test_reusable_secret_callee_misuse(self):
        self.one({".github/workflows/a.yml": caller("secrets:\n  K_PRIVATE_KEY: ${{ secrets.APP_PRIVATE_KEY }}\n"),
                  ".github/workflows/callee.yml": BAD_CALLEE}, "reusable-secrets-callee-misuse")

    def test_reusable_renamed_secret_is_tainted(self):
        f = self.one({".github/workflows/a.yml": caller("secrets:\n  TOKEN: ${{ secrets.APP_PRIVATE_KEY }}\n"),
                      ".github/workflows/callee.yml": BAD_CALLEE.replace("K_PRIVATE_KEY", "UNUSED")},
                     "reusable-secrets-callee-misuse")
        self.assertTrue(any("TOKEN" in x["keys"] for x in f))

    def test_reusable_unresolvable(self):
        self.one({".github/workflows/a.yml": caller("secrets:\n  K: ${{ secrets.APP_PRIVATE_KEY }}\n",
                                                    "other/repo/.github/workflows/c.yml@v1")},
                 "reusable-secrets-unverified")

    def test_empty_callee_is_not_verified(self):
        self.one({".github/workflows/a.yml": caller("secrets:\n  K: ${{ secrets.APP_PRIVATE_KEY }}\n"),
                  ".github/workflows/callee.yml": "\n"}, "reusable-secrets-unverified")

    def test_inherit_callee_misuse(self):
        self.one({".github/workflows/a.yml": caller("secrets: inherit\n"),
                  ".github/workflows/callee.yml": BAD_CALLEE}, "reusable-secrets-callee-misuse")

    def test_inherit_unresolvable(self):
        self.one({".github/workflows/a.yml": caller("secrets: inherit\n", "other/repo/.github/workflows/c.yml@v1")},
                 "reusable-secrets-unverified")

    def test_nested_callee(self):
        mid = ("on:\n  workflow_call:\n    secrets:\n      TOKEN: {required: false}\njobs:\n  m:\n"
               "    uses: ./.github/workflows/callee.yml\n    secrets:\n      TOKEN: ${{ secrets.TOKEN }}\n")
        self.one({".github/workflows/a.yml": caller("secrets:\n  TOKEN: ${{ secrets.APP_PRIVATE_KEY }}\n",
                                                    "./.github/workflows/mid.yml"),
                  ".github/workflows/mid.yml": mid,
                  ".github/workflows/callee.yml": BAD_CALLEE.replace("K_PRIVATE_KEY", "UNUSED")},
                 "reusable-secrets-callee-misuse")

    def test_callee_minter_by_tag(self):
        self.one({".github/workflows/a.yml": caller("secrets:\n  K_PRIVATE_KEY: ${{ secrets.APP_PRIVATE_KEY }}\n"),
                  ".github/workflows/callee.yml": CLEAN_CALLEE.replace(SHA, "v2")}, "reusable-secrets-callee-misuse")

    def test_reusable_with(self):
        self.one({".github/workflows/a.yml": caller("with:\n  key: ${{ secrets.APP_PRIVATE_KEY }}\n")}, "reusable-with")

    def test_job_container_credentials(self):
        self.one({".github/workflows/a.yml": wf("- run: ./x\n", jobs_extra="container:\n  image: x\n  credentials:\n"
                                                "    username: u\n    password: ${{ secrets.APP_PRIVATE_KEY }}\n")},
                 "job-other:container")

    def test_step_if_value(self):
        self.one({".github/workflows/a.yml": wf("- run: ./x\n  if: secrets.APP_PRIVATE_KEY\n")}, "step-other:if")

    def test_composite_run_and_declaration(self):
        comp = ("name: c\ninputs:\n  private-key: {required: true}\nruns:\n  using: composite\n  steps:\n"
                "    - shell: bash\n      env:\n        K: ${{ inputs.private-key }}\n      run: ./mint.sh\n")
        f = self.one({".github/actions/c/action.yml": comp}, "composite-key-input")
        self.assertIn("step-env:run", cats(f))

    def test_composite_forwarding_to_minter_still_declares_key(self):
        comp = ("name: c\ninputs:\n  private-key: {required: true}\nruns:\n  using: composite\n  steps:\n"
                "    - uses: actions/create-github-app-token@%s\n      with:\n        private-key: ${{ inputs.private-key }}\n" % SHA)
        f = scan({".github/actions/c/action.yml": comp})
        self.assertEqual(cats(f), ["composite-key-input"])

    def test_key_name_variants(self):
        for ref in ("secrets.GH_APP_PEM", "secrets.deploy_app_key", "secrets['X_PRIVATE_KEY']",
                    'secrets["Y_PRIVATE_KEY"]', "secrets.ci_token_provider_private_key"):
            f = scan({".github/workflows/a.yml": wf("- run: echo ${{ %s }}\n" % ref)})
            self.assertIn("run", cats(f), ref)

    def test_wholesale_secrets(self):
        self.one({".github/workflows/a.yml": wf("- run: ./x\n  env:\n    ALL: ${{ toJSON(secrets) }}\n")},
                 "secrets-context-wholesale")
        self.one({".github/workflows/a.yml": wf("- run: ./x\n  env:\n    K: ${{ secrets[format('{0}_KEY', 'X')] }}\n")},
                 "secrets-context-wholesale")

    def test_presence_then_value(self):
        self.one({".github/workflows/a.yml": wf("- run: ./x\n  env:\n"
                                                "    K: ${{ secrets.APP_PRIVATE_KEY != '' && secrets.APP_PRIVATE_KEY }}\n")},
                 "step-env:run")

    def test_exemption_is_exact(self):
        f = scan({".github/workflows/a.yml": wf("- run: echo ${{ secrets.GPG_PRIVATE_KEY }} ${{ secrets.GPG_PRIVATE_KEY_2 }}\n")},
                 not_app=["GPG_PRIVATE_KEY"])
        self.assertEqual([x["keys"] for x in f], [["secrets.GPG_PRIVATE_KEY_2"]])

    def test_extra_minter_still_needs_sha(self):
        m = dict(CHK.MINTERS)
        m["metacraft-labs/metacraft-github-actions/setup-dev-env"] = "app-private-key"
        f = scan({".github/workflows/a.yml": wf("- uses: metacraft-labs/metacraft-github-actions/setup-dev-env@dev\n  with:\n"
                                                "    app-private-key: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}\n")},
                 minters=m)
        self.assertIn("minter-not-pinned-key", cats(f))

    def test_minter_commit_not_in_reviewed_list(self):
        allowed = {"actions/create-github-app-token": {SHA2}}
        f = self.one({".github/workflows/a.yml": wf(MINT)}, "minter-commit-not-allowed", allowed_refs=allowed)
        self.assertIn("minter-not-pinned-key", cats(f))

    def test_unparseable_fails_closed(self):
        with tempfile.TemporaryDirectory() as root:
            write_tree(root, {".github/workflows/a.yml": "on: push\njobs:\n\tbad: [\n"})
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(CHK.main(["--repo-root", root]), 2)

    def test_cli_exit_status(self):
        with tempfile.TemporaryDirectory() as root:
            write_tree(root, {".github/workflows/a.yml": wf("- run: echo ${{ secrets.APP_PRIVATE_KEY }}\n")})
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(CHK.main(["--repo-root", root]), 1)


class Passes(unittest.TestCase):
    """First-party minting by commit, presence tests and ordinary secrets are not findings."""

    def none(self, files, **kw):
        f = scan(files, **kw)
        self.assertEqual(f, [])

    def test_create_github_app_token_by_sha(self):
        self.none({".github/workflows/a.yml": wf(MINT + "- run: gh api /user\n  env:\n    GH_TOKEN: ${{ steps.t.outputs.token }}\n")})

    def test_refresh_build_auth_by_sha(self):
        self.none({".github/workflows/a.yml": wf(
            "- uses: metacraft-labs/metacraft-github-actions/refresh-build-auth@%s\n  with:\n"
            "    app-id: ${{ secrets.CI_CLONE_APP_PRIVATE_KEY != '' && (secrets.CI_CLONE_APP_ID || vars.CI_CLONE_APP_ID) || vars.ID }}\n"
            "    private-key: ${{ secrets.CI_CLONE_APP_PRIVATE_KEY || secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}\n"
            "    repositories: a b\n    run: make\n" % SHA)})

    def test_presence_tests(self):
        self.none({".github/workflows/a.yml": wf(
            "- run: ./x\n  if: ${{ secrets.APP_PRIVATE_KEY != '' }}\n  env:\n"
            "    A: ${{ secrets.APP_PRIVATE_KEY != '' }}\n    B: ${{ '' == secrets.APP_PRIVATE_KEY }}\n"
            "    C: ${{ !secrets.APP_PRIVATE_KEY }}\n")})

    def test_ordinary_secrets(self):
        self.none({".github/workflows/a.yml": wf(
            "- run: echo ${{ secrets.GITHUB_TOKEN }} ${{ secrets.ATTIC_TOKEN }}\n  env:\n"
            "    A: ${{ secrets.AWS_SECRET_ACCESS_KEY }}\n    B: ${{ secrets.CI_TOKEN_PROVIDER_APP_ID }}\n")})

    def test_reusable_to_minting_callee(self):
        self.none({".github/workflows/a.yml": caller("secrets:\n  K_PRIVATE_KEY: ${{ secrets.APP_PRIVATE_KEY }}\n"),
                   ".github/workflows/callee.yml": CLEAN_CALLEE})

    def test_inherit_to_clean_callee(self):
        self.none({".github/workflows/a.yml": caller("secrets: inherit\n"),
                   ".github/workflows/callee.yml": CLEAN_CALLEE})

    def test_remote_callee_resolved(self):
        self.none({".github/workflows/a.yml": caller("secrets:\n  TOKEN: ${{ secrets.APP_PRIVATE_KEY }}\n",
                                                     "o/r/.github/workflows/c.yml@" + SHA)},
                  callees={"o/r@" + SHA: {".github/workflows/c.yml": CLEAN_CALLEE}})

    def test_text_without_expression(self):
        self.none({".github/workflows/a.yml": wf("- run: echo 'set secrets.APP_PRIVATE_KEY in the repo settings'\n")})

    def test_declared_non_app_key(self):
        self.none({".github/workflows/a.yml": wf("- uses: crazy-max/ghaction-import-gpg@v6\n  with:\n"
                                                 "    gpg_private_key: ${{ secrets.CODETRACER_AUR_GPG_PRIVATE_KEY }}\n")},
                  not_app=["CODETRACER_AUR_GPG_PRIVATE_KEY"])

    def test_extra_minter_by_sha(self):
        m = dict(CHK.MINTERS)
        m["metacraft-labs/metacraft-github-actions/setup-dev-env"] = "app-private-key"
        self.none({".github/workflows/a.yml": wf("- uses: metacraft-labs/metacraft-github-actions/setup-dev-env@%s\n  with:\n"
                                                 "    app-private-key: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}\n" % SHA)},
                  minters=m)

    def test_minter_commit_in_reviewed_list(self):
        self.none({".github/workflows/a.yml": wf(MINT)}, allowed_refs={"actions/create-github-app-token": {SHA, SHA2}})

    def test_local_minter_in_its_own_repo(self):
        self.none({".github/workflows/a.yml": wf("- uses: ./refresh-build-auth\n  with:\n"
                                                 "    private-key: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}\n")},
                  local_minters=[("./refresh-build-auth", "private-key")])

    def test_trusted_minter_implementation(self):
        comp = ("name: r\ninputs:\n  private-key: {required: true}\nruns:\n  using: composite\n  steps:\n"
                "    - uses: actions/github-script@%s\n      env:\n        K: ${{ inputs.private-key }}\n"
                "      with:\n        script: x\n" % SHA)
        self.none({"refresh-build-auth/action.yml": comp}, trusted_impl=["refresh-build-auth/action.yml"])

    def test_inherit_callee_with_ordinary_secrets(self):
        self.none({".github/workflows/a.yml": caller("secrets: inherit\n"),
                   ".github/workflows/callee.yml": "on: workflow_call\njobs:\n  c:\n    runs-on: x\n    steps:\n"
                                                   "      - run: echo ${{ secrets.GITHUB_TOKEN }}\n"})

    def test_reusable_cycle_terminates(self):
        f = scan({".github/workflows/a.yml": "on: workflow_call\njobs:\n  c:\n    uses: ./.github/workflows/a.yml\n"
                                             "    secrets:\n      K_PRIVATE_KEY: ${{ secrets.K_PRIVATE_KEY }}\n"})
        self.assertEqual(f, [])

    def test_cli_clean(self):
        with tempfile.TemporaryDirectory() as root:
            write_tree(root, {".github/workflows/a.yml": wf(MINT)})
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(CHK.main(["--repo-root", root]), 0)


# (name, old, new): each must be killed by the suite.
MUTANTS = [
    ("allow tags and branches for minters", 'SHA40 = re.compile(r"^[0-9a-f]{40}$")', 'SHA40 = re.compile(r".+")'),
    ("drop the workflow-level env check", 'self._refs_in(doc.get("env"), ("env",)', 'self._refs_in(None, ("env",)'),
    ("drop the job-level env check", 'if key in ("steps",):', 'if key in ("steps", "env"):'),
    ("drop the step-level env check", 'return "step-env:" + receiver_kind(uses, self.orgs), uses', "return None, uses"),
    ("drop the run check", 'return "run", uses', "return None, uses"),
    ("drop the with: check of other actions", 'return "with:" + receiver_kind(uses, self.orgs), uses', "return None, uses"),
    ("drop the reusable with: check", 'if key in ("steps",):', 'if key in ("steps", "with"):'),
    ("minter matched by owner only", "    if path in minters:\n",
     "    if path.split('/')[0] in {k.split('/')[0] for k in minters}:\n        return minters.get(path, 'private-key'), bool(SHA40.match(ref))\n    if path in minters:\n"),
    ("any input of a minter may carry the key", "return mi is not None and pinned and inp == mi", "return mi is not None and pinned"),
    ("secrets: inherit treated as safe", 'inherit = node.is_str() and node.text() == "inherit"', 'inherit = False'),
    ("unreadable callee passes", "        if callee is None:\n", "        if callee is None:\n            return out\n"),
    ("empty callee counts as verified", '        if cdoc is None or not cdoc.is_map() or cdoc.get("jobs") is None:', '        if cdoc is None and False:'),
    ("callee not checked", "inner = self.check_file(callee, callee, taint=passed,", "inner = [] and self.check_file(callee, callee, taint=passed,"),
    ("renamed secrets not tainted", "if not (KEY_NAME.search(name) or name.upper() in taint):", "if not KEY_NAME.search(name):"),
    ("case-sensitive key names", 'KEY_NAME = re.compile(r"(?i)(PRIVATE_KEY', 'KEY_NAME = re.compile(r"(PRIVATE_KEY'),
    ("bracket form ignored", r"""|\[\s*'(?P<sq>[^']+)'\s*\]|\[\s*\"(?P<dq>[^\"]+)\"\s*\])")
SECRETS_WORD""", r"""|(?P<sq>\0)(?P<dq>\0))")
SECRETS_WORD"""),
    ("wholesale secrets ignored", "wholesale = any(", "wholesale = False and any("),
    ("presence exemption too broad", "        if PRESENCE_AFTER.match(expr[m.end():]) or PRESENCE_BEFORE.search(expr[:m.start()]):\n            continue\n        keys.append(\"secrets.\"",
     "        if re.search(r\"(==|!=)\\s*''\", expr):\n            continue\n        keys.append(\"secrets.\""),
    ("non-App exemption by substring", "if name.upper() in not_app:", "if any(n in name.upper() for n in not_app):"),
    ("composite key declaration not refused", "                if not trusted:\n", "                if False:\n"),
    ("composite key inputs not tracked", "                input_keys.add(name)\n", "                pass\n"),
    ("unreadable files pass", "    if ck.unreadable:\n        return 2\n", "    if False:\n        return 2\n"),
    ("unpinned minter without a key passes", "if ref is not None and path in self.minters and not SHA40.match(ref):", "if False:"),
    ("reviewed-commit list ignored", "            ok = ref in allowed_refs[path]", "            ok = True"),
    ("job-level other fields ignored", "cat = {\"env\": \"job-env\", \"with\": \"reusable-with\"}.get(key, \"job-other:\" + key)",
     "cat = {\"env\": \"job-env\", \"with\": \"reusable-with\"}.get(key)\n                    if cat is None:\n                        continue"),
]


def run_suite(module, verbosity=1):
    global CHK
    CHK = module
    suite = unittest.TestSuite()
    for cls in (Refuses, Passes):
        suite.addTests(unittest.defaultTestLoader.loadTestsFromTestCase(cls))
    stream = io.StringIO() if verbosity == 0 else sys.stderr
    return unittest.TextTestRunner(stream=stream, verbosity=verbosity).run(suite)


def run_mutants():
    src = open(CHK_PATH).read()
    survived = 0
    with tempfile.TemporaryDirectory() as d:
        for name, old, new in MUTANTS:
            n = src.count(old)
            if n != 1:
                print("MUTANT %-45s BAD (anchor found %d times)" % (name, n))
                survived += 1
                continue
            p = os.path.join(d, "mutant.py")
            with open(p, "w") as f:
                f.write(src.replace(old, new))
            try:
                with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    r = run_suite(load(p), verbosity=0)
                killed = not r.wasSuccessful()
                detail = "%d failed, %d errors" % (len(r.failures), len(r.errors))
            except Exception as ex:  # a mutant that does not even load is killed
                killed, detail = True, "load error: %s" % ex
            print("MUTANT %-45s %s (%s)" % (name, "killed" if killed else "SURVIVED", detail))
            survived += 0 if killed else 1
    print("%d mutants, %d survived" % (len(MUTANTS), survived))
    return survived == 0


if __name__ == "__main__":
    if "--mutants" in sys.argv:
        r = run_suite(load(CHK_PATH), verbosity=0)
        if not r.wasSuccessful():
            print("the suite fails on the unmutated checker; mutants not run")
            sys.exit(1)
        sys.exit(0 if run_mutants() else 1)
    sys.exit(0 if run_suite(load(CHK_PATH), verbosity=2).wasSuccessful() else 1)
