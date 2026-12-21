#!/usr/bin/env python3
"""Tests for tools/check-locked-nixpkgs.py. Each refusal is a fixture the
check must refuse, beside the locked form it must accept, so a check that
passes everything fails here."""

import importlib.util
import pathlib
import subprocess
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
ROOT = HERE.parent
TOOL = HERE / "check-locked-nixpkgs.py"
LOCKED = "github:NixOS/nixpkgs/" + "a" * 40 + "?narHash=sha256-" + "B" * 43 + "="


def load():
    spec = importlib.util.spec_from_file_location("check_locked_nixpkgs", TOOL)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Patterns(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tool = load()

    def refused(self, line, path="x.sh"):
        return self.tool.problems_in(path, line + "\n")

    def test_the_lines_this_repository_used_to_carry_are_refused(self):
        # The fallbacks as they stood before they were moved to the lock.
        for line in (
            "attic=(nix shell --accept-flake-config nixpkgs#attic-client -c attic)",
            "aws_cmd=(nix --extra-experimental-features 'nix-command flakes' shell nixpkgs#awscli2 -c aws)",
            'NIXPKGS="${ENSURE_HOST_TOOLS_NIXPKGS:-nixpkgs}"',
            'attic="$(nix build --no-link --print-out-paths nixpkgs#attic-client)/bin/attic"',
        ):
            with self.subTest(line):
                self.assertEqual(len(self.refused(line)), 1, line)

    def test_every_registry_or_channel_form_is_refused(self):
        for line in (
            "nix run nixpkgs#hello",
            '"nixpkgs#jq"',
            "nix shell flake:nixpkgs#jq",
            "import <nixpkgs> {}",
            "nix-build -I nixpkgs=channel:nixos-unstable",
            "nix-shell -p jq",
            "nix-shell --pure -p jq",
            "nix-env -iA nixpkgs.jq",
            "nix build github:NixOS/nixpkgs#jq",
            "nix build github:NixOS/nixpkgs/nixos-26.05#jq",
            "nix build github:NixOS/nixpkgs/master#jq",
            'url = "github:NixOS/nixpkgs";',
        ):
            with self.subTest(line):
                self.assertTrue(self.refused(line), line)

    def test_the_locked_forms_pass(self):
        for line in (
            f"nix shell {LOCKED}#jq",
            'attic=(nix shell --accept-flake-config "$nixpkgs#attic-client" -c attic)',
            'out="$(nix build "${NIXPKGS}#${attr}")"',
            'nixpkgs="$(bash setup-nix/pinned-nix.sh nixpkgs)"',
            "re='\"nixpkgs\"[[:space:]]*:[[:space:]]*\"(github:NixOS/nixpkgs/[0-9a-f]{40})'",
            "nixpkgs.lib.mkIf true",
        ):
            with self.subTest(line):
                self.assertEqual(self.refused(line), [], line)

    def test_comments_are_not_code(self):
        self.assertEqual(self.refused("  # was: nix shell nixpkgs#awscli2"), [])
        self.assertEqual(self.refused("// nixpkgs#jq", "x.cjs"), [])
        # Control: the same text as code is refused.
        self.assertTrue(self.refused("nix shell nixpkgs#awscli2"))

    def test_tests_and_docs_are_not_scanned_but_actions_are(self):
        scanned = self.tool.SCANNED
        unscanned = self.tool.UNSCANNED
        for path in ("setup-nix/action.yml", "mirror-artifacts-s3/mirror.sh", "tools/check-pins.py",
                      ".github/workflows/pins.yml", "shell.nix", "setup-dev-env/ensure-host-decompressors.sh"):
            with self.subTest(path):
                self.assertTrue(scanned.search(path) and not unscanned.search(path), path)
        for path in ("setup-nix/tests/pinned-nix-test.sh", "tools/test-check-pins.py",
                      "mirror-artifacts-s3/mirror-step-test.sh", "pins/README.md",
                      "setup-dev-env/test-nix-profile-lifetime.py"):
            with self.subTest(path):
                self.assertTrue(unscanned.search(path), path)


class Command(unittest.TestCase):
    def run_tool(self, *argv):
        return subprocess.run([sys.executable, "-I", str(TOOL), *argv], capture_output=True, text=True,
                              check=False)

    def test_this_repository_passes(self):
        res = self.run_tool()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("every Nixpkgs is the locked one", res.stdout)

    def test_negative_control_a_file_with_a_registry_installable_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            (pathlib.Path(tmp) / "a.sh").write_text("nix shell nixpkgs#jq -c jq .\n")
            (pathlib.Path(tmp) / "b.sh").write_text(f"nix shell {LOCKED}#jq -c jq .\n")
            res = self.run_tool("--root", tmp, "a.sh", "b.sh")
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn("::error::a.sh:1: a registry installable", res.stdout)
            self.assertNotIn("b.sh", res.stdout)


if __name__ == "__main__":
    unittest.main()
