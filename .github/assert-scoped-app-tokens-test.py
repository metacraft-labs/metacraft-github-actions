#!/usr/bin/env python3
"""Contract suite for .github/assert-scoped-app-tokens.py.

Each case writes a small tree of workflows, manifests and Markdown, runs the
real check on it and reads its verdict. The last cases run it on this
repository, as is and with each of its mints made unscoped again.

Run: python3 -I .github/assert-scoped-app-tokens-test.py
"""

import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
CHECK = HERE / "assert-scoped-app-tokens.py"


def run(root):
    done = subprocess.run([sys.executable, "-I", str(CHECK), str(root)],
                          capture_output=True, text=True, check=False)
    return done.returncode, done.stdout + done.stderr


def mint(*extra, ref="actions/create-github-app-token@v2", indent="      "):
    lines = [
        f"{indent}- id: token",
        f"{indent}  uses: {ref}",
        f"{indent}  with:",
        f"{indent}    app-id: ${{{{ vars.APP_ID }}}}",
        f"{indent}    private-key: ${{{{ secrets.APP_KEY }}}}",
        f"{indent}    owner: metacraft-labs",
    ]
    return "\n".join(lines + [f"{indent}    {line}" for line in extra]) + "\n"


def workflow(steps):
    return ("name: t\non: push\njobs:\n  j:\n    runs-on: ubuntu-latest\n    steps:\n"
            + steps + "      - run: echo done\n")


class Fixtures(unittest.TestCase):
    def setUp(self):
        self.root = pathlib.Path(tempfile.mkdtemp(prefix="scoped-app-tokens-"))
        self.addCleanup(shutil.rmtree, self.root)

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def verdict(self):
        return run(self.root)

    def test_an_unscoped_mint_fails_and_is_located(self):
        self.write(".github/workflows/w.yml", workflow(mint()))
        code, log = self.verdict()
        self.assertEqual(code, 1, log)
        self.assertIn("FAIL .github/workflows/w.yml:8: actions/create-github-app-token@v2 with"
                      " no permission-* input and no repositories", log)

    def test_a_mint_that_names_a_permission_passes(self):
        self.write(".github/workflows/w.yml", workflow(mint("permission-contents: read")))
        code, log = self.verdict()
        self.assertEqual(code, 0, log)

    def test_repositories_alone_do_not_scope_the_permissions(self):
        self.write(".github/workflows/w.yml", workflow(mint("repositories: a,b")))
        code, log = self.verdict()
        self.assertEqual(code, 1, log)
        self.assertIn("with repositories but no permission-* input", log)

    def test_an_empty_or_commented_permission_fails(self):
        for extra in ('permission-contents: ""', "permission-contents: ''",
                      "permission-contents:", "# permission-contents: read"):
            with self.subTest(extra):
                self.write(".github/workflows/w.yml", workflow(mint(extra)))
                self.assertEqual(self.verdict()[0], 1)

    def test_a_permission_in_another_step_does_not_count(self):
        other = "      - uses: some/action@v1\n        with:\n          permission-contents: read\n"
        self.write(".github/workflows/w.yml", workflow(mint() + other))
        self.assertEqual(self.verdict()[0], 1)

    def test_with_may_come_before_uses(self):
        def step(*extra):
            return ("      - id: token\n        with:\n          owner: metacraft-labs\n"
                    + "".join(f"          {line}\n" for line in extra)
                    + "        uses: actions/create-github-app-token@v2\n")
        self.write(".github/workflows/w.yml", workflow(step()))
        self.assertEqual(self.verdict()[0], 1)
        self.write(".github/workflows/w.yml", workflow(step("permission-contents: read")))
        self.assertEqual(self.verdict()[0], 0)

    def test_a_sha_pinned_quoted_mint_is_checked(self):
        ref = '"actions/create-github-app-token@fee1f7d63c2ff003460e3d139729b119787bc349" # v2.2.2'
        self.write(".github/workflows/w.yml", workflow(mint(ref=ref)))
        self.assertEqual(self.verdict()[0], 1)
        self.write(".github/workflows/w.yml", workflow(mint("permission-actions: read", ref=ref)))
        self.assertEqual(self.verdict()[0], 0)

    def test_a_composite_action_mint_is_checked(self):
        manifest = ("name: a\ndescription: d\nruns:\n  using: composite\n  steps:\n"
                    + mint(indent="    "))
        self.write("some-action/action.yml", manifest)
        code, log = self.verdict()
        self.assertEqual(code, 1, log)
        self.assertIn("FAIL some-action/action.yml:7:", log)

    def test_readme_examples_are_checked_where_callers_copy_them(self):
        readme = ("# x\n\nProse naming `actions/create-github-app-token@v2` is not a step.\n\n"
                  "```yaml\n" + mint(indent="") + "```\n")
        self.write("README.md", readme)
        code, log = self.verdict()
        self.assertEqual(code, 1, log)
        self.assertIn("FAIL README.md:7:", log)
        self.write("README.md", readme.replace(
            "owner: metacraft-labs", "owner: metacraft-labs\n    permission-contents: read"))
        self.assertEqual(self.verdict()[0], 0)

    def test_issue_records_are_not_examples(self):
        self.write("issues/2026-01-01-x.md", "```yaml\n" + mint(indent="") + "```\n")
        self.assertEqual(self.verdict()[0], 0)

    def test_other_actions_are_not_mints(self):
        self.write(".github/workflows/w.yml", workflow(
            "      - uses: actions/checkout@v5\n        with:\n          persist-credentials: false\n"))
        self.assertEqual(self.verdict()[0], 0)

    def test_a_missing_root_is_an_error(self):
        self.assertEqual(run(self.root / "missing")[0], 2)


class ThisRepository(unittest.TestCase):
    """The check holds on this repository, and fails when any one of its
    mints is made unscoped again: every `permission-*` line of that step is
    removed, the shape every mint here had before it was narrowed."""

    @classmethod
    def setUpClass(cls):
        listed = subprocess.run(["git", "ls-files", "-z", "--", "*.yml", "*.yaml", "*.md"],
                                cwd=ROOT, capture_output=True, text=True, check=True).stdout
        cls.files = [name for name in listed.split("\0") if name]

    def copy(self):
        root = pathlib.Path(tempfile.mkdtemp(prefix="scoped-app-tokens-repo-"))
        self.addCleanup(shutil.rmtree, root)
        for name in self.files:
            source = ROOT / name
            if source.is_file():
                target = root / name
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, target)
        return root

    def test_this_repository_passes(self):
        code, log = run(ROOT)
        self.assertEqual(code, 0, log)

    def test_restoring_any_unscoped_mint_fails(self):
        root = self.copy()
        mints = []
        for name in self.files:
            path = root / name
            if not path.is_file():
                continue
            lines = path.read_text().splitlines()
            for index, line in enumerate(lines):
                if re.match(r"^\s*(-\s+)?uses:\s*[\"']?actions/create-github-app-token@", line):
                    mints.append((name, index))
        self.assertGreaterEqual(len(mints), 15, mints)
        for name, index in mints:
            with self.subTest(f"{name}:{index + 1}"):
                path = root / name
                original = path.read_text()
                lines = original.splitlines(keepends=True)

                def indent(line):
                    return len(line) - len(line.lstrip(" "))

                # The step's keys sit at `column`; its `- ` one level out.
                stripped = lines[index].lstrip(" ")
                column = indent(lines[index])
                if stripped.startswith("- "):
                    column += len(stripped) - len(stripped[1:].lstrip(" "))
                start = index
                while start > 0 and not lines[start].lstrip(" ").startswith("- "):
                    start -= 1
                    if lines[start].strip() and indent(lines[start]) < column:
                        break
                end = index + 1
                while end < len(lines) and (not lines[end].strip() or indent(lines[end]) >= column):
                    end += 1
                mutated = [
                    line for at, line in enumerate(lines)
                    if not (start <= at < end and re.match(r"^\s*permission-[a-z-]+:", line))
                ]
                self.assertNotEqual(len(mutated), len(lines), f"{name}:{index + 1} names no permission")
                path.write_text("".join(mutated))
                try:
                    code, log = run(root)
                    self.assertEqual(code, 1, log)
                    self.assertIn(f"FAIL {name}:", log)
                finally:
                    path.write_text(original)


if __name__ == "__main__":
    unittest.main()
