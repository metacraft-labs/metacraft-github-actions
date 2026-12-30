#!/usr/bin/env python3
"""Who gets the signing key from the publishing step of setup-dev-env/action.yml.

Only a job for a push to a protected branch does, and never one on Windows.

The step's own script is taken from the action and run with a real bash, once
as a Linux runner and once as a Windows one, for every kind of event. Nothing is stubbed: what counts is
the environment file and the files the script leaves in the runner's temporary
directory.

Run: python3 setup-dev-env/test-publish-key-export.py -v
"""

import os
import pathlib
import subprocess
import tempfile
import textwrap
import unittest

ACTION = pathlib.Path(__file__).resolve().parent / "action.yml"
STEP = "    - name: Configure reprobuild binary-cache publishing (reprobuild)\n"
KEY = "fixture-key, not a credential"
CERT = "fixture-certificate"
PROTECTED_PUSH = {
    "GITHUB_EVENT_NAME": "push",
    "GITHUB_REF_TYPE": "branch",
    "GITHUB_REF_PROTECTED": "true",
}
READ_ONLY = ["REPRO_BINARY_CACHE_URL", "REPRO_BINARY_CACHE_CERT_PATH"]


def step_text():
    text = ACTION.read_text(encoding="utf-8")
    assert text.count(STEP) == 1, "the publishing step was renamed"
    body = text.split(STEP)[1]
    lines = []
    for line in body.splitlines():
        # The step ends at the first line that is not indented below it.
        if line and not line.startswith("      "):
            break
        lines.append(line)
    return "\n".join(lines) + "\n"


def run_step(runner_os, key, event=PROTECTED_PUSH):
    """Run the step's script; return (exported variables, files, output)."""
    script = textwrap.dedent(step_text().split("      run: |\n")[1])
    with tempfile.TemporaryDirectory() as tmp:
        exported = pathlib.Path(tmp, "github-env")
        temp = pathlib.Path(tmp, "runner-temp")
        temp.mkdir()
        done = subprocess.run(
            ["bash", "-c", script],
            env={
                "PATH": os.environ["PATH"],
                "RUNNER_OS": runner_os,
                "RUNNER_TEMP": temp.as_posix(),
                "GITHUB_ENV": exported.as_posix(),
                "REPRO_PUBLISH_KEY": key,
                "REPRO_PUBLISH_CERT": CERT,
                **event,
            },
            capture_output=True,
            text=True,
            check=True,
        )
        names = [line.split("=")[0] for line in exported.read_text().splitlines()]
        files = {path.name: path.read_text() for path in temp.iterdir()}
        return names, files, done.stdout


class PublishKeyExport(unittest.TestCase):
    def test_linux_exports_key_and_certificate(self):
        names, files, output = run_step("Linux", KEY)
        self.assertCountEqual(
            names,
            [
                "REPRO_BINARY_CACHE_URL",
                "REPRO_BINARY_CACHE_CERT_PATH",
                "REPRO_BINARY_CACHE_KEY_PATH",
            ],
        )
        self.assertEqual(
            files, {"repro-publish.key": KEY, "repro-publish.cert": CERT}
        )
        self.assertIn("publish ENABLED", output)

    def test_windows_exports_no_key(self):
        # Even if the key reached the script, it must go no further.
        for key in ("", KEY):
            with self.subTest(key_given=bool(key)):
                names, files, output = run_step("Windows", key)
                self.assertCountEqual(
                    names,
                    ["REPRO_BINARY_CACHE_URL", "REPRO_BINARY_CACHE_CERT_PATH"],
                )
                self.assertEqual(files, {"repro-publish.cert": CERT})
                self.assertIn(
                    "the signing key is not exported on Windows", output
                )
                self.assertNotIn("ENABLED", output)

    def test_no_other_event_exports_the_key(self):
        # Even if the key reached the script, it must go no further.
        others = {
            "pull request": {"GITHUB_EVENT_NAME": "pull_request"},
            "pull request, base's rights": {
                "GITHUB_EVENT_NAME": "pull_request_target"
            },
            "merge queue": {"GITHUB_EVENT_NAME": "merge_group"},
            "manual run": {"GITHUB_EVENT_NAME": "workflow_dispatch"},
            "scheduled run": {"GITHUB_EVENT_NAME": "schedule"},
            "after another run": {"GITHUB_EVENT_NAME": "workflow_run"},
            "tag": {"GITHUB_REF_TYPE": "tag"},
            "unprotected branch": {"GITHUB_REF_PROTECTED": "false"},
            "protection unknown": {"GITHUB_REF_PROTECTED": ""},
        }
        for name, change in others.items():
            with self.subTest(name):
                names, files, output = run_step(
                    "Linux", KEY, {**PROTECTED_PUSH, **change}
                )
                self.assertCountEqual(names, READ_ONLY)
                self.assertEqual(files, {"repro-publish.cert": CERT})
                self.assertIn("only for a push to a protected branch", output)
                self.assertNotIn("ENABLED", output)

    def test_an_empty_key_is_not_exported(self):
        names, files, output = run_step("Linux", "")
        self.assertCountEqual(names, READ_ONLY)
        self.assertEqual(files, {"repro-publish.cert": CERT})
        self.assertNotIn("ENABLED", output)

    def test_the_step_receives_the_key_only_for_a_protected_push(self):
        self.assertIn(
            "        REPRO_PUBLISH_KEY: ${{ runner.os != 'Windows' && "
            "github.event_name == 'push' && github.ref_type == 'branch' && "
            "github.ref_protected && inputs.repro-publish-key || '' }}\n",
            step_text(),
        )


if __name__ == "__main__":
    unittest.main()
