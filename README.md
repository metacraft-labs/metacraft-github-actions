# metacraft-github-actions

Shared GitHub Actions for metacraft-labs projects

## Tool pins

[`pins/`](pins/README.md) holds the organisation's one pin of each real tool:
`pins/reprobuild.json`, `pins/agent-harbor.json` and, where it is used,
CodeTracer. `setup-reprobuild` and `setup-dev-env` install the Reprobuild pin
by default, and Nix consumers read the pins through this repository's flake
output `pins`. A change to a pin is gated by the `pins-gate` check.

## Naming these actions by commit, and replaying a run

Name every action of this repository by a full 40-character commit:

```yaml
- uses: metacraft-labs/metacraft-github-actions/setup-dev-env@<sha> # a full 40-hex commit
```

Never `@dev`, another branch, a tag or a short SHA. Whoever can move a
branch or a tag chooses what every job that names it runs, with that job's
secrets and on its runners, and a moved ref leaves no trace in the calling
repository. A full commit cannot be moved. The actions here already run each
other only by commit (below), and `tools/check-action-pins.py` refuses any
other reference to an organisation action in this repository.

To take a new revision, change the commit in the calling workflow, in a
reviewed change of that repository. Take the commit a landing record names
for this repository (a commit on `dev` or `agents`), not whatever `dev` is
that day.

The rule replaces "consumers follow `dev`" (operator, 2026-12-01), which
made an organisation-wide upgrade a single merge here, and for the same
reason made a single push here a change to every consumer's CI.

### Moving a caller onto a commit

1. Replace `@dev` (or any other ref) on every `uses:` line that names this
   repository with the commit.
2. `setup-dev-env` with `app-id`/`app-private-key` or `gh-token`: add
   `repositories:` naming every private repository the action reads, and
   wrap each later step that fetches private repositories (`nix develop`,
   `dev-exec`, `git fetch`, `cargo`, `repro`) in `refresh-build-auth`
   (`run:` plus its own `repositories:`). Until 2027-02-01 a call without
   `repositories:` runs in compatibility mode instead of failing
   ([setup-dev-env README, "Compatibility mode"](setup-dev-env/README.md#compatibility-mode)).
   That includes a call with only `gh-token`. With `repositories:`, a
   `gh-token` that can write, or can read any other repository, is refused:
   limit it, or switch to `app-id`/`app-private-key`. A job whose sources are
   all public passes no token at all.
3. `refresh-build-auth`: move the command of the step that followed it into
   its `run:`, and name `repositories:` (see `refresh-build-auth` below). It
   no longer renews a job-wide credential.
4. `actions/create-github-app-token`: pin
   `f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc # v3.4.0`, name
   `repositories:` and `permission-contents: read`, and pass `client-id:`
   (the App's public client id) where the key is one App's.
5. A GitHub App private key goes only to the key input of one of those
   minting steps, at a commit
   [`check-app-key-flow/policy.json`](check-app-key-flow/policy.json)
   lists: never to `run:`, `env:`, a composite or another action. Add the
   [`check-app-key-flow`](check-app-key-flow/README.md) step (warn by
   default); once it reports nothing, list the repository under `refuse`
   there and every finding fails its CI.

### Which commit a run used

A job that names an action by commit runs that commit; the workflow file
says which. A job that still names `@dev` (a caller not yet moved) resolves
`dev` once per job, in **Set up job**, before any step, and logs it there:

```text
Download action repository 'metacraft-labs/metacraft-github-actions@dev' (SHA:dd913dd7278ffbba3db809ca19d2c3c43970f70e)
```

Every action the job names `@dev` comes from that one download. The
`Download action repository` lines that name a 40-character commit instead
are the nested actions: an action of this repository runs another one of
this repository only by commit (`setup-dev-env` runs `setup-reprobuild`,
`clone-siblings` and `setup-nix`, `setup-reprobuild` runs `setup-nix` and
`reprobuild-provision`), so they are the same for every run of that `dev`
commit. The action itself cannot print its commit: the runner downloads
an archive without `.git` and exposes only the ref (`dev`), and asking GitHub
for `dev` while the step runs can name a later commit than the one the job
downloaded.

A job that runs the actions from a checkout, as in the next section, has no
such line for them. Its report step logs the same thing in the same form, and
adds it to the run's summary page:

```text
metacraft-github-actions: mga-ref 'dev' (SHA:dd913dd7278ffbba3db809ca19d2c3c43970f70e)
```

To read it back from a run, for both kinds of job:

```sh
gh run view <run-id> -R <owner>/<repo> --log |
  grep -oE "metacraft-github-actions(@dev'|: mga-ref '[^']*') \(SHA:[0-9a-f]{40}\)" | sort -u
```

`gh run view --log` labels the Set up job lines `UNKNOWN STEP`; the line is
there all the same. The web view shows it under **Set up job**. Job logs
expire with the repository's log retention (90 days by default).

### Replaying a run at that commit

For a workflow that names the actions by commit, GitHub's **Re-run jobs**
runs the same commit again. The pattern below is for running the actions at
another commit without editing the workflow, for example to try a candidate
fix that is on `agents`. It runs them from a checkout of this repository
chosen by a `workflow_dispatch` input `mga-ref`.

The canonical snippet's default is `dev`, so a pull request, push or
merge-queue run of a workflow that copies it unchanged runs the actions of
whatever `dev` is: exactly the moving reference the previous section rules
out. A workflow that adopts it replaces `'dev'` in the input default and in
the three `inputs.mga-ref || 'dev'` expressions with the commit it pins. The
snippet keeps `dev` because `replay/test-replay-snippet.py` checks it
against this repository's own `dev`.

```yaml
on:
  workflow_dispatch:
    inputs:
      mga-ref:
        description: >-
          metacraft-github-actions revision to run its actions from: dev, or
          the 40-character commit a previous run reported, to replay it.
        type: string
        default: dev
```

and, in each job, after the job's own checkout and before the first action of
this repository:

```yaml
# BEGIN mga-ref
- name: Check mga-ref
  shell: bash
  env:
    MGA_REF: ${{ inputs.mga-ref || 'dev' }}
  run: |
    set -euo pipefail
    LC_ALL=C
    if [[ "$MGA_REF" != dev && ! "$MGA_REF" =~ ^[0-9a-f]{40}$ ]]; then
      printf "::error::mga-ref must be 'dev' or a full commit id (40 characters, 0-9 and a-f), not %q\n" "$MGA_REF"
      exit 1
    fi

- name: Check out metacraft-github-actions at mga-ref
  uses: actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5.1.0
  with:
    repository: metacraft-labs/metacraft-github-actions
    ref: ${{ inputs.mga-ref || 'dev' }}
    path: .mga
    # The whole history: the next step looks for the commit in it.
    fetch-depth: 0
    persist-credentials: false

- name: Report the metacraft-github-actions revision
  shell: bash
  env:
    MGA_REF: ${{ inputs.mga-ref || 'dev' }}
  run: |
    set -euo pipefail
    sha="$(git -C .mga rev-parse HEAD)"
    if [[ "$MGA_REF" =~ ^[0-9a-f]{40}$ && "$sha" != "$MGA_REF" ]]; then
      echo "::error::.mga is at $sha, not the requested $MGA_REF"
      exit 1
    fi
    # GitHub also serves commits of forks by their id.
    branch=
    for name in dev agents; do
      # show-ref reads this very ref, never a tag of a similar name.
      if tip="$(git -C .mga show-ref --verify --hash "refs/remotes/origin/$name" 2>/dev/null)" &&
        git -C .mga merge-base --is-ancestor "$sha" "$tip"; then
        branch=$name
        break
      fi
    done
    if [ -z "$branch" ]; then
      echo "::error::mga-ref $sha is on neither dev nor agents of metacraft-github-actions"
      exit 1
    fi
    echo "metacraft-github-actions: mga-ref '$MGA_REF' (SHA:$sha)"
    echo "metacraft-github-actions \`$MGA_REF\` = \`$sha\`; replay with mga-ref=$sha" >>"$GITHUB_STEP_SUMMARY"
    if exclude="$(git rev-parse --git-path info/exclude 2>/dev/null)"; then
      mkdir -p "$(dirname "$exclude")"
      grep -qxF /.mga/ "$exclude" 2>/dev/null || echo /.mga/ >>"$exclude"
    fi

# END mga-ref
```

then name each action by its path in that checkout:

```yaml
- uses: ./.mga/setup-reprobuild
- uses: ./.mga/setup-dev-env
```

`mga-ref` is `dev` or a full commit id: 40 characters, `0-9` and `a-f`. The
first step fails the job for any other value, such as a branch, a tag, a short
id, capitals or a trailing blank, before this repository is checked out. An
empty value means the default. The commit has to be on this repository's `dev`
or `agents`: the report step looks for it in their history and fails the job
before any action runs from the checkout. A later step with `if: always()` still
runs after such a failure, so it must not use `./.mga/`.

A pull request, push or merge-queue run has no `inputs`, so it checks out
the default (`dev` in the snippet as written; the pinned commit once it is
adopted). To replay a failed run, take the SHA its log reports (previous section)
and dispatch the workflow on the same branch or tag:

```sh
gh workflow run <workflow>.yml -R <owner>/<repo> --ref <branch-or-tag> -f mga-ref=<sha>
```

`replay/example-workflow.yml` is the whole pattern in one workflow, and the
canonical copy of the snippet; `replay/test-replay-snippet.py` checks that this
section quotes it exactly and runs its check and report steps, the latter
against a real checkout.

Why this shape:

- **The checkout is `actions/checkout`, not an action of this repository.** A
  composite action named `@dev` runs at `dev` whatever it is asked to do, and
  cannot run another action by a computed path. A helper that checked out this
  repository would itself have to be named `@dev` (so a broken `dev` breaks
  the replay meant to get around it) or by a commit (the pin the rule removes).
  `actions/checkout` and the inline steps involve no code of this
  repository before the chosen revision, so any commit of `dev` or `agents` can
  be replayed, including commits from before this section existed.
- **The check and report steps are inline for the same reason.** A script in
  this repository would be missing from older commits. The report step refuses
  a checkout that is not at a requested full SHA, or whose commit is on neither
  `dev` nor `agents`, and adds `/.mga/` to the caller's `.git/info/exclude` so
  the checkout does not show up as untracked.
- **One checkout per job serves every action in it.** `setup-reprobuild` and
  `setup-dev-env` read `pins/reprobuild.json` from their own directory, so in
  a job that runs both they read the same pin file, as they do when the runner
  resolves `@dev` once for the job.
- **Actions here run each other by commit, never `@dev`.** A nested `@dev`
  would resolve at the time of the replay, not to `mga-ref`.
  `replay/test-replay-snippet.py` refuses one, and
  `setup-reprobuild/test-install-release.py` fails until a nested
  `setup-nix` or `setup-reprobuild` names the newest commit that changes
  what it runs. A fix to `setup-nix` therefore lands in three commits: the
  fix, the move of `setup-reprobuild`'s `setup-nix` pin to it, then the move
  of `setup-dev-env`'s `setup-nix` pin to the fix and of its
  `setup-reprobuild` pin to the second commit. The pull request must be
  merged with a merge commit, so that those commits stay in the history.
- **A reusable workflow cannot do this.** It runs as jobs of its own and
  cannot set up the caller's job.

What a replay does not reproduce:

- **`setup-nix` at a commit from before 2026-12-01.** Nested actions are
  named by commit, so a replay runs the ones `mga-ref` names, and the pin
  file is the one at `mga-ref`. Until 2026-12-01 `setup-reprobuild` and
  `setup-dev-env` ran `setup-nix@dev`; a replay at such a commit runs the
  `setup-nix` of `dev` at the time of the replay.
- **The caller's own revision.** `gh workflow run --ref` runs the head of that
  branch or tag, not the merge commit a pull request run tested.
- **Anything else the run resolved when it ran:** other actions' tags,
  runner images, and the state of caches and siblings.

## Reprobuild provisioning mode

For `dev-exec repro build` and `dev-exec repro test`, an explicit
`--tool-provisioning` argument passes unchanged; otherwise Repro uses
`REPRO_TOOL_PROVISIONING` when set, else the project's declared default. On a
NixOS runner, `setup-dev-env` exports `REPRO_TOOL_PROVISIONING=nix` unless the
job already set it, because NixOS cannot run the generic-Linux tool tarballs
the other modes fall back to. The wrapper does not select PATH mode. It runs
these commands inside the project's environment, as a developer does, so a
`path`-mode tool comes from that environment's `PATH`. It adds
`--daemon=off` only when no daemon selector is supplied. Generic commands retain
the setup project's environment, the caller's working directory and child status.
Projects declare their platform-specific tool realizations in `repro.nim`, rather
than installing tools or rewriting PATH in their workflows.

## Prepare inputs before long running gates

[`prepare-repro-envs`](prepare-repro-envs/README.md) enters the caller's existing
SDK shell and activates each later project's normal Repro environment while
credentials are valid. Bootstrap and activation refusals are infrastructure
failures, with the SDK's original diagnostic and status preserved. It selects
no compiler, provisioning mode or package pin.

## Release tools

`.github/workflows/release-tools.yml` builds the caller's declared target
inventory, verifies transferred artifacts, and publishes only tag-triggered
releases with a successful dry run for the same source commit. Dispatches are
dry runs. Product build and smoke-test scripts remain in the caller.

Planning, assembly, publication and the Linux x64 build run on the standard
`ubuntu-24.04` runner. A Linux x64 target that names `eph-linux-x64-release`
is built there too; a self-hosted capability array needs `ephemeral` and
`x86-64-v3`. Every capability array names exactly its target's own system and
architecture (`linux`, `macos` or `windows`; `x64` or `arm64`). The
shared `CI_RUNNER_MODE` selector decides the other targets. A POSIX target may declare
`hostedRunner` alongside its existing `runner`; the planner uses that alternative
only when the selector chose hosted. Allowed alternatives are Linux x64 on
`ubuntu-24.04` and macOS ARM64 on `macos-26`. Each requires `runnerMigration`
with the exact source version, a nonempty owner and a `followup` tracking ID:
the dated slug of the internal issue that owns the migration, such as
`2026-09-24-example-runner-migration`. URLs are rejected, so a public release
spec never names where the tracker lives.
The planner rejects expired or incomplete exceptions even on the fallback route.
Existing Linux/Windows ARM64 migration entries keep their explicit native routes.

The first-release scope and migration ownership are tracked internally.
Runner selection does not change artifact membership, signatures, installer
checks, Linux portability checks or publication requirements.

## `refresh-build-auth`

Runs one bash command (`run:`, required) with an App installation token
limited to the repositories it names (`repositories:`, required) and to
`contents: read` unless the caller asks for more (`contents-permission: write`,
or `permissions:` as `name:level` pairs; no write level is granted to a
`pull_request`, `pull_request_target` or `merge_group` run). The token GitHub
returns is checked against the request: one that carries any other permission
or repository is revoked and the step fails. The token is never written to
`GITHUB_ENV`, a netrc, Git or Nix configuration, or any file a later step can
read.

It mints only in a run whose head is shown to be in the calling repository:

- a run whose payload names a pull request, when the head's repository is this
  one;
- otherwise a `push`, `release`, `schedule`, `workflow_dispatch` or
  `repository_dispatch` run.

Any other run fails before the App key enters a step. That includes every
merge queue run (`merge_group`, and any run on the queue's own branch), because
it does not name the repositories its pull requests come from. `setup-dev-env`
with `repositories:` mints under the same rule, but goes on without a token,
with a warning. So a job that reads private repositories does not run in a
merge queue (`if: github.event_name != 'merge_group'`): it runs for the pull
request and after the merge. That holds for every flavor, `nix` included,
whether the job reads them as sibling clones or as a dev shell's flake inputs.
A job that reads only public repositories needs no token and can run there.
So can a job that gives `setup-dev-env` no `app-id`, but its own read-only
`gh-token` for exactly the `repositories:` it names.

The payload shows where a run started, not what its workflow checks out later.
A workflow that checks out a commit named in its inputs or in a dispatch
payload has to make sure itself that the commit is this repository's.

It is a composite action, and its command never runs
under a process that holds the App private key (a process of the same user can
read the environment of its ancestors, `/proc/<pid>/environ` on Linux). After
that check:

1. The mint step is the only one that receives the key. It mints the token,
   checks the grant and exits, starting no process.
2. The command's step runs `run:` with the token in its environment only
   (`GH_TOKEN`, a Git credential helper for `https://github.com` that
   overrides the job's, and an `access-tokens` line appended to `NIX_CONFIG`
   that keeps other hosts' entries). Pass the command's own variables with
   `env:` on the step.
3. The last step revokes the token, whether the command passed or failed.

A step that needs only a token in its own environment, with no command of
the action's, mints it with `actions/create-github-app-token` (naming
`repositories:`) and sources `refresh-build-auth/step-token-env.sh` with the
token in that step's `env:`.

```yaml
- name: Package
  uses: metacraft-labs/metacraft-github-actions/refresh-build-auth@<sha>
  with:
    app-id: ${{ vars.CI_CLONE_APP_ID }}
    private-key: ${{ secrets.CI_CLONE_APP_PRIVATE_KEY }}
    repositories: reprobuild runquota
    run: nix develop --command just package
```

Nix's access tokens for other hosts are kept: a step before the mint reads
Nix's effective `access-tokens` as JSON (`nix config show --json`), and the
command's `access-tokens` line carries every entry but github.com's.

Called this way it leaves no credential for later steps, and `setup-nix`
installs none. Only compatibility mode, until 2027-02-01, does:
`setup-dev-env` or `refresh-build-auth` called with the App key and without
`repositories:` hands later steps a read-only token that is revoked when the
job ends, and `setup-dev-env` called with `gh-token` alone hands them that
token with all its permissions, which the caller revokes. A step that needs a
token runs inside `refresh-build-auth`.

### A step longer than the token

An installation token lives one hour, and `refresh-build-auth` mints one per
command, with no renewal. A command that fetches more than an hour after it
starts fails. Make it fetch nothing: run a prefetch inside
`refresh-build-auth` first (build or archive the flake inputs and dev shell
it uses, `cargo fetch`, clone the Git dependencies to local mirrors), then
run the long command with no GitHub credential and offline settings
(`CARGO_NET_OFFLINE=true`, no GitHub `access-tokens`), so that anything not
prefetched fails at once and names its URL.

## `check-app-key-flow`

Reports every place a GitHub App private key goes other than the key
input of a minting step at a commit
[`check-app-key-flow/policy.json`](check-app-key-flow/policy.json) lists.
`warn` (the default) annotates and never fails; `refuse` fails, and a
repository listed under `refuse` in the policy is refused whatever its
workflow asks. This repository is listed. See
[`check-app-key-flow/README.md`](check-app-key-flow/README.md).

## `evict-stale-git-credentials`

Removes credential-bearing keys (`http.*.extraheader`, `url.*x-access-token*`)
from a reused self-hosted runner's `~/.gitconfig`. Run it as a job's first
step, before `actions/checkout`: a stale owner-scoped `extraHeader` there
outranks checkout's fresh one and makes checkout fail with "could not read
Username". It is a remote action because it has to be on disk before any git
operation runs, and the runner downloads actions without git. Pin it by SHA:

```yaml
- uses: metacraft-labs/metacraft-github-actions/evict-stale-git-credentials@<sha>
```

## `git-auth`

Runs a bash script with the job's scoped GitHub credential, delivered through
a private `GIT_CONFIG_GLOBAL` file. Use it for any step whose Git access goes
through Repro, such as `repro develop` cloning a private sibling.

A credential in numbered Git configuration (`GIT_CONFIG_COUNT`,
`GIT_CONFIG_KEY_n`, `GIT_CONFIG_VALUE_n`, what
`refresh-build-auth/step-token-env.sh` gives one step) reaches plain `git`.
Repro deliberately removes numbered configuration from the Git commands it
runs for another repository, so in the same step `git ls-remote` succeeds and
`repro develop` fails with `could not read Username for
'https://github.com'`. Git reads a global configuration file named by
`GIT_CONFIG_GLOBAL` through that boundary.

```yaml
- uses: metacraft-labs/metacraft-github-actions/git-auth@<sha>
  with:
    gh-token: ${{ steps.ci_token.outputs.token }}
    working-directory: ${{ github.workspace }}
    run: |
      nix develop .#ci --command repro develop --all --reset --into=..
```

| Input               | Default          | Meaning                                                            |
| ------------------- | ---------------- | ------------------------------------------------------------------ |
| `gh-token`          | (required)       | The script's token. An empty value fails the step.                 |
| `token-owner`       | `metacraft-labs` | Whitespace-separated owners the credential is scoped to.           |
| `working-directory` | `.`              | Directory the script runs in.                                      |
| `run`               | (required)       | The script. It runs under `bash -eo pipefail`, like a `run:` step. |

The action writes an owner-scoped Git credential helper
(`git-credential-job-token.sh`), and the ssh-to-https `insteadOf` rewrites
that carry no credential, to a `0600` file in a private directory under
`RUNNER_TEMP`, and the token into a `0600` file beside it. The action then sets `GIT_CONFIG_GLOBAL`
and `GIT_CONFIG_NOSYSTEM=1`, clears the inherited numbered configuration, runs
the script, and deletes its own files however the script exits. The token is
not put in a URL, an argument list, a checkout or a persistent configuration
file.
`GH_TOKEN` is not exported to the script, and the derived header is printed
only as an `::add-mask::` command. The credential logic is the same
`scoped-git-auth.sh` that `clone-siblings` and `setup-dev-env` use.

An empty `gh-token` is an error, not an anonymous run. A private clone without a
credential fails later, as a 404 or a username prompt that does not name the
missing token.

The step needs only Bash and coreutils on the runner's `PATH`, so it runs on
nix-darwin runners before any dev shell. Its contract suite is
`git-auth/test-private-global-config.py`. Run it with `--repro <cli>` to add
the real `repro develop` cases, including the control that shows numbered
configuration alone does not reach Repro's clone.

## `assert-workflow-triggers`

Fails when a workflow's `push` / `pull_request` branch filters do not name the
branch the repository actually merges into.

A filter naming a branch the repository does not have is not an error. It
produces no run, silently and permanently, and an empty check list on a
mainline commit looks exactly like a clean one. This repository's own
`test.yml` said `branches: [main]` while its mainline was `dev`; a sweep
afterwards found the same defect in 33 workflows across 22 repositories.

Add it to any workflow that already checks the repository out:

```yaml
- uses: metacraft-labs/metacraft-github-actions/assert-workflow-triggers@<sha>
```

The action declares a Node 24 runtime and passes that executable to its
filesystem helpers. Only Bash is required on the caller's `PATH` when the
mainline is explicit; automatic mainline detection also needs Git. The filter
scanner uses Bash builtins, and Node finishes each file read before scanning
or exempting it. Failed reads or origin listings are errors even if they have
produced partial output. No tools or packages are downloaded by the action.
The direct shell command requires Node 20 or 24 for file I/O (provided by this
repository's `shell.nix`), or an explicit executable in `WORKFLOW_TRIGGERS_NODE`.

The optional `workflows` input retains Bash word splitting and pathname
expansion in the caller's working directory. An empty input discovers both
workflow suffixes in the caller's `.github/workflows` directory. Input text is
never evaluated as shell code. Failed or empty enumeration is an error, even
when an incomplete enumeration has already emitted a valid filename.

The mainline is detected from the branches that exist on `origin`, in this
order — `dev`, then `latest`, then `live`. Detection has no `main` fallback: a
repository that has not migrated has nothing to enforce, and guessing `main`
would be the very assumption the guard exists to catch. Product-adapted forks,
whose mainline is a product name, state it:

```yaml
- uses: metacraft-labs/metacraft-github-actions/assert-workflow-triggers@<sha>
  with:
    mainline: codetracer
```

Workflows filtered only by `tags:` are release triggers, not branch triggers,
and pass unchanged. A workflow that genuinely must not run on the mainline —
a deploy belonging to one environment branch — says so in the file, with a
reason, which is checked for and cannot be left blank:

```yaml
# ci-mainline-exempt: deploys the hosted app; `cloud` is the deploy branch
```

## `refresh-workspace-lock`

Moves a stale sibling pin in a **record store**, and is the only thing in this
repository that can.

> **Record-store projects only.** By default a repo's sibling pins live in its
> committed `repro.lock` (`clone-siblings` / `setup-dev-env` `lock-store:
committed`), and moving one is an ordinary commit: `repro lock refresh` in the
> repo inside its workspace, then commit the lock. This action, and
> `publish-workspace-lock`, matter only for a project that opted into a team
> record store with `lock-store: record-store`
> (reprobuild-specs/Unified-Locking-And-Hooks.md §14).
>
> **`publish-workspace-lock` has no caller.** Every per-repo
> `publish-workspace-lock.yml` called it without `lock-store`, so under the
> default it published nothing (§14.6: a committed lock travels with the merge
> commit, so there is nothing to re-anchor), and those workflows are being
> removed (from 2026-10-14). The action is kept only for a project that opts into a record
> store; such a project adds a caller that passes `lock-store: record-store`.

A workspace lock record is keyed by a commit of the repo it describes, and it is
generated by that repo's local pre-push gate from a workspace that actually
existed. `publish-workspace-lock` then _carries_ that record onto each mainline
commit: every sibling pin copied verbatim, precisely one field changed. That
carry is correct and must not refresh — a refreshed pin would state a fact about
a workspace nobody ever had, and a fabricated lock succeeds silently where a
missing one fails loudly with a named remedy.

The consequence is that a pin only moves when a _new_ commit gets a lock
generated in a workspace where the sibling is newer. Without that, a repo locked
months ago re-anchors the same stale pin onto every future push, and a fix
landed in a sibling never reaches its cross-repo CI.

So this action materialises nothing by itself: it is handed a real workspace,
runs the real `repro ws lock` in it, and proposes the result as a **pull
request** — so the refreshed composition is _built by that pull request's own
CI_ before anything is published, and the existing carry propagates it from the
merge onward.

It never writes a lock. It runs the generator and carries what the generator
wrote, or it refuses and says why. In particular it refuses a changed lock whose
`[lock] created_at` does not show that _this run_ produced it, so a dirty
checkout cannot become a published record under its name.

**The dry run is the default.** It reports every pin that would move and then
restores the checkout to the bytes it found, so it can be scheduled on a busy
fleet and still be informative.

A per-repo caller. The workspace has to exist before this step: on a runner
that keeps one, point `workspace-root` at it; otherwise materialise it first
(`repro workspace init metacraft-labs`) and point at that.

The refresh step reads the workspace's private repositories and pushes the
proposal branch with this action's `gh-token`, handed to that step's processes
only (`refresh-build-auth/step-token-env.sh`); no setup step installs a
credential for later steps. A job that pushes (`dry-run: "false"`) mints that
token with `repositories:` naming what the refresh reads and the repo it
pushes to, and `permission-contents: write`.

```yaml
name: refresh workspace lock

on:
  schedule:
    - cron: "17 4 * * 1"
  workflow_dispatch:
    inputs:
      dry-run:
        description: "false opens a proposal branch"
        default: "true"

# ci-mainline-exempt: scheduled maintenance; it proposes a branch and never
# runs on a mainline push.

jobs:
  refresh:
    # A private repo cannot use a GitHub-hosted runner in this org, and this job
    # needs a workspace on disk in any case.
    runs-on: [self-hosted, linux, X64]
    steps:
      - uses: actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5.1.0
        with:
          persist-credentials: false

      - id: ci_token
        uses: actions/create-github-app-token@f418cff399f7aef4c2f0ad47e25ca7a6abbdd6fc # v3.4.0
        with:
          client-id: Iv23linVdZiqmRzFNI5E # metacraft-labs-ci-token-provider (public)
          private-key: ${{ secrets.CI_TOKEN_PROVIDER_PRIVATE_KEY }}
          owner: metacraft-labs

      - uses: metacraft-labs/metacraft-github-actions/refresh-workspace-lock@<sha>
        with:
          gh-token: ${{ steps.ci_token.outputs.token }}
          workspace-root: ${{ runner.temp }}/ws
          # Leave this at its default until the schedule has produced a few
          # dry runs you agree with.
          dry-run: "true"
```

Outputs: `status` (`unchanged`, `would-refresh`, `refreshed`, `refused`),
`changed`, and `branch`.

## The CodeTracer pin and its Apple Silicon lock

`pins/codetracer.json` is the one CodeTracer revision that other repositories
consume: blocktracer's embedded SDK, reprobuild's `codetracer-src` and the
dotfiles' `codetracer` input. The pin format is in `pins/README.md`.
CodeTracer itself is not a consumer. Its own flake keeps its own independently
locked Reprobuild cohort, and nothing here changes that.

The first pin is `a7cddd8bce554f5d73a7636e2bad15605b71963c`, a commit on
CodeTracer `dev` (`"kind": "dev-commit"`). The pin format requires `version`
together with `kind`. Here `version` is `26.10.1`, the version CodeTracer
reports at that revision: `CodeTracerVersionStr` in its `src/ct/version.nim`
(`CodeTracerYear` 26, `CodeTracerMonth` 10, `CodeTracerBuild` 1), which is what
`ct --version` prints. Its `narHash` is what
`nix flake prefetch github:metacraft-labs/codetracer/<rev> --json` reports.
A `github:` tree has no submodules, so a consumer that needs CodeTracer's
submodules must fetch them separately.

The pin is not `a3986b0de1`, the revision blocktracer built against. That
revision's `repro.lock` pins `codetracer-image-diff` at `e002498eac`, a commit
that no longer exists on GitHub after that repository's history was rewritten.
CodeTracer `c2481fc45` repinned it. The macOS job failed on `a3986b0de1` while
it was provisioning the siblings, after the engine build and before the solve,
so the gate could never pass with that revision. The `plan` job now refuses
such a revision on Linux in seconds (below).

CodeTracer commits two solves: `repro.lock` (amd64-linux) and
`locks/arm64-macosx.lock`. Reprobuild solves a lock only for the platform it
runs on, so the darwin lock can be produced only on an Apple Silicon host. The
reusable workflow `.github/workflows/codetracer-mac-lock.yml` does that on a
GitHub-hosted arm64 macOS runner (`macos-26`), never on a fleet Mac. The `pins`
workflow calls it, with no inputs, only when `pins/codetracer.json`, the
workflow or `tools/codetracer-mac-lock.py` changed in a pull request, or in a
push that no pull request run already proved; never on the weekly schedule,
and on a manual dispatch of `pins` only when its `codetracer-mac-lock` input
asks (pins/README.md, "When the CodeTracer lock job runs"). It runs three
jobs:

1. `plan` runs on Linux. It refuses a malformed revision, and one that does
   not exist or has no `locks/arm64-macosx.lock`. It also reads the Reprobuild
   revision that CodeTracer's own `flake.lock` pins. Then, when credentials
   are available, it checks that every sibling revision named in
   `repro.lock` and `locks/arm64-macosx.lock` still exists on GitHub
   (`tools/codetracer-mac-lock.py siblings`). The self entry is skipped. The
   recipe-pinned siblings are checked too, because they appear in the locks.
   Each revision is looked up with `GET /repos/<owner>/<repo>/commits/<sha>`.
   Some siblings are private, so the lookup uses a read-only CI token
   provider token, held only in `GH_TOKEN` and sent only as a header, and
   only to `api.github.com`. A lock with no readable sibling entries is
   refused rather than passed.
   - GitHub answers 422 "No commit found" for a revision it does not have.
     The outcome is then `invalid-pin`, and the message names each missing
     `sibling@rev`. At `a3986b0de1` this names
     `codetracer-image-diff@e002498eac522ccc90c1dab4800e0b934bdc72fd`.
   - Any other answer means the revision could not be checked: no access, a
     deleted or renamed repository, or a server or network error after three
     tries. The outcome is then `unverified`, and the check fails as well.
   - Without credentials the check does not run, and the run is `skipped`,
     which fails.
2. `solve` runs on macOS:
   - It builds that Reprobuild exactly as CodeTracer's dev shell does, as the
     `reprobuild` input of `builtins.getFlake "github:metacraft-labs/codetracer/<rev>"`.
     It also takes the `reprobuild-packages` catalog that shell exports.
   - It puts every sibling at `repro.lock`'s revisions with
     `repro develop --all --reset`. Some of those siblings are private, so the
     clones are authenticated with a CI token provider token passed through
     `git-auth/scoped-git-auth.sh`.
   - `--all` skips each sibling that a recipe pins to an exact revision, and
     `lock refresh` refuses while any sibling is missing. So the job takes
     the names that `develop` reports as `pinned by recipe` and places them
     with a second `repro develop --all --only=<those> --reset`. The names
     are recorded in `result.json` as `recipe_pinned`.
   - It runs
     `repro lock refresh . --lock locks/arm64-macosx.lock --platform=arm64-macosx`.
     The committed darwin lock can pin a sibling at a different revision from
     `repro.lock`. In that case the refresh would refuse to move the pin
     "backward" to `repro.lock`'s revision. So exactly those siblings are
     passed as `--allow-pin-regression`, and they are recorded in
     `result.json` as `pin_regressions_allowed`. At `a7cddd8bc` there are six
     of them. The refresh still refuses any other regression.
   - It checks the result: the platform is `arm64-macosx`, every dependency
     revision equals `repro.lock`'s, and `reprobuild` and `reprobuild-packages`
     equal `flake.lock`'s. When the revision carries CodeTracer's own
     `scripts/check-platform-lock-pins.sh`, it runs that as well.
   - It uploads the solved lock, the committed lock, the log and `result.json`
     as the artifact `codetracer-arm64-macosx-lock-<rev>`.
3. `result` always runs and reports one of these outcomes:
   - `confirmed`: the solve equals the committed darwin lock, apart from its
     `self` entry.
   - `produced`: the solve differs. The artifact is the new lock.
   - `unsolvable`, `failed-checks`, `invalid-pin`, `unverified` or `failed`.
   - `skipped`: no credentials were available, as in a fork's pull request.
     Nothing was verified, so it fails too.

   `confirmed` and `produced` pass. Every other outcome fails, and
   `pins-gate` checks the outcome itself as well as the job's result. This job
   never pushes to CodeTracer. A produced lock reaches CodeTracer only through
   CodeTracer's own process.

To bump the pin:

1. Pick a commit on CodeTracer `dev`.
2. Rewrite `rev` and `narHash` (the prefetch command above), and `version`
   to what `src/ct/version.nim` gives at the new revision. Keep `kind`
   `dev-commit`. Change nothing else.
3. Open a pull request. The pins gate runs the macOS solve.
4. If the outcome is `produced`, commit the artifact's `arm64-macosx.lock` to
   CodeTracer as `locks/arm64-macosx.lock` through a CodeTracer pull request.
   Do this before the consumers move.

A bump is a deploy for every consumer, so it needs a review from the consuming
repositories' owners.

To run the solve by hand, use **Actions → codetracer-mac-lock → Run workflow**:

- With `rev` set, it solves any CodeTracer commit.
- With `expect: fail` and `negative-control: true`, it is the negative
  control. `"bash <4"` is added after the siblings are provisioned, next to
  the `"bash >=4"` CodeTracer declares. The run passes only if
  the solver itself reports UNSAT. That is either `repro lock refresh`'s own
  `solver UNSAT` (exit 3), or the solver's `[EUnsatisfiable]` raised by the
  recipe's interface extraction, which is how CodeTracer fails. Any other
  failure does not count, including one in provisioning or the engine build.
  A floor alone such as `"bash >=99999"` would not work as a control: the
  solver grounds a constraint with no upper bound at its floor, so that
  constraint solves.

The Linux half of the tool is tested by `python3 -I tools/test-codetracer-mac-lock.py`,
which `tools/lint.sh` and the `test` workflow both run.

## Contributor hooks on POSIX

Authorize the repository-local pinned SDK with `direnv allow`, then run commands
through `direnv exec . <command>`.
It supplies native Python, UV and Prek; the committed configuration requires
system Python and the canonical upstream checker execution path.

Select a measured Repro build. When changing the servicing engine, first run
`direnv exec . /absolute/path/to/repro hooks ensure --vcs .` to reconcile the
owning managed hooks normally. Then install the portable hook with
`direnv exec . python3 tools/install-canonical-hooks.py --repro /absolute/path/to/repro`.
The installer verifies its generated contract with that same selected engine;
a version string or dispatcher protocol alone does not establish a match.
It deliberately preserves the existing pre-push bytes, so an engine change
belongs in the preceding canonical reconciliation. It refuses unknown local
hooks, external hook paths and mismatched generated bodies.
Run `direnv exec . prek run --all-files` and the unchanged test workflow commands.
Native Windows formatter/tool provisioning remains an open qualification gap.

The additional real-engine hook integration controls are part of required local
qualification. Run `direnv exec . bash tools/lint.sh --repro /absolute/path/to/repro`
with the same measured servicing engine. This runs all five generated-hook
cases after the unchanged lint checks. They currently run locally, not in CI;
the no-argument CI lint does not acquire or guess a Repro engine.
