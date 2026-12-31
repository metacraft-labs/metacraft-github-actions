# setup-dev-env

CI-side replay of the repository's deterministic dev environment.

After this composite action runs, subsequent steps invoke
`dev-exec <cmd>` to execute any command inside the same env that
a developer uses locally:

| flavor        | `dev-exec <cmd>` resolves to                                              |
| ------------- | ------------------------------------------------------------------------- |
| `nix`         | `nix develop [--override-input …] -c <cmd>`                               |
| `windows-diy` | `<cmd>` (env from `env.ps1` already loaded)                               |
| `reprobuild`  | Setup-project Repro environment, retaining the command's caller directory |

See the policy doc for the design rationale:
[metacraft-dev-guidelines/policies/ci-shared-dev-env.md](https://github.com/metacraft-labs/metacraft-dev-guidelines/blob/latest/policies/ci-shared-dev-env.md).

## Quick start

```yaml
jobs:
  test:
    strategy:
      matrix:
        include:
          - env: nix
            os: ubuntu-latest
          - env: windows-diy
            os: windows-latest
    runs-on: ${{ matrix.os }}
    steps:
      - uses: actions/checkout@11d5960a326750d5838078e36cf38b85af677262 # v4.4.0
      - uses: metacraft-labs/metacraft-github-actions/setup-dev-env@<sha>
        with:
          env-flavor: ${{ matrix.env }}
          # The read-only CI clone App, for this action's own private fetches.
          app-id: ${{ vars.CI_CLONE_APP_ID }}
          app-private-key: ${{ secrets.CI_CLONE_APP_PRIVATE_KEY }}
          repositories: runquota io-mon
      # Public inputs only: no credential is needed or installed.
      - run: dev-exec just lint
      # Private inputs: the command gets a token for the named repositories.
      - uses: metacraft-labs/metacraft-github-actions/refresh-build-auth@<sha>
        with:
          app-id: ${{ vars.CI_CLONE_APP_ID }}
          private-key: ${{ secrets.CI_CLONE_APP_PRIVATE_KEY }}
          repositories: runquota io-mon
          run: dev-exec just test
```

Name the action by a full commit, never `@dev` (README, "Naming these
actions by commit"). A call without `repositories:` runs in compatibility
mode until 2027-02-01 (below).

## Inputs

| Input                     | Required | Description                                                                                                                                                               |
| ------------------------- | -------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `env-flavor`              | yes      | `nix` \| `windows-diy` \| `reprobuild`.                                                                                                                                   |
| `gh-token`                | no       | For this action's own steps only. An installation token limited to `repositories`; refused when it can read anything else. See "No GitHub credential for later steps".    |
| `repositories`            | no       | Required with `gh-token` or `app-id`: the repositories this action reads (private siblings, manifests, reprobuild sources).                                               |
| `app-id`                  | no       | The read-only CI clone App. With `app-private-key`, the action mints a `contents: read` token for `repositories`, uses it in its own steps and revokes it at the end.     |
| `app-private-key`         | no       | PEM private key of that App. Reaches only the step that mints.                                                                                                            |
| `substituters`            | no       | Space-separated extra Nix substituter URLs, such as Attic cache URLs.                                                                                                     |
| `trusted-public-keys`     | no       | Space-separated signing keys for the extra substituters.                                                                                                                  |
| `flake-override-inputs`   | no       | Newline-separated `NAME=PATH` entries; each becomes `--override-input NAME path:PATH` on every `nix develop` invocation. Use for sibling-repo overrides cloned alongside. |
| `env-ps1-path`            | no       | Path to `env.ps1` (windows-diy only). Defaults to `./env.ps1`.                                                                                                            |
| `sibling-strategy`        | no       | `auto` (default) \| `repro-lock` \| `clone-siblings`. Which mechanism provisions cross-repo siblings — see below.                                                         |
| `siblings`                | no       | Whitespace/newline-separated sibling list, overriding `.github/sibling-repos`. Reconciled against `repro.lock` on the repro path — see below.                             |
| `shared-store-path`       | no       | Where a shared, persistent reprobuild store is expected to be mounted. Defaults to `/srv/repro-store`; empty switches the probe off. See below.                           |
| `runquota-socket`         | no       | RunQuota endpoint to export as `RUNQUOTA_SOCKET`. Empty (default) looks for the host's daemon and exports it when it answers. See below.                                  |
| `runquota-lease-steps`    | no       | `true` or `false`: whether each `dev-exec` step runs under a RunQuota lease. Empty (default): off, for now. See "Leasing each dev-exec step" below.                       |
| `runquota-session-suffix` | no       | Appended to the job's RunQuota session group; a matrix job passes its leg's index. See below.                                                                             |

### CI runs the fleet's Reprobuild

When a repository's CI installs Reprobuild through this action, the revision
is the fleet pin: [`pins/reprobuild.json`](../pins/README.md) in the checkout
of this action the workflow names in `uses:`. That is the default, so leave
`repro-version`, `repro-build-pin` and `repro-from-source` unset. The same file
is what devops-modules, infra, `~/dotfiles` and the workspace dev shells
install, so CI tests the engine the machines run. A pinned commit on
reprobuild `dev` or `agents` is built from source on every leg, Windows
included; a pinned release is installed from its archive. The step
"Check the installed repro is the selected one" then requires `repro --version`
to report the pin's version and a source build to be at the pinned commit.
Leave `repro-runquota-pin`, `repro-io-mon-pin` and `repro-stackable-hooks-pin`
empty: the source build then uses the entries the pinned revision's own
`flake.lock` records.

`repro-build-pin` (a revision, preferably a full commit SHA) and
`repro-version` (a release tag) remain as explicit overrides, for testing a
change that is not pinned yet. There is no branch, `dev` or `latest` default.

#### Which Reprobuild was installed

A workflow that checks the engine it got reads these outputs instead of
writing a revision of its own:

| Output                   | Value                                                                          |
| ------------------------ | ------------------------------------------------------------------------------ |
| `repro-commit`           | Full SHA of the installed `repro`'s Reprobuild commit                          |
| `repro-version`          | What `repro --version` reports                                                 |
| `repro-origin`           | `pin` (pins/reprobuild.json) or `override` (`repro-version`/`repro-build-pin`) |
| `repro-install-source`   | `source`, `package`, `cache`, `pin-release` or `release`                       |
| `repro-source-directory` | The source build's Reprobuild checkout, under `RUNNER_TEMP`; empty otherwise   |

`repro-commit` is set on every install route. A source build (Linux/macOS Nix,
or the Windows env.ps1 build) reports its checkout's HEAD. The caller's
package, the binary cache and the Windows `pin-<commit>` prerelease are
admitted only for a full commit SHA, which they report. A release reports
the pin's `rev` for a `release` pin, and for a `repro-version` override the
commit its tag names, resolved with `git ls-remote` against the Reprobuild
repository. When the commit cannot be named, the step "Report the installed
Reprobuild (reprobuild)" fails the action instead of leaving the output empty
(`report-installed-repro.sh`). All four are empty only when this job installed
no `repro`: another flavor without the repro-lock strategy.

A source build clones Reprobuild and the siblings it is built against
(RunQuota, and on Windows the env.ps1 list) into one directory under
`RUNNER_TEMP`, not into the consumer's checkout, so the checkout is left as
`actions/checkout` made it. They used to land in the workspace directory,
which is the checkout in the default layout, and a consumer's own whole-tree
scan then read RunQuota's files (isonim-freya PR #8, run 47549002122). A
workflow that reads the source build's checkout takes its path from
`repro-source-directory`.

For workflows that still read `$GITHUB_WORKSPACE/.reprobuild-src`, the old
place (`.reprobuild-src` in the workspace directory) holds a compatibility
link to that checkout: a symlink, or a directory junction on Windows. Its path
is added once to the `info/exclude` of the repository that contains it, so
`git status --porcelain` is unchanged; `--ignored` lists it. Nothing else is
linked into the checkout. A stale or dangling link from an earlier job is
replaced. The clone that a setup-reprobuild from before the move left at that
path (on a self-hosted runner whose checkout step did not clean it) is moved
into `RUNNER_TEMP` and replaced by the link, with a notice in the log; it is
recognised as its own Git repository whose only remote is
`https://github.com/metacraft-labs/reprobuild.git`. Any other directory or
file there is never moved or deleted: the action fails and says what is
there. While the link stands, the CLI's
`build/bin` on `PATH` and `REPROBUILD_NIX_DAEMON_BIN` are spelled through it
(`$GITHUB_WORKSPACE/.reprobuild-src/build/bin/...` in the default layout), as
they were before the checkout moved, so a workflow that compares
`command -v repro` with that path keeps passing; `repro-source-directory`
names the real directory. The link is temporary: its removal
is tracked in the project's planning repository, and it goes once no workflow
reads `.reprobuild-src` from the checkout.

```yaml
- id: dev-env
  uses: metacraft-labs/metacraft-github-actions/setup-dev-env@<sha>
  with:
    env-flavor: reprobuild
- name: The engine is the pinned one
  env:
    REPRO_COMMIT: ${{ steps.dev-env.outputs.repro-commit }}
    SOURCE: ${{ steps.dev-env.outputs.repro-source-directory }}
  run: |
    if [ -n "$SOURCE" ]; then
      test "$(git -C "$SOURCE" rev-parse HEAD)" = "$REPRO_COMMIT"
    fi
```

A Linux or macOS leg that already builds the pinned engine as a Nix package
(`nix build github:metacraft-labs/reprobuild/<pin>#reprobuild`, for example
to record its derivation and image hashes) passes that store path as
`repro-package`. setup-reprobuild then builds nothing: it checks that the
path is valid in the local store and is exactly the package output that
pinned flake evaluates to on this system, and puts its `bin/` on PATH. A path
of another revision, system or package fails the job. Without
`repro-package` the leg source-builds the pin a second time, which costs
20-40 minutes and yields an engine the receipts do not describe.

### Reprobuild release selection

`repro-version` overrides the pin with a release tag (for example
`v0.2.10`) whenever the reprobuild flavor or repro-lock strategy installs
Reprobuild. An ambient CLI never overrides the requested release. The shared
installer checks the downloaded archive and its reported release version;
this selection check alone does not qualify complete SDK or warm-store reuse.
Set `repro-from-source: true` to choose the source route instead; that route
builds `repro-build-pin`, else the tag `repro-version` names, else the pin.

For the reprobuild flavor, setup performs the first use of the real consumer's
development environment before installing `dev-exec`: `repro exec` must run a
small Bash witness command successfully. This can materialize the recipe's
declared environment and tools during setup. An unsupported command, a failure,
or success without the witness fails setup while retaining its diagnostics.
While the command runs, the log gets the complete lines that `repro` has
written so far every two minutes (`MCL_EXEC_PROGRESS_SECONDS`, 120), so a run
that hangs shows how far it came. An interval that brought nothing new also
names the processes `repro` runs (Linux from `/proc`, Windows from
`powershell.exe`, elsewhere from `ps`; never their command lines). When `repro`
has written nothing new for two hours (`MCL_EXEC_SILENCE_SECONDS`, 7200; `0`
switches the limit off), it and the processes it started are ended, and setup
fails with exit 124 after naming them. The limit is checked at each interval.
`repro`'s own minute heartbeat (`repro: still ...`) is shown but is not new: a
run that only waits counts as silent.
This checks the required CLI operation; it does not certify archive companions,
native Windows behavior, or warm-store reuse. Other flavors retain their own
environment path, including the existing lock-schema checks for `repro-lock`.

### Source-built Reprobuild inputs

`export-build-env` (default `true`) decides whether a source build of the
`repro` CLI hands its build environment to later steps. That environment is
the RunQuota daemon and client, the bootstrap compiler, the source trees the
engine compiles recipes against, the toolchain directories, and on Windows
everything the reprobuild `env.ps1` sets. With `false`, only the CLI reaches
later steps: its directory on PATH and, on Linux/macOS,
`REPROBUILD_NIX_DAEMON_BIN`. The rest goes to the files `setup-reprobuild`'s
`build-env-dir` output names, and this action's own `repro exec` check loads
them from there. Use it in a job whose later steps build with a toolchain of
their own and refuse an inherited one. One example is a native Windows ARM64
build after an x64 CLI built under emulation.

`repro-build-pin` overrides the Reprobuild source revision. Empty (the default) builds the pinned commit; with only `repro-version` given, a platform without its archive builds the release it resolved.
Its source dependencies follow it: RunQuota (including the Windows bootstrap
lease daemon) and, on Windows, io-mon, nim-stackable-hooks and the other
env.ps1 siblings are cloned at the revisions that Reprobuild revision's
`flake.lock` records, the dependency set its release package was built from.
`repro-runquota-pin`, `repro-io-mon-pin` and `repro-stackable-hooks-pin`
default to empty, which means exactly that; set one only to build against a
different revision on purpose. The RunQuota input is also available as
`runquota-ref` on the standalone `reprobuild-provision` action, which follows
a Reprobuild lock only when given `reprobuild-source-directory`.
The consumer project's lock and sibling selection are independent of these
bootstrap inputs.

The installer invokes the existing SDK source-dependency provisioner only
after selecting an explicit source build or a missing-asset fallback. Verified
release installation does not clone or build those SDK source dependencies.
Consumer-project siblings still follow `sibling-strategy` as before. This
sequencing change retains the existing override values and defaults; it does
not introduce lock-derived SDK dependency selection or qualify runtime reuse.

## Which mechanism clones the siblings

There are two, and they answer different questions:

| strategy         | reads                                                                | is the source of truth for                             |
| ---------------- | -------------------------------------------------------------------- | ------------------------------------------------------ |
| `clone-siblings` | the workspace-**project** lock in `metacraft-manifests`              | a repo **set** convenient for setting up a workspace   |
| `repro-lock`     | the consuming repo's own committed `repro.lock`, via `repro develop` | the **build's** solved dependency graph, at exact SHAs |

Project manifests are typically a superset of what a build needs. That is fine
for a human bootstrapping a workspace and wrong for CI, which is why a repo
that has a `repro.lock` should be resolving from it.

`sibling-strategy: auto` (the default) picks `repro-lock` only when **all** of:

1. `$GITHUB_WORKSPACE/repro.lock` exists and declares a solved-graph-lock schema;
2. it pins at least one **sibling** dependency (excluding `self = "true"` or the
   legacy root marker `path = "."`);
3. `env-flavor` is `reprobuild` — the one flavor where the `repro` CLI this path
   needs is installed anyway;
4. the repo declares **no** sibling list of its own (neither `siblings:` nor a
   non-empty `.github/sibling-repos`).

Otherwise it picks `clone-siblings` and names the check that failed. It is
conservative on purpose: this action is consumed fleet-wide, so a
caller that passes nothing keeps behaving exactly as it does today.

The decision — the value, the path taken, and the reason — is printed on one
line and added to the job summary on **every** run, including the default one.

Once the chosen path has run, `repro develop --list --json` is what decides
whether the lock is actually usable: it must exit 0, report schema
`reprobuild.develop-list.v1`, carry no errors, name a reachable `committed-lock`
backend with at least one record, and attribute **every** repo row to that
backend at a 40-hex commit SHA. A lock that names a dependency without pinning
it, or one whose pins come from a routed manifest store, is not usable.

### Forcing a path

`sibling-strategy: repro-lock` makes the committed lock authoritative and
installs the `repro` CLI under any flavor. **It never silently does nothing:**
on a repo with no usable lock it fails, naming what is missing, instead of
quietly resolving from the manifests you were trying to stop using.

`sibling-strategy: clone-siblings` pins the old behaviour for a repo that has a
`repro.lock` it is not ready to build from.

### Existing CI checkouts

The `repro-lock` path reconciles only clean, published checkouts inside the
job's owned runner layout. It preserves local work, foreign checkouts and
unpublished commits rather than resetting or deleting them. Root-repository
publication checks do not fetch or check out submodules.

A refusal reports the first rejected safety category. For local work it also
reports at most ten Git-quoted relative status/path entries, each limited to
512 characters; oversized entries are omitted whole and additional entries are
counted. It does not print configuration values, environment values or file
contents. These diagnostics identify what needs investigation; they do not
authorize bypassing the guard or cleaning the checkout automatically.

### What happens to `siblings:`

It is never silently ignored, on either path:

- under `auto`, a non-empty list keeps `clone-siblings` even when a usable lock
  exists, and the log says the lock was available and was not used. Such lists
  routinely name build-time siblings that are _not_ solved-graph dependencies —
  `reprobuild`'s own names two — and switching them to the lock would drop them;
- under a forced `repro-lock`, the lock wins and the list is reconciled against
  it: an entry the lock pins and `develop` will materialize is reported
  redundant (by name and locked revision) and dropped along with any `=ref` it
  carried. A declared source whose structured develop row is `pinned` by the
  recipe is **not** redundant: bulk develop intentionally leaves it alone.
  It is handed to the existing `clone-siblings` step as a bare repository name,
  using the committed lock's exact revision and source owner, never the
  caller's `=ref` or a branch tip. An entry the lock does not name is reported
  as outside the lock and cloned **additionally** by that same follow-on step.
  Undeclared pinned sources are not added to the clone set. A declared pinned
  alias whose selected name differs from its GitHub URL's repository basename
  refuses clearly: the existing clone interface uses one name for lock lookup
  and destination, so substituting the URL name could select another lock row. This
  pinned-source handoff also requires `lock-store: committed`; a record-store
  lookup could resolve a different SHA. Other materialized and outside-lock
  siblings retain their existing behavior.

### Relationship to `env-flavor: reprobuild`

`reprobuild-provision` and `setup-reprobuild` are not a third mechanism. They
provision _reprobuild's own_ build inputs and build the `repro` CLI;
`reprobuild-provision`'s header already documents that a **consumer** project's
dependency siblings come from `repro develop --all` against its committed
`repro.lock`. `sibling-strategy: repro-lock` is that consumer half, which is why
`auto` prefers it under this flavor — the CLI is being installed regardless.

Private locked siblings use the existing `gh-token` and `token-owner` inputs.
The shared Git-auth helper carries scoped HTTP headers in a private temporary
Git configuration only while materializing the siblings, then removes it on
success or failure. It uses `GIT_CONFIG_GLOBAL`, the supported Repro channel;
numbered invocation configuration is intentionally scrubbed by Repro's VCS operations. No token
is placed in clone URLs, process arguments or persistent checkout configuration.
The helper retains its credential-free GitHub SSH-to-HTTPS rewrites, so SSH
coordinates use the same owner-scoped credential rather than an ambient SSH key.

Later steps get no Git or Nix credential from this action (see the next
section).

## No GitHub credential for later steps

This action's GitHub token reaches its own steps only, and no step after it
can read it (compatibility mode, below, is the one exception until
2027-02-01):

- **Where the token comes from.** With `app-id` and `app-private-key` (the
  read-only CI clone App), the first step mints an installation token for
  exactly `repositories`, with `contents: read`, and checks that GitHub
  granted no more: a wider grant is revoked and fails the action. It mints
  only in a run whose head is shown to be in this repository (the events are
  listed under [`refresh-build-auth`](../README.md#refresh-build-auth)): in
  any other run, a merge queue's or a fork's pull request included, the runner
  hands this action no key, and it goes on without a token, with a warning.
  With `gh-token` instead, the action asks GitHub which repositories the token
  can read (`GET /installation/repositories`) and refuses it when that includes
  any repository outside `repositories`, or when GitHub's answer does not show
  it read-only in each of them (`permissions.push` false, and no `maintain` or
  `admin`): a write-capable `gh-token` is refused. A token GitHub cannot answer
  that for (a personal access token, an expired token) is refused too; a
  personal access token whose `X-OAuth-Scopes` include a scope that writes
  (`repo`, `public_repo`, `workflow`, `write:*`, ...) is named write-capable.
  With neither, the action's own fetches are anonymous.
- **Where it goes.** It is a masked step output, handed by `env:` or `with:`
  to the steps that fetch: the sibling clones, the repro CLI install, the
  sibling provisioning, the pin-ancestry check and the `repro exec` witness.
  Those steps that run Git or Nix themselves source
  `refresh-build-auth/step-token-env.sh`, which gives the step's processes
  `GH_TOKEN`, a Git credential helper in `GIT_CONFIG_*` and an
  `access-tokens` entry in `NIX_CONFIG`, all in that step's environment only.
- **Where it does not go.** Nothing writes it to `GITHUB_ENV`, a netrc, a
  Nix or Git configuration file, or a file under `RUNNER_TEMP` or `HOME`.
  `setup-nix` installs no GitHub credential either: its `gh-token` input is
  ignored, its job netrc carries only the binary-cache entry for
  `attic-token`, and it removes the `git-token` and `nix-access-tokens.conf`
  files older revisions left in a reused credential directory.
- **When it ends.** The last step revokes a token the action minted, whatever
  happened before it. Building the `repro` CLI from source can outlast its
  hour, so after a source build a minted token more than five minutes old is
  replaced by a new one with the same grant, and revoked. The runner alone
  decides whether the App key enters the replacing step: only after a source
  build, and only in a run that may have a first token. If that revocation
  fails, the step warns, and the end of the action (in compatibility mode, of
  the job) revokes the old token again. A `gh-token` is the caller's to revoke.
- **The check.** The step before it runs as a later step would and fails the
  action if this action (a nested action included) left the job a Git
  configuration change, a token file, a GitHub `access-tokens` entry in Nix's
  effective configuration or a `machine github.com` netrc entry. One that was
  already there when the action started is reported as a warning.

A later step that fetches private repositories -- `nix develop` or
`dev-exec` with private flake inputs, `git fetch`, `cargo` with private Git
dependencies, `repro develop` -- runs inside `refresh-build-auth` (`run:`),
naming the repositories it reads. It hands a token minted for them to that
command only, and revokes it when the command ends. A step that pushes does
the same with `contents-permission: write`; `git-access: write` is accepted
and warned about, and installs nothing.

A tool that runs Git through its own scrubbed environment, such as Repro's
sibling materialization, is given the helper through a private
`GIT_CONFIG_GLOBAL` (`scoped_git_auth_with_global` in
`git-auth/scoped-git-auth.sh`), with the token in a private file that lives
as long as the command.

## Compatibility mode

Until **2027-02-01** (UTC), a call that passes a token but no
`repositories:`, the way callers did before `repositories:` existed, keeps
working. The job's later steps get the token too, as the job credential used
to give it to them. What they get:

| The call passes                                                                                 | Token                                                                                            |
| ----------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| `app-id` and `app-private-key`                                                                  | a new one: `contents: read` and `metadata: read`, for every repository of the App's installation |
| `gh-token` only                                                                                 | `gh-token` as it is, with all its permissions                                                    |
| `app-id` without its key, no `gh-token`                                                         | none: this action adds no credential                                                             |
| anything, for a pull request from another repository, or in a run of any event not listed below | none: this action adds no credential                                                             |

The events whose runs can get a token are `push`, `pull_request`,
`pull_request_target`, `merge_group`, `schedule`, `workflow_dispatch` and
`repository_dispatch`. A reusable workflow has its caller's event. A pull
request event whose payload names no pull request gets none.

`refresh-build-auth` called with neither `run:` nor `repositories:` does the
same with its App key: the new token replaces the one later steps have. It
mints none in a run whose head is not shown to be in this repository, a merge
queue's included, nor for an event not listed above, such as `release`: it
warns, and later steps keep the credential they had.

This is weaker than passing `repositories:`:

- Any later step, and any code it builds, can read the token.
- A minted token reads every private repository the App can see. Which ones a
  job needs cannot be told from its checkout, because its siblings' own locks
  name more.
- A `gh-token` may be able to write, and nothing checks that. The caller
  revokes it.
- A repository's own pull requests get the token as well, in public
  repositories too.
- A `merge_group` run gets the token when the action starts, although its
  payload names no pull request to check. It gets no second one, here or from
  `refresh-build-auth`, and with `repositories:` it gets none at all.
- A token with more than the requested permissions is revoked at once and
  fails the action. If that revocation fails too, nothing revokes the token
  again: it lives until its hour is over.

What still holds: only the two steps that mint receive the App key, and no
process that holds it is alive while a later step runs. GitHub's answer to
each mint is checked, and a token with any other permission is revoked and fails the
action. Nothing is written to a file: the token reaches later steps through
`GITHUB_ENV`, as a Git credential helper for `https://github.com` and an
`access-tokens` entry in `NIX_CONFIG`. `compat-revoke` revokes a minted token
when the job ends.

A minted token lives one hour and is **not renewed** once this action has
ended. After the hour GitHub refuses fetches that still send it, public ones
included; call `refresh-build-auth` before a step that fetches so late. In a
run that gets no new token there, fetch everything within the first hour.

The mode ends by the clock; no input or variable moves the date.

Every compatibility-mode run prints one warning in a fixed shape:

```text
setup-dev-env-compat repository=<owner/repo> workflow=<workflow ref> job=<job id> step=<step> run=<run URL> ends=2027-02-01: deprecated: pass repositories:; compatibility ends 2027-02-01. ...
```

To list the callers still to migrate from a run's log:

```sh
gh run view <run-id> -R <owner>/<repo> --log |
  grep -oE '(setup-dev-env|refresh-build-auth)-compat repository=[^ ]+ workflow=[^ ]+ job=[^ ]+' | sort -u
```

To migrate, pass `repositories:` (the warning lists the ones the checkout
names, a renamed one under its new name; add those only a sibling's lock
names), and run each later step that fetches private repositories
inside `refresh-build-auth` (`run:`, `repositories:`). In a merge queue run
that action fails and this one mints no token, so leave jobs that read private
repositories out of the queue, whatever their flavor (`refresh-build-auth` in
the repository README). Before 2027-02-01 both forms work; after it only the second does.

## The temporary directory on Windows

On a Windows runner, every flavor sets `TEMP` and `TMP` to `<RUNNER_TEMP>\t`
for the rest of the job (`short-windows-temp.sh`). The self-hosted runners run
as NetworkService, whose own temporary directory is
`C:\Windows\ServiceProfiles\NetworkService\AppData\Local\Temp`, 60 characters.
A build in a temporary directory starts every path with it: a maturin sdist
build there asked MSVC's `link.exe` for a 266-character path, over the
260-character `MAX_PATH`, and failed with `LNK1104`. `<RUNNER_TEMP>\t` is 31
characters on those runners (`C:\actions-runner\_work\_temp\t`), which brings
that path to 237. The runner empties `RUNNER_TEMP` after each job, so nothing
in it reaches the next job. An `env.ps1` that sets `TEMP` itself still wins,
because it is sourced afterwards.

The directory is writable only by SYSTEM, Administrators and the job's own
account. Created plainly under `RUNNER_TEMP`, it would inherit write access
for other accounts on GitHub-hosted runners: `BUILTIN\Users:(CI)(AD)` from
`D:\a\_temp`, or on some VMs of the same image Authenticated Users' modify
and DELETE. runquotad refuses to keep its host state in a directory other accounts can
write to. So before exporting it the step runs `icacls <dir> /reset` and then
`icacls <dir> /inheritance:r /grant:r` with full, inherited `(OI)(CI)` control
for `S-1-5-18`, `S-1-5-32-544` and the account's own SID, read from
`whoami /user`. If any of that fails, the step fails and `TEMP` is not
exported.

Before writing anything, the step reads `t`'s attributes, owner and DACL with
one Windows PowerShell call. It refuses, exporting nothing, a `t` that is a
junction or symbolic link (what tools create under it would land in the
link's target, under the target's DACL, while icacls would only set the
link's own), that is not a directory, or whose owner is not the job's account,
SYSTEM or Administrators. When `t` already has exactly the owner-only DACL,
as on the second run in a job, it makes no icacls call: `/reset` would make
`t` inheritable again, and until the next call every directory below it that
inherits would carry `RUNNER_TEMP`'s inherited ACEs again. A `t` the step
has just created still carries them between `mkdir` and the second `icacls`
call, so after writing the DACL the step reads `t` again and fails, exporting
nothing, unless it is still a directory, not a link, with exactly the
owner-only DACL. What is below `t` is not inspected (icacls runs without
`/T`); on every expected path `t` is new or was made owner-only before
anything was created in it. Other directories the action creates under
`RUNNER_TEMP` keep the inherited DACL; they are private scratch space, not a temporary root handed to
tools.

## Which reprobuild store a job builds into

Where administrators have configured the shared mount, self-hosted Linux jobs
can use a **shared, persistent** reprobuild content-addressed store at
`/srv/repro-store`. The runners are ephemeral; that configured store is not.
A Linux runner label alone does not establish this wiring: the current rollout
does not cover every Linux runner, and this action does not create the mount.

Reprobuild uses that store only when `REPRO_STORE_ROOT` points at it. With the
variable unset it falls back to a per-user cache directory
(`$XDG_CACHE_HOME/repro/store`, else `$HOME/.cache/repro/store`) — which inside
a one-job-then-destroyed container is discarded along with the container.

This action now makes that choice, on every flavor, and reports it:

| what it finds at `shared-store-path` | what it does                                |
| ------------------------------------ | ------------------------------------------- |
| a writable directory                 | exports `REPRO_STORE_ROOT` to `$GITHUB_ENV` |
| nothing                              | exports nothing; **does not fail**          |
| a directory it cannot write          | exports nothing; **does not fail**          |
| `REPRO_STORE_ROOT` already set       | leaves the caller's value alone             |

The two "exports nothing" rows also apply to Linux jobs without a configured
shared mount. The supported per-user fallback lets setup run across runner
classes without making an absent optimisation a setup failure. Successful setup
therefore does not prove that host storage is wired into a guest or that two
jobs reused it. Missing sharing can remain a deployment defect even while the
fallback works correctly; deployment and cross-job reuse need their own proof.

Writability is checked with a **real write**, not with `-w`. The store is shared
between per-job containers and is therefore world-writable, and it is bounded by
a quota, so `-w` reports yes for a store that is full. The probe creates and
immediately removes a dotfile at the store root; a dotfile is not the shape of a
store entry, and the suite asserts the store is left empty. An already-populated
store is additionally checked for a writable `index.db` — the root of a shared
mount is world-writable by construction, while the index belongs to whichever
job reached the mount first, and that is the one remaining way a store could
pass the root probe and then fail inside a build.

The decision is printed on one line and added to the job summary on **every**
run, including the ones that export nothing. The gap this closes went unnoticed
for months precisely because nothing ever printed a store root.

`shared-store-path: ""` switches the probe off entirely.

## How declared tools are provisioned

Under `env-flavor: reprobuild`, `repro` realises the tools a project declares
in one of several provisioning modes. Where a tool is not on `PATH`, the non-Nix
modes fall back to the vendor's generic-Linux release tarball, which needs the
FHS loader `/lib64/ld-linux-x86-64.so.2`. NixOS ships only a stub at that path,
which refuses to start such binaries, so on a NixOS runner the tool is
downloaded and then cannot run. Nix provisioning realises each tool with its
own loader and libraries and works there.

So on a NixOS runner this action exports `REPRO_TOOL_PROVISIONING=nix` to
`$GITHUB_ENV`, before its own first `repro exec`, and prints a notice saying
why. The variable is honoured by `repro exec` (dev-env activation, which has no
`--tool-provisioning` flag) and by `repro build` / `repro test`, so one export
covers every `dev-exec` call and any direct `repro` call in later steps.

| situation                                            | what it does                                |
| ---------------------------------------------------- | ------------------------------------------- |
| `/etc/NIXOS` exists, or `/etc/os-release` `ID=nixos` | exports `REPRO_TOOL_PROVISIONING=nix`       |
| any other runner (including Nix on another OS)       | exports nothing; the project's mode applies |
| `REPRO_TOOL_PROVISIONING` already set (non-empty)    | leaves the caller's value alone             |

Precedence, highest first: a `--tool-provisioning=<mode>` flag on
`repro build` / `repro test` (passed through by `dev-exec`), then
`REPRO_TOOL_PROVISIONING`, then the project's `defaultToolProvisioning`. To keep
another mode on NixOS, set `REPRO_TOOL_PROVISIONING` in the job's `env:`; a
value set only on the step that uses this action does not reach later steps.

Nix provisioning needs a `nix` client, its daemon and substituters. NixOS hosts
provide all three, so this action installs nothing for it; it warns when `nix`
is not on `PATH`.

## Nix for the reprobuild flavor

A consumer's `repro.nim` can activate a flake dev shell (`useFlakeDevShell()`),
and Nix tool provisioning needs a Nix client too. `setup-reprobuild` installs
Nix only to build `repro` from source, so a prebuilt release on a host without
Nix would leave the first `repro exec` failing with
`useFlakeDevShell needs nix on PATH`. After installing the CLI, this action
therefore decides, and prints, whether to install Nix:

| situation                                      | what it does                                                            |
| ---------------------------------------------- | ----------------------------------------------------------------------- |
| Windows                                        | nothing; the flavor does not use Nix there                              |
| `nix` already on `PATH` (host or source build) | nothing                                                                 |
| NixOS without `nix` on `PATH`                  | nothing, and a warning; the system Nix is not reinstalled               |
| Linux or macOS without `nix` on `PATH`         | runs `setup-nix` with this action's substituters, keys and Attic inputs |

The install is not limited to consumers that are known to need Nix: knowing
that means evaluating the consumer's `repro.nim`, and a wrong guess fails the
job, while an unneeded install costs one installer run. The job's Git and Nix
credentials are applied after it by the same steps that apply them to a host's
own Nix.

## Which RunQuota daemon a job's builds use

RunQuota admits builds against one budget per machine, which only works when
every build on the machine talks to the same daemon. A build script or test
runner that starts a daemon of its own gives itself a whole budget, and two jobs
sharing a runner then overrun it. As its last step on every flavor, this action
looks for the host's daemon and tells the rest of the job where it is:

| what it finds                                         | what it does                                                    |
| ----------------------------------------------------- | --------------------------------------------------------------- |
| a daemon answering on the host's rendezvous socket    | exports `RUNQUOTA_SOCKET` to `$GITHUB_ENV`                      |
| `class-ci.sock` beside it answers this account        | exports the class socket instead: the job's leases claim `ci`   |
| `runquota-socket` input set                           | exports that endpoint (or its `class-ci.sock`), warns if silent |
| no socket                                             | exports nothing; **does not fail**                              |
| a socket nothing answers on, or no client to ask with | exports nothing; **does not fail**                              |
| `RUNQUOTA_SOCKET` already set                         | leaves the caller's value alone                                 |
| Windows (a fixed named pipe every client uses)        | exports nothing                                                 |

The host's rendezvous socket is `/run/runquota/runquotad.sock` on Linux and
`/var/run/runquota/runquotad.sock` on macOS. "Answers" means `runquota status`
succeeds there: a socket file alone is not an answer, because it outlives a
daemon that was killed. Where nothing is exported, `repro` still finds a daemon
by its own discovery (the host service, else the user's shared per-user daemon,
started on first use), so a runner with no RunQuota service keeps working; the
only steps that lose out are scripts that start their own daemon when they find
none, and those should now do the same. The decision is printed on one line and
added to the job summary on every run.

A host that reserves capacity for CI declares a `ci` reservation class, which
its daemon serves on its own socket, `class-ci.sock`, in the same directory as
the shared one; the socket's permissions decide which accounts may claim the
class. Where that socket answers this job's account, it is the one exported,
so every lease the job takes is admitted against the CI reservation.

To ask whether a daemon answers, the step uses a `runquota` client when one is
at hand (`RUNQUOTA_BIN`, which a source build of `repro` exports, or one on
`PATH`). Every call it makes to the daemon is bounded
(`MCL_RUNQUOTA_PROBE_TIMEOUT`, 10 seconds), since the step runs in every job: a
daemon that accepts a connection and never answers cannot hang it. Hosts do
not install a client for their runner accounts. Without one, the step can only
try a connection (with `python3` or `perl`, sending no request). A socket a
stopped daemon left behind refuses it. A connection accepted is not an
answer, because the daemon may still refuse the account's requests, so the
endpoint is then **not** exported (decision `hint`). The step exports
`MCL_RUNQUOTA_ENDPOINT_HINT` instead, and the first leased `dev-exec` step asks
that socket with the client it realises, leasing there only if the daemon
answers. An endpoint the workflow names itself (the `runquota-socket` input,
or `RUNQUOTA_SOCKET` set before the action runs) is kept as named.

The step never realises a client itself. When leasing is on and no client is at
hand, the first leased `dev-exec` step of a job realises the client of this
repository's Reprobuild pin (`pins/reprobuild.json`): it builds the pin's
locked `derived."runquota-src"` reference, the same store path the pinned
`repro` package runs, and the job's later steps reuse it. A pin without that
reference falls back to `nix build --inputs-from <the pin> runquota-src#default`.
A job that leases nothing never pays for it. On a cold Nix cache the fallback
takes minutes (4 min measured, almost all of it unpacking the Reprobuild flake
to read its lock; 11 s on a warm cache), so the realisation is bounded at 300
seconds, after which the steps run unleased with a notice. That time counts
against the first leased step's own `timeout-minutes`, so give that step at
least six minutes. A step cancelled while it realises the client (its timeout,
or the job's) records "no client" for the job, and the later leased steps run
unleased at once instead of each fetching again. The client is kept by a GC root in `RUNNER_TEMP`, so a
shared host's garbage collector cannot remove it while later steps use it.

### One session group per job

The step also names the job's RunQuota session group, so all its leases are
scheduled together and below interactive work:

```text
RUNQUOTA_SESSION=ci/<owner>/<repo>/<run_id>.<run_attempt>/<job>[/<suffix>]
RUNQUOTA_SESSION_PRIORITY=normal
```

built from `GITHUB_REPOSITORY`, `GITHUB_RUN_ID`, `GITHUB_RUN_ATTEMPT`,
`GITHUB_JOB` and the `runquota-session-suffix` input. The legs of a matrix job
share one job id, and a composite action cannot read the `strategy` or `matrix`
contexts, so a matrix job gives each leg a group of its own by passing its index:

```yaml
- uses: metacraft-labs/metacraft-github-actions/setup-dev-env@<sha>
  with:
    runquota-session-suffix: ${{ strategy.job-index }}
```

A group name is at most 128 bytes: any byte outside `[A-Za-z0-9._/-]` becomes
`_`, and a longer name keeps its first 119 bytes followed by `~` and the CRC-32
of the whole name in 8 hex digits. A `RUNQUOTA_SESSION` set by the workflow is
left alone, together with its priority. The group is the action's
`runquota-session` step output and is printed on a
`setup-dev-env: runquota session:` line.

### Leasing each dev-exec step

On Linux and macOS, `dev-exec` can run each step's command under a RunQuota
lease. **It is off by default, for now.** Turn it on for a whole job with the
`runquota-lease-steps` input, or for a workflow, job or step with
`RUNQUOTA_CI_LEASE` in its `env:`:

```yaml
- uses: metacraft-labs/metacraft-github-actions/setup-dev-env@<sha>
  with:
    runquota-lease-steps: true

- name: Tests
  run: dev-exec just test # leased

- name: A step that drives repro through just
  env:
    RUNQUOTA_CI_LEASE: 0 # opts this step out; always wins over the input
  run: dev-exec just build-with-repro
```

`RUNQUOTA_CI_LEASE: 1` turns leasing on whatever the input says, and
`RUNQUOTA_CI_LEASE: 0` turns it off. On a GitHub-hosted runner there is no host
daemon, so `RUNQUOTA_CI_LEASE: 1` leases a step only when the job also names a
daemon with the `runquota-socket` input; otherwise the step runs unleased, with
a notice.

Leasing will become the default on self-hosted runners, whose host runs one
RunQuota daemon for every job on it, once RunQuota lets two things happen that
it does not yet: a client started inside a leased step (`repro`, `runquota run`,
a Nix build) draws its width from that step's lease instead of waiting for the
host, and a leased step that is not using its width gives it back to other
jobs. Until then a step leased at the host's whole width can wait on itself, and
concurrent jobs' steps run one after another. The switch for that default is
one line in the action (`MCL_DEFAULT_LEASE_SELF_HOSTED`).

A leased command runs under

```text
runquota jobserver --width 1:<logical CPUs> --stats-key <key> -- <command>
```

inside the development environment (after `nix develop --command`, or inside
`repro exec`). The jobserver holds one lease on the host daemon while the
command runs, in the job's session group and, where the host serves one, the
`ci` class, and serves make and cargo a GNU make jobserver of the granted width.
The lease is taken inside the environment so that building the environment
itself (the nix-daemon's builds, which RunQuota admits on its own) is not counted
twice. The stats key, under which the daemon learns the step's memory and
duration, is
`ci/<repo>/<workflow>/<job>/<program>[ <first word>] <CRC-32 of the command line>`.
A step's memory is not a property of its command line alone, so its memory cap
is advisory (`RUNQUOTA_MEMORY_CAP=advisory`, unless the workflow sets a mode): a
step that grows past its learned size, or past the memory free when its lease
was granted, is reported, never killed.

**RunQuota never fails a step.** Whenever no lease can be had, the command still
runs, unleased, with its own exit status:

| situation                                                        | what dev-exec does                                      |
| ---------------------------------------------------------------- | ------------------------------------------------------- |
| leasing is off (the default, or opted out)                       | runs the command directly; prints nothing               |
| leasing is on and the export step found a daemon that answered   | runs the command under the lease                        |
| the command is `repro ...`                                       | runs it directly: Reprobuild leases its own actions     |
| no daemon answered when setup-dev-env ran                        | runs it unleased, with a notice once per job            |
| no client and neither `python3` nor `perl` to probe with         | runs it unleased; the notice says it could not tell     |
| the budget cannot hold the full width range                      | leased at the widest width the budget holds             |
| the jobserver cannot start the command                           | runs it unleased, with a one-line notice naming why     |
| the budget cannot hold even one slot (512 MiB unless learned)    | runs it unleased, with a one-line notice                |
| no lease within `MCL_RUNQUOTA_LEASE_WAIT` (600 s) of asking      | runs it unleased, once, with a one-line notice          |
| the hinted socket does not answer the realised client            | runs it unleased, with a notice once per job            |
| the daemon refuses the client when the step runs (`EACCES`, ...) | the jobserver warns once and runs it unleased           |
| `RUNQUOTA_STRICT` is set in the step's environment               | a refused request fails the step, as that variable asks |
| the step is cancelled while its lease is still queued            | the command never starts; dev-exec dies by that signal  |

Two kinds of step must opt out (`RUNQUOTA_CI_LEASE: 0`) wherever leasing is on:

- **Steps that run `repro` through another program**, such as a `just` recipe
  that runs `repro build` or `repro test`. Reprobuild currently takes its leases
  from the host even inside a leased tree, so the step's work would be counted
  twice. `dev-exec repro ...` itself is never wrapped. This stays so until
  Reprobuild takes its leases from the enclosing lease.
- **Steps that leave a process running for later steps**, such as a database
  or a server started with `nohup ... &`. The jobserver ends with its command,
  and it also ends every process the command left behind in its process tree.
  Start such a service in a step that is not leased, or detach it from the
  tree with `setsid -f <command>`.

A step that calls `nix develop --command` directly does not go through
`dev-exec` and takes no lease.

### Naming the host and the session in the job log

A CI job record is joined to RunQuota's observation rows by the host id and the
session id. Asking the daemon for its id needs a `runquota` client, so where
the id appears depends on when the job has one:

- **A client at hand when setup-dev-env runs** (`RUNQUOTA_BIN`, or one on
  `PATH`): when the chosen daemon (the caller's, the input's, the host's, or the
  Windows default pipe) answers `runquota status --json` with a `host_id`, the
  endpoint line ends in ` host_id=<id>`, and the id is the action's
  `runquota-host-id` output:

  ```text
  setup-dev-env: runquota endpoint: host: the host's RunQuota daemon answers on /run/runquota/runquotad.sock host_id=rqh-…
  ```

- **No client at hand** (the usual case on a host whose runner accounts have
  none): the `runquota-host-id` output is empty, and the first leased `dev-exec`
  step, which realises the client, prints the id once:

  ```text
  dev-exec: runquota endpoint: /run/runquota/class-ci.sock host_id=rqh-…
  ```

  A job that leases no step does not print it.

Nothing is printed, and the output is empty, when the daemon reports no id
(capture is off) or one with a character outside `[A-Za-z0-9._-]`: the lines
and the output are parsed downstream, so an id that is not a plain token is
treated as unknown.

The step also exports `REPRO_ANNOUNCE_RUNQUOTA_SESSION=1` to the steps after
it, on every path. With it, `repro` writes `runquota: session_id=<id>` on
stderr once for every RunQuota session it registers. Outside CI the variable is
unset and `repro` prints nothing of the kind.

## Sibling-repo overrides

For workflows that pre-clone sibling repos alongside the host
checkout (see [clone-repo](../clone-repo/)) and want the dev
shell to consume them via `--override-input`:

```yaml
- uses: metacraft-labs/metacraft-github-actions/clone-repo@<sha>
  with:
    repo: metacraft-labs/codetracer-trace-format
    ref: <commit>
    path: ${{ github.workspace }}/../codetracer-trace-format
    gh-token: ${{ secrets.GITHUB_TOKEN }}
# No token: everything this action fetches here is public. For private sources,
# pass one with `repositories:` (above).
- uses: metacraft-labs/metacraft-github-actions/setup-dev-env@<sha>
  with:
    env-flavor: nix
    flake-override-inputs: |
      codetracer-trace-format=../codetracer-trace-format
- run: dev-exec just test
```

## Reprobuild compatibility

Windows reprobuild setup prints a small SDK receipt after its real `repro exec`
witness. It fingerprints the resolved public CLI, the selected installation's
engine and RunQuota files, and shipped source markers. It also records inherited
`WINDOWS_DIY_SKIP_*` and `WINDOWS_DIY_ENSURE_*` controls, including set-empty values,
without dumping the job environment. Missing files stay explicitly missing.
Installed daemon bytes do not establish which daemon served a lease; the receipt
does not qualify native ARM execution or shared-store reuse.

The receipt also observes the process serving the selected Windows RunQuota
endpoint. It uses the client's `RUNQUOTA_SOCKET` selection, including the default
and the existing named-pipe mapping, and holds the pipe and query-only process
handles while recording the server process ID, creation time, kernel-reported
image path and the hash of the file at that path. It sends no protocol request,
starts or stops no daemon, and changes no SDK selection. Missing, busy,
inaccessible or changing identities remain explicitly unknown, without recovery
or a fallback to the installed daemon. This is an endpoint observation at that
instant, not attribution of earlier or later leases, a memory-image hash, or a
complete compiled-source attestation.

For `env-flavor: reprobuild`, `dev-exec` preserves the generic
`repro exec -- <cmd>` contract for arbitrary commands. The environment is
the consumer project selected during setup, including when a later step has
a nested `working-directory`. The wrapper binds that project explicitly and
runs the command in the caller's original directory, preserving argument
boundaries and its exit status. It does not select a different environment
from the later step's directory or move a relative command/input to the
project root. Calls shaped as
`dev-exec repro build ...` or `dev-exec repro test ...` take the same route: they
run inside the project's environment, as a developer's local `repro build` does,
so a tool the project provisions in `path` mode is found on that environment's
`PATH` (for example a flake dev shell's) and not only on the runner's. Repro's
path mode takes tools from `PATH` alone, so run beside the environment such a
build refuses the tool. The wrapper invokes the `repro` that setup selected by
its absolute path, so a `repro` inside the environment does not replace it.
These calls get
`--daemon=off` appended unless the command already selects a daemon mode. An
explicit `--tool-provisioning=...` flag passes through unchanged; without one,
Repro uses `REPRO_TOOL_PROVISIONING` (see
[How declared tools are provisioned](#how-declared-tools-are-provisioned)),
else the project's declared mode.

Each reprobuild wrapper installation, its project binding and its child
helpers live in a unique directory under the job's `RUNNER_TEMP`, published
through `GITHUB_PATH`. Another setup or runner sharing the same home cannot
replace the earlier installation's selected project.

### Wrapper contract tests

The existing `test.yml` workflow enrolls the real wrapper contract on Linux
and native Windows against the pinned Reprobuild (`pins/reprobuild.json`),
installed by this checkout's setup-reprobuild. A failed install fails the
test; it does not fall back to another CLI or skip the contract.
Windows executes the generated Bash, PowerShell and CMD wrappers and the
existing native CMD status controls. Linux results do not qualify Windows.

Local real-engine integration is explicit: `tools/lint.sh --repro
/absolute/path/to/measured/repro` includes the nested-directory regression.
The ordinary no-argument lint does not infer or download an SDK. The explicit
mode fails if its CLI is absent or unusable. For focused execution, run
`python3 setup-dev-env/test-repro-wrapper-cwd.py --repro <qualified-cli>
--report <result.json>`; the report retains the actual platform and streams.

## Forbidden patterns in calling workflows

The contract documented in
[ci-shared-dev-env.md](https://github.com/metacraft-labs/metacraft-dev-guidelines/blob/latest/policies/ci-shared-dev-env.md)
forbids:

- Installing tools the build needs directly in the workflow YAML
  (`apt-get install capnproto`, `choco install nim`,
  `nimble install -y stew`, `cargo install …`). Add them to the
  project's dev env declaration (`flake.nix` devShell,
  `env.ps1`, `reprobuild.toml`) and CI will re-use them through
  `dev-exec`.
- Calling `cargo`, `nim`, `python`, etc. directly outside
  `dev-exec`. Every build/test step must go through it so the
  CI invocation matches local dev exactly.

A repo that needs a tool not in its dev env declaration should
add the tool to the declaration in the same PR that introduces
the CI use — not as a CI YAML one-off.
