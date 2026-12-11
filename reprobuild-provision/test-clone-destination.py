"""No mocks: the build tool's siblings are cloned outside the consumer's checkout.

Property protected: with `destination-directory` set (setup-reprobuild sets
it to a directory under RUNNER_TEMP), every sibling this action clones lands
there, the consumer's checkout is left exactly as it was (no untracked file,
no modified file, ignored ones included), and a `../<name>` link outside the
consumer keeps the sibling visible where it used to be. A destination inside
the consumer's checkout is refused before anything is cloned.

Regression test for isonim-freya PR #8, run 47549002122: in the default
layout the workspace directory IS the consumer's checkout, RunQuota was
cloned into it, and isonim-freya's `test_no_legacy_isonim_apis`, which scans
the repository's files, failed on
`runquota/docs/book-isonim/tests/test_no_legacy_apis.nim` on the two legs
that build Reprobuild from source (linux-arm64, macos-arm64).

Real local Git repositories stand in for the remotes through URL rewrites,
and the real provisioning script runs against them, as in
test-reprobuild-lock-revisions.py. The CodeTracer fixture lacks its
submodules, so a Windows run ends at the (unrelated) selective submodule
update, after every clone asserted on here.
"""

import os
from pathlib import Path
import subprocess
import tempfile

HERE = Path(__file__).resolve().parent
SCRIPT = HERE / "provision-reprobuild-siblings.sh"
WINDOWS_CLONES = (
    "runquota", "nim-stackable-hooks", "io-mon", "nim-shm-lease", "nim-shm-gset",
    "reprobuild-test-adapters", "reprobuild-ct-test-runner",
    "reprobuild-llm-agent-packages", "test-certificates-tools", "codetracer",
)
REPOS = WINDOWS_CLONES + ("codetracer-native-recorder",)


def run(*args, **kwargs):
    return subprocess.run(args, check=True, text=True, capture_output=True, **kwargs)


def git_status(checkout, env):
    """Every change git can see in the checkout, ignored files included."""
    return run("git", "-C", str(checkout), "status", "--porcelain",
                "--ignored", "--untracked-files=all", env=env).stdout


with tempfile.TemporaryDirectory(prefix="reprobuild-clone-dest-") as directory:
    root = Path(directory)
    config = root / "gitconfig"
    config.touch()
    env = {
        k: v for k, v in os.environ.items()
        if not k.startswith("GIT_CONFIG") and k not in (
            "GIT_AUTH_DIR", "RUNQUOTA_REF", "IO_MON_REF", "STACKABLE_HOOKS_PIN",
            "TEST_CERTIFICATES_TOOLS_REF", "REPROBUILD_SOURCE_DIRECTORY",
            "DESTINATION_DIRECTORY", "MCL_CONSUMER_DIRECTORY", "MCL_WORKSPACE_DIRECTORY",
            "GITHUB_SHA", "GITHUB_ACTIONS", "RUNNER_WORKSPACE", "CT_SIBLING_PATHS")
    }
    env.update(GIT_CONFIG_GLOBAL=str(config), GIT_CONFIG_NOSYSTEM="1", GH_TOKEN="",
                SIBLING_OWNER="fixture", LC_ALL="C")
    run("git", "config", "--file", str(config), "protocol.file.allow", "always", env=env)
    run("git", "config", "--file", str(config),
        f"url.file://{root}/remotes/.insteadOf", "https://github.com/fixture/", env=env)
    commit = ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
              "-c", "commit.gpgsign=false", "commit", "-q", "-m"]
    source = root / "source"
    run("git", "init", "-q", "-b", "dev", str(source), env=env)
    (source / "version").write_text("dev tip\n")
    # Sources ship directories named like the consumer's own: RunQuota's
    # tree carried the file isonim-freya's scan rejected.
    (source / "docs").mkdir()
    (source / "docs" / "legacy-api.nim").write_text("createResource\n")
    run("git", "-C", str(source), "add", ".", env=env)
    run("git", "-C", str(source), *commit, "dev tip", env=env)
    run("git", "-C", str(source), "branch", "stable", env=env)
    (root / "remotes").mkdir()
    for name in REPOS:
        run("git", "clone", "-q", "--bare", str(source),
            str(root / "remotes" / f"{name}.git"), env=env)

    def consumer_checkout(path):
        """A committed checkout with a .gitignore, as actions/checkout leaves it."""
        run("git", "init", "-q", "-b", "agents", str(path), env=env)
        (path / "src").mkdir()
        (path / "src" / "app.nim").write_text("echo 1\n")
        (path / ".gitignore").write_text("build/\n")
        run("git", "-C", str(path), "add", ".", env=env)
        run("git", "-C", str(path), *commit, "consumer", env=env)
        return run("git", "-C", str(path), "rev-parse", "HEAD", env=env).stdout.strip()

    def provision(case, os_name, layout="legacy", destination="runner-temp",
                  checkout="consumer", auth_dir=None, **extra):
        """Run the script in a fresh job directory; return (paths, result)."""
        job = root / case
        workspace = job / "work" / checkout
        workspace.mkdir(parents=True)
        temp = job / "work" / "_temp"
        temp.mkdir()
        case_env = dict(env, RUNNER_OS=os_name, RUNNER_TEMP=str(temp),
                        GITHUB_WORKSPACE=str(workspace), **extra)
        if layout == "legacy":
            consumer = workspace
            consumer_checkout(consumer)
            sdk = workspace
        else:
            sdk = workspace / "sdk"
            consumer = sdk / "app"
            consumer.mkdir(parents=True)
            case_env.update(GITHUB_SHA=consumer_checkout(consumer),
                            MCL_CONSUMER_DIRECTORY="sdk/app", MCL_WORKSPACE_DIRECTORY="sdk")
        if destination == "runner-temp":
            dest = temp / "rbsrc"
        elif destination == "consumer":
            dest = consumer / "rbsrc"
        else:
            dest = Path(destination)
        # A string destination is passed exactly as written (a trailing
        # slash, a path through a symlink); Path() would normalise it.
        case_env["DESTINATION_DIRECTORY"] = (
            destination if isinstance(destination, str) and destination not in (
                "runner-temp", "consumer") else str(dest))
        if auth_dir:
            case_env["GIT_AUTH_DIR"] = str(auth_dir)
        result = subprocess.run(["bash", str(SCRIPT)], cwd=consumer, text=True,
                                capture_output=True, env=case_env)
        return dict(workspace=workspace, consumer=consumer, sdk=sdk, temp=temp,
                    dest=dest), result

    # 1. Linux, default layout (the consumer IS the workspace directory): the
    #    isonim-freya shape. RunQuota lands under RUNNER_TEMP, the consumer is
    #    untouched, and the consumer's parent sees it as `../runquota`.
    paths, result = provision("linux-legacy", "Linux")
    out = result.stdout + result.stderr
    assert result.returncode == 0, out
    assert (paths["dest"] / "runquota" / "version").read_text() == "dev tip\n", out
    assert f"-> {paths['dest']}/runquota" in out, out
    assert git_status(paths["consumer"], env) == "", git_status(paths["consumer"], env)
    assert not (paths["consumer"] / "runquota").exists(), out
    assert sorted(p.name for p in paths["consumer"].iterdir()) == [".git", ".gitignore", "src"]
    link = paths["workspace"].parent / "runquota"
    assert link.is_symlink() and link.resolve() == (paths["dest"] / "runquota").resolve(), out
    print("PASS Linux, default layout: RunQuota under RUNNER_TEMP, the consumer unchanged")

    # 2. Linux, SDK layout (workspace-directory: sdk, consumer sdk/app): the
    #    clone used to land in sdk/, beside the consumer; a link stands there
    #    now, and nothing is created inside the consumer.
    paths, result = provision("linux-sdk", "Linux", layout="sdk")
    out = result.stdout + result.stderr
    assert result.returncode == 0, out
    assert (paths["dest"] / "runquota" / "version").read_text() == "dev tip\n", out
    assert git_status(paths["consumer"], env) == "", git_status(paths["consumer"], env)
    for where in (paths["sdk"], paths["sdk"].parent):
        link = where / "runquota"
        assert link.is_symlink(), (where, out)
        assert link.resolve() == (paths["dest"] / "runquota").resolve(), (where, out)
    print("PASS Linux, SDK layout: linked beside the consumer, nothing inside it")

    # 3. Something already where the `../runquota` link goes.
    def leftover(job):
        """A checkout an earlier job left in the runner's workspace directory,
        with a core.fsmonitor command that records whether it ran."""
        place = job / "work" / "runquota"
        run("git", "clone", "-q", "--branch", "dev", f"file://{root}/remotes/runquota.git",
            str(place), env=env)
        (place / "left").write_text("earlier job\n")
        marker = job / "fsmonitor-ran"
        script = job / "fsmonitor"
        script.write_text(f'#!/bin/sh\necho ran >> "{marker}"\nexit 1\n')
        script.chmod(0o755)
        run("git", "-C", str(place), "config", "core.fsmonitor", str(script), env=env)
        return place, marker

    #  a. In CI, an earlier job's checkout in the runner's workspace directory
    #     is replaced by the link to this job's clone; nothing runs in it.
    job = root / "linux-leftover"
    place, marker = leftover(job)
    paths, result = provision("linux-leftover", "Linux", GITHUB_ACTIONS="true",
                              RUNNER_WORKSPACE=str(job / "work"))
    out = result.stdout + result.stderr
    assert result.returncode == 0, out
    assert place.is_symlink() and place.resolve() == (paths["dest"] / "runquota").resolve(), out
    assert f"{place} was left by an earlier job" in out, out
    assert not marker.exists(), marker.read_text()
    assert git_status(paths["consumer"], env) == "", git_status(paths["consumer"], env)
    print("PASS an earlier job's ../runquota is replaced by the link, nothing run in it")

    #  b. A sibling clone-siblings cloned in this job (the consumer's own lock
    #     revision, listed in CT_SIBLING_PATHS) is left alone.
    job = root / "linux-cloned"
    place, marker = leftover(job)
    paths, result = provision("linux-cloned", "Linux", GITHUB_ACTIONS="true",
                              RUNNER_WORKSPACE=str(job / "work"),
                              CT_SIBLING_PATHS=f"io-mon={job}/work/io-mon runquota={place}")
    assert result.returncode == 0, result.stdout + result.stderr
    assert (place / "left").read_text() == "earlier job\n"
    assert not place.is_symlink()
    print("PASS a ../runquota clone-siblings made in this job is not replaced")

    #  c. Outside CI an existing ../runquota is left alone, as before.
    job = root / "linux-existing"
    (job / "work" / "runquota").mkdir(parents=True)
    (job / "work" / "runquota" / "mine").write_text("consumer's own\n")
    paths, result = provision("linux-existing", "Linux")
    assert result.returncode == 0, result.stdout + result.stderr
    assert (job / "work" / "runquota" / "mine").read_text() == "consumer's own\n"
    assert not (job / "work" / "runquota").is_symlink()
    print("PASS outside CI an existing ../runquota is not replaced")

    #  d. The consumer itself is never replaced, even when it is named like
    #     the sibling (the consumer `runquota` at `<work>/runquota`).
    job = root / "linux-self"
    paths, result = provision("linux-self", "Linux", checkout="runquota",
                              GITHUB_ACTIONS="true", RUNNER_WORKSPACE=str(job / "work"))
    out = result.stdout + result.stderr
    assert result.returncode == 0, out
    assert not paths["consumer"].is_symlink(), out
    assert sorted(p.name for p in paths["consumer"].iterdir()) == [".git", ".gitignore", "src"], out
    print("PASS the consumer is not replaced by a sibling link")

    #  e. A clone named by commit id must be at that commit: a clone that
    #     ends anywhere else fails the step before it is linked.
    pinned = run("git", "-C", str(source), "rev-parse", "HEAD", env=env).stdout.strip()
    job = root / "linux-head"
    auth = job / "git-auth"
    auth.mkdir(parents=True)
    for item in (HERE.parent / "git-auth").iterdir():
        if item.is_file():
            (auth / item.name).write_bytes(item.read_bytes())
    real_clone = auth / "authenticated-clone.sh"
    real_clone.rename(auth / "real-authenticated-clone.sh")
    real_clone.write_text(
        '#!/usr/bin/env bash\n'
        'bash "$(dirname "$0")/real-authenticated-clone.sh" "$@" || exit\n'
        'while [ "$#" -gt 0 ]; do [ "$1" = --dest ] && dest=$2; shift; done\n'
        'git -C "$dest" -c user.name=F -c user.email=f@example.invalid '
        '-c commit.gpgsign=false commit -q --allow-empty -m moved\n')
    paths, result = provision("linux-head", "Linux", auth_dir=auth, RUNQUOTA_REF=pinned)
    out = result.stdout + result.stderr
    assert result.returncode == 1, out
    assert f"after cloning, not at the pinned {pinned}" in out, out
    assert not (job / "work" / "runquota").exists(), out
    paths, result = provision("linux-head-ok", "Linux", RUNQUOTA_REF=pinned)
    assert result.returncode == 0, result.stdout + result.stderr
    print("PASS a clone that is not at the pinned commit fails before it is linked")

    # 4. Windows: the env.ps1 list, every clone under the destination.
    # The built-in test-certificates-tools default is a fixed revision the
    # fixture remote does not have; name its branch instead.
    paths, result = provision("windows", "Windows", TEST_CERTIFICATES_TOOLS_REF="dev")
    out = result.stdout + result.stderr
    for name in WINDOWS_CLONES:
        assert (paths["dest"] / name / "version").is_file(), (name, out)
        assert not (paths["consumer"] / name).exists(), (name, out)
    assert git_status(paths["consumer"], env) == "", git_status(paths["consumer"], env)
    print("PASS Windows: every env.ps1 sibling under RUNNER_TEMP, the consumer unchanged")

    # 5. A destination inside the consumer's checkout is refused, before any
    #    clone, and nothing is written there.
    paths, result = provision("linux-inside", "Linux", destination="consumer")
    out = result.stdout + result.stderr
    assert result.returncode == 2, out
    assert "is inside the consumer's checkout" in out, out
    assert not paths["dest"].exists(), out
    assert git_status(paths["consumer"], env) == "", git_status(paths["consumer"], env)
    print("PASS a destination inside the consumer is refused")

    # 6. "Inside" means whole path components: a directory whose name merely
    #    starts with the consumer's (`consumer2` beside `consumer`) is not
    #    inside it and is accepted.
    job = root / "linux-prefix"
    paths, result = provision("linux-prefix", "Linux",
                              destination=str(job / "work" / "consumer2" / "rbsrc"))
    out = result.stdout + result.stderr
    assert result.returncode == 0, out
    assert (job / "work" / "consumer2" / "rbsrc" / "runquota" / "version").is_file(), out
    assert git_status(paths["consumer"], env) == "", git_status(paths["consumer"], env)
    print("PASS a sibling directory sharing the consumer's name prefix is not inside it")

    # 7. A trailing slash does not hide a destination inside the consumer,
    #    nor does naming the consumer's checkout itself.
    for case, suffix in (("linux-slash", "rbsrc/"), ("linux-itself", "")):
        job = root / case
        consumer = job / "work" / "consumer"
        paths, result = provision(case, "Linux", destination=f"{consumer}/{suffix}")
        out = result.stdout + result.stderr
        assert result.returncode == 2, (case, out)
        assert "is inside the consumer's checkout" in out, (case, out)
        assert git_status(paths["consumer"], env) == "", git_status(paths["consumer"], env)
        assert sorted(p.name for p in consumer.iterdir()) == [".git", ".gitignore", "src"], case
    print("PASS a trailing slash or the checkout itself is refused")

    # 8. A symlink from outside into the consumer's checkout does not hide a
    #    destination inside it: refused before any clone, nothing written.
    job = root / "linux-symlink"
    (job / "outside").mkdir(parents=True)
    (job / "outside" / "into").symlink_to(job / "work" / "consumer",
                                          target_is_directory=True)
    paths, result = provision("linux-symlink", "Linux",
                              destination=str(job / "outside" / "into" / "rbsrc"))
    out = result.stdout + result.stderr
    assert result.returncode == 2, out
    assert "is inside the consumer's checkout" in out, out
    assert "reprobuild-provision: fixture/runquota" not in out, out
    assert sorted(p.name for p in paths["consumer"].iterdir()) == [".git", ".gitignore", "src"], out
    print("PASS a destination reached through a symlink into the consumer is refused")

    # 9. A dangling link where the sibling link goes (left by an earlier job
    #    on a self-hosted runner, its target since emptied) is replaced; a
    #    live one would not be (case 3 covers a real directory).
    job = root / "linux-dangling"
    (job / "work").mkdir(parents=True)
    (job / "work" / "runquota").symlink_to(job / "gone" / "runquota")
    paths, result = provision("linux-dangling", "Linux")
    out = result.stdout + result.stderr
    assert result.returncode == 0, out
    link = job / "work" / "runquota"
    assert link.is_symlink() and link.resolve() == (paths["dest"] / "runquota").resolve(), out
    print("PASS a dangling ../runquota link is repointed at the new clone")
