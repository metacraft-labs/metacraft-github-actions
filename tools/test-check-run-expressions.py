#!/usr/bin/env python3
"""Tests for tools/check-run-expressions.py, and the setup-dev-env step it
was written for: each refusal beside an accepted form, and the real step run
with a hostile value the way the runner would run it."""

import importlib.util
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

HERE = pathlib.Path(__file__).resolve().parent
TOOL = HERE / "check-run-expressions.py"
SETUP_DEV_ENV = HERE.parent / "setup-dev-env" / "action.yml"


def load():
    spec = importlib.util.spec_from_file_location("check_run_expressions", TOOL)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Bodies(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tool = load()

    def found(self, text):
        return self.tool.problems("a/action.yml", text)

    def test_a_value_through_env_passes(self):
        self.assertEqual(self.found(
            "    - shell: bash\n"
            "      env:\n"
            "        FLAVOR: ${{ inputs.env-flavor }}\n"
            "      run: |\n"
            '        case "$FLAVOR" in nix) ;; esac\n'
            '        bash "${{ github.action_path }}/x.sh"\n'), [])

    def test_negative_control_an_input_in_a_run_body_is_refused(self):
        for text in (
            '      run: |\n        case "${{ inputs.env-flavor }}" in nix) ;; esac\n',
            '      run: echo "${{ inputs.x }}"\n',
            "    - run: >-\n        echo ${{ github.event.pull_request.title }}\n",
            "      with:\n        script: |\n          core.info('${{ inputs.y }}')\n",
            "      run: |\n        echo ${{ steps.a.outputs.b }}\n",
        ):
            with self.subTest(text):
                self.assertEqual(len(self.found(text)), 1, text)

    def test_an_expression_outside_a_body_is_not_its_business(self):
        self.assertEqual(self.found(
            "      if: ${{ inputs.x == 'y' }}\n"
            "      working-directory: ${{ inputs.dir }}\n"
            "      run: true\n"), [])

    def test_this_repository_passes(self):
        res = subprocess.run(
            [sys.executable, "-I", str(TOOL), "--root", str(HERE.parent)],
            capture_output=True, text=True, check=False,
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)


class EnvFlavorStep(unittest.TestCase):
    """setup-dev-env's `Validate env-flavor` step, rendered the way the runner
    renders it (each `${{ inputs.env-flavor }}` replaced by the value, the
    `env:` bindings given as the step's environment) and run by bash."""

    STEP = "    - name: Validate env-flavor\n"
    HOSTILE = '$(touch "$PWNED")'

    def step(self):
        text = SETUP_DEV_ENV.read_text()
        lines = text[text.index(self.STEP):].split("\n")
        end = next(i for i in range(1, len(lines)) if lines[i].startswith("    - "))
        lines = lines[:end]
        env, body, mode = {}, [], ""
        for line in lines[1:]:
            if re.match(r"^      env:\s*$", line):
                mode = "env"
                continue
            if re.match(r"^      run: \|\s*$", line):
                mode = "run"
                continue
            if mode == "env":
                if line.lstrip().startswith("#"):
                    continue
                m = re.match(r"^        ([A-Za-z0-9_]+): (.*)$", line)
                if m:
                    env[m.group(1)] = m.group(2)
                    continue
                mode = ""
            if mode == "run":
                if line.strip() and not line.startswith("        "):
                    mode = ""
                    continue
                body.append(line[8:])
        return env, "\n".join(body) + "\n"

    def run_step(self, flavor):
        env_spec, body = self.step()
        render = lambda s: s.replace("${{ inputs.env-flavor }}", flavor).replace("${{ inputs.git-access }}", "read")
        with tempfile.TemporaryDirectory() as tmp:
            pwned = pathlib.Path(tmp) / "pwned"
            env = {"PATH": os.environ["PATH"], "PWNED": str(pwned)}
            for k, v in env_spec.items():
                if "steps." in v:
                    continue
                env[k] = render(v)
            res = subprocess.run(
                ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", render(body)],
                env=env, capture_output=True, text=True, check=False,
            )
            return res, pwned.exists()

    def test_a_known_flavor_passes(self):
        res, _ = self.run_step("nix")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_negative_control_an_unknown_flavor_is_refused(self):
        res, _ = self.run_step("docker")
        self.assertEqual(res.returncode, 1)
        self.assertIn("env-flavor must be one of", res.stderr)

    def test_a_hostile_flavor_runs_nothing(self):
        res, pwned = self.run_step(self.HOSTILE)
        self.assertFalse(pwned, "the caller's env-flavor ran as code in the step")
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)


if __name__ == "__main__":
    unittest.main()
