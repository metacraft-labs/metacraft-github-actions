#!/usr/bin/env python3
"""Tests for tools/check-action-pins.py. Every refusal is a fixture the check
must refuse, beside a pinned form it must accept, so a check that passes
everything fails here."""

import importlib.util
import pathlib
import subprocess
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
TOOL = HERE / "check-action-pins.py"
SHA = "fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09"


def load():
    spec = importlib.util.spec_from_file_location("check_action_pins", TOOL)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Lines(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tool = load()

    def why(self, line):
        return self.tool.problem(line)[0]

    def test_a_labelled_commit_passes(self):
        for line in (
            f"      - uses: actions/checkout@{SHA} # v5.1.0",
            f"        uses: actions/checkout@{SHA}  #  v5.1.0",
            f"  uses: DeterminateSystems/nix-installer-action@{SHA} # v22",
            f'      - uses: "github/codeql-action/init@{SHA}" # v3.29.2',
            "      - uses: docker://alpine@sha256:" + "a" * 64,
        ):
            with self.subTest(line):
                self.assertIsNone(self.why(line), line)

    def test_a_path_in_this_repository_passes(self):
        for line in (
            "      - uses: ./setup-nix",
            "      - uses: ./.mga/setup-dev-env",
        ):
            with self.subTest(line):
                self.assertIsNone(self.why(line), line)

    def test_an_organisation_action_at_a_commit_passes_without_a_label(self):
        for line in (
            f"      - uses: metacraft-labs/metacraft-github-actions/setup-dev-env@{SHA}",
            f"    uses: metacraft-labs/devops-modules/.github/workflows/reusable-lint.yml@{SHA}",
            f"        uses: metacraft-labs/devops-modules/.github/setup-nix@{SHA} # dev on 2026-12-21",
        ):
            with self.subTest(line):
                self.assertIsNone(self.why(line), line)
                self.assertIsNone(self.tool.problem(line)[1], "an organisation commit has no tag to resolve")

    def test_negative_control_an_organisation_action_at_a_branch_is_refused(self):
        for line in (
            "      - uses: metacraft-labs/metacraft-github-actions/setup-dev-env@dev",
            "    uses: metacraft-labs/devops-modules/.github/workflows/reusable-lint.yml@main",
            "      - uses: metacraft-labs/devops-modules/.github/setup-nix@dev",
            f"      - uses: metacraft-labs/devops-modules/.github/setup-nix@{SHA[:12]}",
            "      - uses: metacraft-labs/devops-modules/.github/setup-nix",
        ):
            with self.subTest(line):
                self.assertRegex(self.why(line), r"organisation action runs at a 40-hex commit", line)

    def test_a_placeholder_passes_in_markdown_only(self):
        line = "  uses: metacraft-labs/metacraft-github-actions/setup-dev-env@<sha>"
        self.assertIsNone(self.tool.problem(line, markdown=True)[0])
        self.assertRegex(self.why(line), r"not a full commit")
        self.assertRegex(self.tool.problem("  uses: actions/checkout@<sha>", markdown=True)[0], r"tag or branch")

    def test_negative_control_a_uses_the_line_scan_cannot_read_is_refused(self):
        for text in (
            "      - uses:\n          actions/checkout@v4\n",
            "      - uses: >-\n          actions/checkout@v4\n",
            "      - {name: x, uses: actions/checkout@v4}\n",
            '      - "uses": actions/checkout@v4\n',
            "      - name: x\n        'uses': actions/checkout@v4\n",
            "      - uses: *checkout\n",
        ):
            with self.subTest(text):
                found = self.tool.uses_lines("w.yml", text)
                self.assertEqual(len(found), 1, text)
                self.assertIsNotNone(self.why(found[0][1]), text)
        # A comment that says `uses:` is prose.
        self.assertEqual(self.tool.uses_lines("w.yml", "  # the runner uses: x\n"), [])

    def test_negative_control_a_tag_ref_is_refused(self):
        self.assertRegex(self.why("      - uses: actions/checkout@v5"), r"tag or branch")
        self.assertRegex(self.why("      - uses: actions/checkout@v5.1.0 # v5.1.0"), r"tag or branch")

    def test_negative_control_a_branch_ref_is_refused(self):
        self.assertRegex(self.why("      - uses: actions/checkout@main"), r"tag or branch")
        self.assertRegex(self.why("      - uses: some/action@releases/v2"), r"tag or branch")

    def test_negative_control_a_short_sha_is_refused(self):
        self.assertRegex(self.why(f"      - uses: actions/checkout@{SHA[:7]} # v5.1.0"), r"abbreviated")
        self.assertRegex(self.why(f"      - uses: actions/checkout@{SHA[:39]} # v5.1.0"), r"abbreviated")
        self.assertRegex(self.why(f"      - uses: actions/checkout@{SHA.upper()} # v5.1.0"), r"upper case")

    def test_negative_control_a_sha_without_a_label_is_refused(self):
        for line in (
            f"      - uses: actions/checkout@{SHA}",
            f"      - uses: actions/checkout@{SHA} # pinned",
            f"      - uses: actions/checkout@{SHA} # 5.1.0",
            f"      - uses: actions/checkout@{SHA} # v5.1.0.1",
            f"      - uses: actions/checkout@{SHA} # v5.1.0 latest",
        ):
            with self.subTest(line):
                self.assertRegex(self.why(line), r"no `# vX.Y.Z` label", line)

    def test_negative_control_other_unpinned_forms(self):
        self.assertRegex(self.why("      - uses: docker://alpine:3.20"), r"digest")
        self.assertRegex(self.why("      - uses: actions/checkout"), r"no ref")


class Files(unittest.TestCase):
    def run_tool(self, root, *argv):
        return subprocess.run([sys.executable, "-I", str(TOOL), "--root", str(root), *argv],
                              capture_output=True, text=True, check=False)

    def test_markdown_is_read_only_inside_yaml_fences(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "a.md").write_text(
                "Prose may say uses: actions/checkout@v5.\n\n"
                "```sh\nuses: actions/checkout@v5\n```\n\n"
                "```yaml\n- uses: actions/checkout@v4\n```\n")
            res = self.run_tool(root, "a.md")
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertEqual(res.stdout.count("::error::"), 1, res.stdout)
            self.assertIn("::error::a.md:8: actions/checkout@v4", res.stdout)

    def test_the_default_scan_covers_workflows_actions_and_docs_not_tests(self):
        tool = load()
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            for rel in (".github/workflows/w.yml", "x/action.yml", "x/action.yaml", "replay/example-workflow.yml",
                        "README.md", "x/tests/t.yml", "x/step-test.sh", "tools/test-x.py", "x/other.yml",
                        "x/tests/fixture/action.yml"):
                (root / rel).parent.mkdir(parents=True, exist_ok=True)
                (root / rel).write_text("")
            subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
            self.assertEqual(tool.default_files(root), [
                ".github/workflows/w.yml", "README.md", "replay/example-workflow.yml", "x/action.yaml",
                "x/action.yml", "x/tests/fixture/action.yml"])

    def test_negative_control_a_flow_mapping_uses_in_a_workflow_fails_the_file(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "w.yml").write_text("steps:\n  - {name: x, uses: actions/checkout@v4}\n")
            res = self.run_tool(root, "w.yml")
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn("cannot read", res.stdout)

    def test_this_repository_passes(self):
        res = self.run_tool(HERE.parent)
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("every one at a labelled commit", res.stdout)


class Remote(unittest.TestCase):
    """--remote without the network: a stub git answers ls-remote."""

    def setUp(self):
        self.tool = load()
        self.calls = []

        def fake_run(argv, **kw):
            self.calls.append(argv)
            out = {
                "https://github.com/actions/checkout": f"1111111111111111111111111111111111111111\trefs/tags/v5.1.0\n"
                                                        f"{SHA}\trefs/tags/v5.1.0^{{}}\n",
                "https://github.com/lightweight/tag": f"{SHA}\trefs/tags/v22\n",
            }.get(argv[2], "")
            return subprocess.CompletedProcess(argv, 0, out, "")

        self.tool.subprocess.run = fake_run
        self.root = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", "--", str(self.root)], check=False))

    def errors(self, line):
        (self.root / "w.yml").write_text(line + "\n")
        return self.tool.check(self.root, ["w.yml"], remote=True)[1]

    def test_an_annotated_tag_is_peeled_and_a_lightweight_one_read(self):
        self.assertEqual(self.errors(f"  - uses: actions/checkout@{SHA} # v5.1.0"), [])
        self.assertEqual(self.errors(f"  - uses: lightweight/tag@{SHA} # v22"), [])

    def test_negative_control_a_label_naming_another_commit_is_refused(self):
        other = "2" * 40
        self.assertRegex(self.errors(f"  - uses: actions/checkout@{other} # v5.1.0")[0],
                          rf"tag v5.1.0 is {SHA}, not {other}")

    def test_negative_control_a_label_the_upstream_does_not_publish_is_refused(self):
        self.assertRegex(self.errors(f"  - uses: actions/checkout@{SHA} # v5.9.9")[0], r"publishes no tag v5.9.9")


if __name__ == "__main__":
    unittest.main()
