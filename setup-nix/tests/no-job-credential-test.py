#!/usr/bin/env python3
"""setup-nix leaves later steps no GitHub credential.

Runs setup-nix's real "Configure Nix authentication" and "Configure Git"
step bodies, read from action.yml, with real Nix and real Git, in a sandbox
HOME, RUNNER_TEMP and GITHUB_ENV, and a GH_TOKEN in every step's environment
(as a caller's job may carry one). Then looks at the job the way a LATER step
sees it -- the environment rebuilt from GITHUB_ENV -- and asserts:

  * no file under HOME, RUNNER_TEMP or GITHUB_ENV holds the token;
  * GITHUB_ENV carries no GIT_CONFIG_* entry;
  * Nix's effective `access-tokens` has no GitHub entry;
  * Nix's effective netrc has no `machine github.com` (the binary-cache
    entry for attic-token is still there: setup-nix still configures the
    cache, and that credential is a different secret);
  * `git credential fill` answers nothing for an own-org URL;
  * setup-dev-env's closing check (check-git-config-untouched.sh) passes.

The Nix installer action is not run here; its steps are read. Its
`github-token` input defaults to the job's token, and the action writes a
non-empty value into Nix's system configuration, so every step that runs it
must give an empty one. test.yml looks at what real installs leave.

NEGATIVE CONTROLS plant each credential where setup-nix used to put it, and
MUTANTS of the step bodies put it back; every probe must then fire.

No network: Nix only reads its configuration. Tokens authenticate nothing.
"""

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
ACTION_DIR = HERE.parent
REPO = ACTION_DIR.parent
TOKEN = "ghs_TESTONLYnoJobCredential0000000000000"
ATTIC = "attic_TESTONLYcacheToken000"
ENDPOINT = "https://cache.example.invalid/"
NIX = shutil.which("nix")
assert NIX, "this suite needs a real nix on PATH"

FAILURES = []


def check(desc, ok):
    print(("ok   " if ok else "FAIL ") + desc)
    if not ok:
        FAILURES.append(desc)


def step(name):
    """A step of action.yml: its text, and its `run:` body as the runner runs
    it. Read as text, as this repository's other step suites do: no YAML
    library is assumed."""
    text = (ACTION_DIR / "action.yml").read_text()
    marker = "    - name: " + name + "\n"
    assert marker in text, name
    block = text.split(marker, 1)[1].split("\n    - name: ", 1)[0]
    run = block.split("      run: ", 1)[1]
    if run.startswith("|"):
        lines = []
        for line in run.split("\n")[1:]:
            if line.strip() and not line.startswith("        "):
                break
            lines.append(line[8:])
        run = "\n".join(lines).rstrip("\n") + "\n"
    else:
        run = run.split("\n", 1)[0] + "\n"
    env = block.split("      env:\n", 1)[1].split("      run:", 1)[0] if "      env:\n" in block else ""
    return {"block": block, "run": run, "env": env}


NIX_STEP = step("Configure Nix authentication")
GIT_STEP = step("Configure Git")
assert "gh-token" not in NIX_STEP["env"].replace("inputs.gh-token != ''", ""), "the Nix step is handed the token"
assert GIT_STEP["env"] == "", "the Git step is handed an environment"


INSTALLER = "DeterminateSystems/nix-installer-action@"
# GitHub reads the owner and name without regard to case, and YAML allows
# quotes and any spacing.
RUNS_INSTALLER = re.compile(r"""\s*(- +)?uses: *["']?""" + re.escape(INSTALLER), re.I)


def installer_steps_with_a_token(text):
    """The steps of an action or workflow that run the Nix installer action
    without `github-token: ""` directly under `with:`: (steps that run it,
    names of those that miss it). Comments do not count."""
    lines = [l for l in text.split("\n") if l.strip() and not l.lstrip().startswith("#")]
    total, missing = 0, []
    for at, line in enumerate(lines):
        if not RUNS_INSTALLER.match(line):
            continue
        total += 1
        key = line.index("uses:")  # the column of the step's keys
        dash = " " * (key - 2) + "- "
        first = next(i for i in range(at, -1, -1) if lines[i].startswith(dash))
        last = first + 1
        while last < len(lines) and len(lines[last]) - len(lines[last].lstrip()) >= key:
            last += 1
        block = [" " * key + lines[first][key:]] + lines[first + 1:last]
        name = next((l.split("name:", 1)[1].strip() for l in block if l[key:].startswith("name:")), f"step {total}")
        given, inside = [], False
        for l in block:
            if len(l) - len(l.lstrip()) == key:
                inside = l.strip() == "with:"
            elif inside and l.strip().startswith("github-token:"):
                given.append(l.strip())
        if given != ['github-token: ""']:
            missing.append(name)
    return total, missing


def job_files(root):
    for p in root.rglob("*"):
        if p.is_file() and not p.is_symlink():
            yield p


class Job:
    def __init__(self, root):
        self.root = root
        self.home = root / "home"
        self.temp = root / "runner-temp"
        self.etc = root / "etc"
        for d in (self.home, self.temp, self.etc):
            d.mkdir(parents=True)
        (self.etc / "nix.conf").write_text("")
        self.github_env = root / "github_env"
        self.github_env.write_text("")
        self.output = root / "github_output"
        self.output.write_text("")

    def base_env(self):
        env = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.home),
            "RUNNER_TEMP": str(self.temp),
            "GITHUB_ENV": str(self.github_env),
            "GITHUB_OUTPUT": str(self.output),
            "GITHUB_ACTION_PATH": str(ACTION_DIR),
            "NIX_CONF_DIR": str(self.etc),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_TERMINAL_PROMPT": "0",
        }
        return env

    def later_env(self):
        env = self.base_env()
        lines = iter(self.github_env.read_text().splitlines())
        for line in lines:
            if "<<" in line and "=" not in line.split("<<", 1)[0]:
                name, delim = line.split("<<", 1)
                value = []
                for part in lines:
                    if part == delim:
                        break
                    value.append(part)
                env[name] = "\n".join(value)
            elif "=" in line:
                k, v = line.split("=", 1)
                env[k] = v
        return env

    def run_step(self, body, extra_env):
        env = dict(self.base_env(), GH_TOKEN=TOKEN, **extra_env)
        body = body.replace("${{ github.action_path }}", str(ACTION_DIR))
        r = subprocess.run(["bash", "-e", "-c", body], env=env, capture_output=True, text=True)
        return r


def nix_show(env, name):
    r = subprocess.run([NIX, "--extra-experimental-features", "nix-command", "config", "show", name],
                        env=env, capture_output=True, text=True)
    assert r.returncode == 0, r.stderr
    return r.stdout.strip()


def git_password(env, url):
    r = subprocess.run(["git", "credential", "fill"], env=env, input=f"url={url}\n\n",
                        capture_output=True, text=True, cwd=env["HOME"])
    for line in r.stdout.splitlines():
        if line.startswith("password="):
            return line[len("password="):]
    return ""


def closing_check(env):
    env = dict(env, START_GIT_CONFIG_COUNT="unset", START_GIT_CONFIG_PARAMETERS="unset", START_CREDENTIALS="")
    return subprocess.run(["bash", str(REPO / "setup-dev-env/check-git-config-untouched.sh")],
                          env=env, capture_output=True, text=True).returncode


def nix_env(job):
    return {"GH_TOKEN_GIVEN": "true", "EXTRA_SUBSTITUTERS": "https://cache.example.invalid/ci",
            "EXTRA_TRUSTED_PUBLIC_KEYS": "", "ATTIC_TOKEN": ATTIC, "ATTIC_ENDPOINT": ENDPOINT}


def observe(job):
    """What a later step finds. Returns a dict of findings."""
    env = job.later_env()
    netrc_path = nix_show(env, "netrc-file")
    netrc = Path(netrc_path).read_text() if netrc_path and Path(netrc_path).is_file() else ""
    holders = sorted(str(p.relative_to(job.root)) for p in job_files(job.root)
                      if TOKEN in p.read_text(errors="replace"))
    return {
        "files": holders,
        "git_config_env": [l.split("=", 1)[0] for l in job.github_env.read_text().splitlines()
                            if l.startswith(("GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_", "GIT_CONFIG_PARAMETERS"))],
        "access_tokens": nix_show(env, "access-tokens"),
        "netrc_github": bool(re.search(r"(^|\s)machine\s+github\.com(\s|$)", netrc)),
        "netrc_attic": f"machine cache.example.invalid password {ATTIC}" in netrc,
        "git_password": git_password(env, "https://github.com/metacraft-labs/private.git"),
        "closing_check": closing_check(env),
    }


def setup(root, nix_body=None, git_body=None):
    job = Job(root)
    r = job.run_step(nix_body or NIX_STEP["run"], nix_env(job))
    assert r.returncode == 0, r.stdout + r.stderr
    r2 = job.run_step(git_body or GIT_STEP["run"], {})
    assert r2.returncode == 0, r2.stdout + r2.stderr
    assert TOKEN not in r.stdout + r.stderr + r2.stdout + r2.stderr, "a step printed the token"
    return job, r.stdout + r.stderr


print("== the Nix installer steps ==")
ACTION_TEXT = (ACTION_DIR / "action.yml").read_text()
EMPTY = '        github-token: ""\n'
check("setup-nix's install and its retry give the installer an empty github-token",
      installer_steps_with_a_token(ACTION_TEXT) == (2, []))
elsewhere = {}
for path in sorted([*REPO.glob("*/action.y*ml"), *REPO.glob("*/*/action.y*ml"),
                    *REPO.glob(".github/**/*.y*ml")]):
    total, missing = installer_steps_with_a_token(path.read_text())
    if total and path.parent != ACTION_DIR:
        elsewhere[str(path.relative_to(REPO))] = (total, missing)
check("so does every other action and workflow that runs the installer",
      ".github/workflows/test.yml" in elsewhere and not any(m for _, m in elsewhere.values()))
RETRY = "    - name: Install Nix (second attempt)\n"
if ACTION_TEXT.count(EMPTY) == 2 and RETRY in ACTION_TEXT:
    head, tail = ACTION_TEXT.split(RETRY, 1)
    check("CONTROL: a first install without the input is caught",
          installer_steps_with_a_token(head.replace(EMPTY, "") + RETRY + tail) == (2, ["Install Nix"]))
    check("CONTROL: a retry without the input is caught",
          installer_steps_with_a_token(head + RETRY + tail.replace(EMPTY, "")) == (2, ["Install Nix (second attempt)"]))
    check("CONTROL: the job's token as the value is caught",
          installer_steps_with_a_token(ACTION_TEXT.replace(EMPTY, "        github-token: ${{ github.token }}\n", 1))
          == (2, ["Install Nix"]))
    check("CONTROL: the input in a comment is caught",
          installer_steps_with_a_token(ACTION_TEXT.replace(EMPTY, '        # github-token: ""\n', 1)) == (2, ["Install Nix"]))
    check("CONTROL: the input under env: is caught",
          installer_steps_with_a_token(ACTION_TEXT.replace(EMPTY, '      env:\n        github-token: ""\n', 1))
          == (2, ["Install Nix"]))
    check("CONTROL: a further installer step without the input is caught",
          installer_steps_with_a_token(ACTION_TEXT + "\n    - name: planted\n      uses: " + INSTALLER + "v22\n")
          == (3, ["planted"]))
    check("CONTROL: a quoted, differently spelt installer step is caught",
          installer_steps_with_a_token(ACTION_TEXT + "\n    - name: planted\n      uses:  '" + INSTALLER.lower() + "v22'\n")
          == (3, ["planted"]))
else:
    check("CONTROL: both steps carry the input the controls remove", False)

with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp)

    print("== the shipped steps ==")
    job, log = setup(tmp / "shipped")
    found = observe(job)
    check("no file under HOME, RUNNER_TEMP or GITHUB_ENV holds the token", found["files"] == [])
    check("GITHUB_ENV carries no Git configuration", found["git_config_env"] == [])
    check("Nix has no GitHub access token", "github.com" not in found["access_tokens"] and TOKEN not in found["access_tokens"])
    check("Nix's netrc has no github.com entry", not found["netrc_github"])
    check("Nix's netrc still carries the binary-cache credential", found["netrc_attic"])
    check("Git has no credential for an own-org repository", found["git_password"] == "")
    check("setup-dev-env's closing check passes", found["closing_check"] == 0)
    check("a passed gh-token is reported as ignored", "gh-token is ignored" in log)

    # A credential directory an older setup-nix filled, reused by this job.
    old = tmp / "reused"
    job = Job(old)
    cred = job.temp / "mcl-job-credentials.old"
    cred.mkdir(mode=0o700)
    (cred / "git-token").write_text(TOKEN + "\n")
    (cred / "nix-access-tokens.conf").write_text(f"access-tokens = github.com={TOKEN}\n")
    env = nix_env(job)
    env["MCL_JOB_CREDENTIALS_DIR"] = str(cred)
    r = job.run_step(NIX_STEP["run"], env)
    r2 = job.run_step(GIT_STEP["run"], {"MCL_JOB_CREDENTIALS_DIR": str(cred)})
    check("over a reused directory both steps succeed", r.returncode == 0 and r2.returncode == 0)
    check("the token files an older version left are removed",
          not (cred / "git-token").exists() and not (cred / "nix-access-tokens.conf").exists())

    print("== negative controls: credentials planted where setup-nix used to put them ==")
    job, _ = setup(tmp / "planted-nix")
    cred = Path(next(l for l in job.github_env.read_text().splitlines() if l.startswith("MCL_JOB_CREDENTIALS_DIR=")).split("=", 1)[1])
    with open(cred / "nix-job.conf", "a") as fh:
        fh.write(f"access-tokens = github.com={TOKEN}\n")
    found = observe(job)
    check("CONTROL: a planted Nix access token is seen by Nix", TOKEN in found["access_tokens"])
    check("CONTROL: ...and by the file scan", found["files"] != [])

    job, _ = setup(tmp / "planted-netrc")
    netrc = job.temp.glob("mcl-job-credentials.*/netrc")
    netrc = next(netrc)
    with open(netrc, "a") as fh:
        fh.write(f"machine github.com login x-access-token password {TOKEN}\n")
    found = observe(job)
    check("CONTROL: a planted github.com netrc entry is seen", found["netrc_github"])
    check("CONTROL: ...and fails the closing check", found["closing_check"] != 0)

    job, _ = setup(tmp / "planted-git")
    with open(job.github_env, "a") as fh:
        fh.write("GIT_CONFIG_COUNT=1\nGIT_CONFIG_KEY_0=credential.https://github.com/metacraft-labs/.helper\n")
        fh.write(f"GIT_CONFIG_VALUE_0=!f() {{ echo username=x-access-token; echo password={TOKEN}; }}; f\n")
    found = observe(job)
    check("CONTROL: a planted job Git credential is seen", found["git_password"] == TOKEN)
    check("CONTROL: ...and fails the closing check", found["closing_check"] != 0)

    print("== mutants of the step bodies ==")
    body = NIX_STEP["run"]
    job, _ = setup(tmp / "mutant-nix", nix_body=body + "\nprintf 'access-tokens = github.com=%s\\n' \"$GH_TOKEN\" >>\"$cred_dir/nix-job.conf\"\n")
    found = observe(job)
    check("MUTANT: a Nix step that installs the token is caught", TOKEN in found["access_tokens"] and found["closing_check"] != 0)

    job, _ = setup(tmp / "mutant-netrc", nix_body=body + "\nprintf 'machine github.com login x-access-token password %s\\n' \"$GH_TOKEN\" >>\"$job_netrc\"\n")
    found = observe(job)
    check("MUTANT: a netrc that files the token is caught", found["netrc_github"] and found["files"] != [])

    git_mutant = GIT_STEP["run"] + (
        "\nprintf 'GIT_CONFIG_COUNT=1\\nGIT_CONFIG_KEY_0=credential.https://github.com/metacraft-labs/.helper\\n"
        "GIT_CONFIG_VALUE_0=!f() { echo username=x-access-token; echo password=%s; }; f\\n' \"$GH_TOKEN\" >>\"$GITHUB_ENV\"\n")
    job, _ = setup(tmp / "mutant-git", git_body=git_mutant)
    found = observe(job)
    check("MUTANT: a Git step that installs the token is caught",
          found["git_password"] == TOKEN and found["git_config_env"] != [] and found["closing_check"] != 0)

print()
if FAILURES:
    print(f"no-job-credential: {len(FAILURES)} contract(s) broken")
    sys.exit(1)
print("no-job-credential: all contracts hold")
