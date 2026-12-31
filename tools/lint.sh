#!/usr/bin/env bash
# Run the existing six workflow shellcheck inventories and real workflow lint.
set -eu
# Real-engine integration is explicit: CI's no-argument lint has no Repro
# dependency, and this script must not guess one from the ambient PATH.
repro=
if [ "$#" -ne 0 ]; then
  if [ "$#" -ne 2 ] || [ "$1" != "--repro" ]; then
    echo "usage: tools/lint.sh [--repro /absolute/measured/repro]" >&2
    exit 2
  fi
  case "$2" in
    /*) ;;
    *) echo "--repro requires an absolute measured executable path" >&2; exit 2 ;;
  esac
  if [ ! -f "$2" ] || [ ! -x "$2" ]; then
    echo "--repro requires an existing executable" >&2
    exit 2
  fi
  repro=$2
fi
# Git exports the repository it is working on to the hooks it runs:
# GIT_INDEX_FILE always, and GIT_DIR when the commit is made in a linked
# worktree. The pre-commit hook runs this script, and the tests below build
# scratch repositories with `git -C <tmp>`, which honours an inherited GIT_DIR
# over its -C directory. On 2026-11-26 a commit from a worktree of this repo
# sent tools/test-check-pins.py's scratch commits back into this repository's
# own pre-commit hook, recursing, and its scratch `git init` wrote
# `core.worktree` into the main checkout's config. Without these variables git
# finds each repository from its working directory, as it does outside a hook.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX \
  GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
shellcheck -S warning clone-siblings/resolve-sibling-rev.sh clone-siblings/resolve-sibling-rev-test.sh clone-siblings/clone-siblings.sh clone-siblings/clone-siblings-step-test.sh setup-dev-env/decide-sibling-strategy.sh setup-dev-env/provision-siblings-from-lock.sh setup-dev-env/reconcile-locked-sibling.sh setup-dev-env/sibling-strategy-step-test.sh setup-dev-env/decide-store-root.sh setup-dev-env/store-root-step-test.sh setup-dev-env/decide-tool-provisioning.sh setup-dev-env/tool-provisioning-step-test.sh setup-dev-env/decide-nix-install.sh setup-dev-env/nix-install-step-test.sh setup-dev-env/ensure-host-decompressors.sh setup-dev-env/ensure-host-decompressors-step-test.sh setup-dev-env/short-windows-temp.sh setup-dev-env/short-windows-temp-step-test.sh mirror-artifacts-s3/mirror.sh mirror-artifacts-s3/mirror-step-test.sh .github/assert-no-persisted-credential.sh
shellcheck -S warning publish-workspace-lock/anchor-workspace-lock.sh publish-workspace-lock/publish-workspace-lock.sh publish-workspace-lock/anchor-workspace-lock-test.sh publish-workspace-lock/publish-workspace-lock-step-test.sh
shellcheck -S warning refresh-workspace-lock/refresh-workspace-lock.sh refresh-workspace-lock/refresh-workspace-lock-test.sh
shellcheck -S warning setup-nix/configure-git-auth.sh setup-nix/configure-git-auth-test.sh setup-nix/write-nix-netrc.sh setup-nix/nix-netrc-test.sh setup-nix/remove-installer-download.sh setup-nix/tests/remove-installer-download-test.sh setup-nix/pinned-nix.sh setup-nix/tests/pinned-nix-test.sh setup-nix/job-nix-cache.sh setup-nix/tests/job-nix-cache-test.sh
shellcheck -S warning git-auth/scoped-git-auth.sh git-auth/git-credential-job-token.sh refresh-build-auth/step-token-env.sh refresh-build-auth/step-token-env-test.sh refresh-build-auth/run-step.sh git-auth/authenticated-clone.sh git-auth/authenticated-clone-test.sh git-auth/longpaths-test.sh reprobuild-provision/provision-reprobuild-siblings.sh reprobuild-provision/flake-lock-revisions.sh
shellcheck -S warning .github/assert-composite-run-size.sh .github/assert-no-url-embedded-credential.sh .github/assert-action-archive-size.sh .github/assert-action-archive-size-test.sh .github/assert-no-expression-in-manifest-prose.sh .github/assert-no-expression-in-manifest-prose-test.sh .github/assert-workflow-triggers-mainline.sh .github/assert-workflow-triggers-mainline-test.sh .github/assert-workflow-triggers-discovery-test.sh .github/assert-no-persisted-credential-test.sh
shellcheck -S warning tools/lint.sh .envrc
shellcheck -S warning setup-dev-env/record-windows-sdk.sh
shellcheck -S warning tools/update-pin.sh tools/check-fleet-repro-pin.sh tools/package-linux-pin-release.sh tools/scrub-bundle-store-references.sh tools/check-relocatable-bundle.sh tools/check-reprobuild-fits-workspace.sh setup-reprobuild/resolve-reprobuild-pin.sh setup-reprobuild/check-installed-repro.sh setup-dev-env/report-installed-repro.sh setup-reprobuild/substitute-repro-package.sh setup-reprobuild/install-pin-release.sh setup-reprobuild/export-nix-daemon-bin.sh setup-reprobuild/reveal-sibling-pin-ancestry.sh setup-reprobuild/link-reprobuild-source.sh
python3 - <<'PYTHON'
import pathlib, subprocess
files = set(subprocess.check_output(["git", "ls-files", "--", "*.py"], text=True).splitlines())
files.add("tools/install-canonical-hooks.py")
for name in sorted(files):
  path = pathlib.Path(name)
  compile(path.read_bytes(), name, "exec")
PYTHON
actionlint
# The consumer replay snippet is an example outside .github/workflows.
actionlint replay/example-workflow.yml
python3 git-auth/test-private-global-config.py
python3 git-auth/test-cargo-acquisition.py
python3 -I tools/test-check-pins.py
python3 -I tools/test-pin-release-tools.py
python3 -I tools/test-check-fleet-repro-pin.py
python3 -I tools/test-workspace-manifest-branches.py
python3 -I tools/check-pins.py
python3 -I replay/test-replay-snippet.py
python3 -I setup-reprobuild/test-resolve-reprobuild-pin.py
# shell.nix must provide pwsh 7. A host pwsh must not satisfy the check.
python3 -I tools/test-dev-shell-pwsh.py
REQUIRE_PWSH=1 python3 -I tools/test-run-with-silence-limit.py
REQUIRE_PWSH=1 python3 -I setup-reprobuild/test-limit-downloads.py
python3 -I setup-reprobuild/test-sibling-pin-ancestry.py
python3 -I setup-reprobuild/test-check-judged-siblings.py
python3 setup-dev-env/test-locked-sibling-reconciliation.py
python3 setup-dev-env/test-windows-sdk-receipt.py
python3 setup-dev-env/test-frozen-sibling-source.py
python3 setup-dev-env/test-repro-commit-output.py
shellcheck -S warning prepare-repro-envs/prepare.sh prepare-repro-envs/enter-shell.sh
python3 prepare-repro-envs/test.py
python3 setup-nix/tests/no-job-credential-test.py
bash refresh-build-auth/step-token-env-test.sh
python3 -I tools/test-codetracer-mac-lock.py
node --check refresh-build-auth/scoped-token.cjs
node --test refresh-build-auth/scoped-token-test.cjs
node --check setup-dev-env/action-token.cjs
node --test setup-dev-env/action-token-test.cjs
node --check assert-workflow-triggers/index.cjs
node --check .github/enumerate-workflows.cjs
node --check .github/read-workflow.cjs
node --check .github/assert-workflow-triggers-action-test.cjs
node --test .github/assert-workflow-triggers-action-test.cjs
node --check .github/assert-app-token-read-only.cjs
node .github/assert-app-token-read-only.cjs
node --test .github/assert-app-token-read-only-test.cjs
bash .github/assert-no-persisted-credential-test.sh
node .github/assert-self-hosted-fork-guard.cjs
node --test .github/assert-self-hosted-fork-guard-test.cjs
python3 -I tools/check-action-pins.py
python3 -I tools/test-check-action-pins.py
python3 -I tools/check-run-expressions.py
python3 -I tools/test-check-run-expressions.py
python3 -I tools/check-locked-nixpkgs.py
python3 -I tools/test-check-locked-nixpkgs.py
python3 -I tools/test_check_app_key_flow.py
python3 -I check-app-key-flow/test-run.py

if [ -n "$repro" ]; then
  cwd_report="$(mktemp -d "${TMPDIR:-/tmp}/repro-wrapper-cwd.XXXXXX")"
  python3 setup-dev-env/test-repro-wrapper-cwd.py --repro "$repro" --report "$cwd_report/result.json"
  python3 prepare-repro-envs/test-real.py --repro "$repro" --report-directory "$cwd_report/prepare-repro-envs"
  python3 tools/test-install-canonical-hooks.py --repro "$repro"
  python3 git-auth/test-private-global-config.py --repro "$repro"
  python3 git-auth/test-cargo-acquisition.py --repro "$repro"
fi
