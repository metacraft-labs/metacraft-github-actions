# Tooling pins

One JSON file per tool: the revision of each real tool that CI, infra, the
dotfiles, devops-modules and the workspace dev shells consume. Each tool has
exactly one pin, here, and no consumer keeps a revision of its own.

| File                          | Tool                                                    | Owner                 |
| ----------------------------- | ------------------------------------------------------- | --------------------- |
| `reprobuild.json`             | Reprobuild (`repro`); the default of `setup-reprobuild` | Single-Tool-Pins      |
| `agent-harbor.json`           | Agent Harbor                                            | agent-upgrades        |
| `agent-harbor-llm-proxy.json` | Agent Harbor's LLM proxy                                | agent-upgrades        |
| `codetracer.json`             | CodeTracer, for the repositories that use it            | Single-Tool-Pins STP3 |
| `nix.json`                    | Nix; what `setup-nix` installs, see "The Nix pin"       | Single-Tool-Pins      |

## Format

`pin.schema.json` is the format: schema 1, unknown fields rejected. Plain JSON
on purpose: Nix reads it with `builtins.fromJSON` without evaluating this
repository, shell with `jq`, Windows with `ConvertFrom-Json`.

| Field        | Type                                                  | Required | Meaning                                                                                                                |
| ------------ | ----------------------------------------------------- | -------- | ---------------------------------------------------------------------------------------------------------------------- |
| `schema`     | integer `1`                                           | yes      | Format version. A reader refuses any other value.                                                                      |
| `tool`       | string                                                | yes      | The file name without `.json`.                                                                                         |
| `owner`      | string                                                | yes      | GitHub owner of the source repository.                                                                                 |
| `repo`       | string                                                | yes      | GitHub repository name.                                                                                                |
| `rev`        | string, 40 lowercase hex                              | yes      | Full commit SHA. Never a branch, a tag name or a tag object's SHA.                                                     |
| `narHash`    | string, SRI `sha256-…`                                | yes      | Hash of the fetched tree, as `nix flake prefetch` reports it.                                                          |
| `flake`      | boolean                                               | no       | `false` when the tree is not a flake, or nothing evaluates it as one. Default `true`.                                  |
| `systems`    | array of system names                                 | no       | Systems on which every `attrs` value must exist. Default x86_64-linux and aarch64-darwin.                              |
| `attrs`      | object, string values                                 | no       | Tool-specific role to package attribute name in the flake's `packages.<system>`.                                       |
| `version`    | string, `X.Y.Z[-+…]`                                  | no       | The version the tool reports for `rev`. Given together with `kind`.                                                    |
| `kind`       | `dev-commit` \| `agents-commit` \| `release` \| `tag` | no       | Why `rev` may be pinned. Given together with `version`.                                                                |
| `derived`    | object, string values                                 | no       | Locked flake references of some of the tool's inputs, read from its `flake.lock` at `rev`. See below.                  |
| `fleet`      | object: `nixpkgs`, `attr`                             | no       | Where the fleet's hosts take the tool from. Only for the tools `FLEET` lists. See "The Nix pin".                       |
| `tarballs`   | object, system to hex SHA-256                         | no       | The tool's upstream binary tarballs. Only for the tools `TARBALLS` lists. See "The Nix pin".                           |
| `pinRelease` | object: `commit`, platform to hex SHA-256             | no       | The archives of this repository's prerelease `pin-<rev>`. Only for the tools `PIN_RELEASES` lists. See "Moving a pin". |

`kind` says which revisions may be pinned: `rev` must be immutable and
published, which means one of

- `dev-commit`: an ancestor of the repository's `dev`;
- `agents-commit`: an ancestor of its `agents`;
- `release`: the commit of the annotated tag `v<version>`, whose GitHub release
  exists and is not a draft;
- `tag`: the commit of the tag named exactly `<version>`, for an upstream that
  tags its releases without a `v` and without GitHub releases (Nix).

The Reprobuild pin must carry both `version` and `kind`, because
`setup-reprobuild` installs by them. The first one was v0.2.34, commit
`d1bf1f065aca01b90c3bbdddc57d14e977f49e1a`; the second was v0.2.36, commit
`37a109c4e1cf650e6eb79b11d9fadf6e49e64614`; the third was commit
`e6c41d0ab7b5f85cb41059064320c787bc14ca6c`; the fourth was commit
`89a3b0f57f7a95a832aff040c38c5ef065545d87`; the fifth was commit
`44152a6de092454d28de1e37192adced0329362b`; the sixth was commit
`bfcb795f7272b1c3fb878ebea1da044ce154f722`; the seventh was commit
`3e219067023a25db49132c427de19227ef2be12c`; the eighth, commit
`7c1fa573fbc9349c979669fb8c20e5d6ca071cc5`, reached only this repository's
`agents` and was superseded before promotion to `dev`, because on a cold Nix
store it realised the unwrapped gcc; the ninth, commit
`966f1503976a41df11c0e693142eb0e971e43058`, also reached only this
repository's `agents` and was superseded before promotion to `dev`; the
tenth was commit `f4029128638e6016995b8da1f9ec25810c4eaf15`; the eleventh,
commit `630863ad0a64d8e3a0f750f19adcf1332c5c3c3f`, also reached only this
repository's `agents` and was superseded before promotion to `dev`; the
twelfth was commit `988974bf740dde6612312a72fcc62b3e6a97b764`; the
thirteenth was commit `2075be954a7872f4a9edea8f3e150e6837586170`; the
fourteenth was commit `7925def1228c7e617739424128fcfb6afc125a5f`; the
fifteenth was commit `59bfc5b74efd5fcc373a90f371a210c67c36664f`; the
sixteenth, commit `b2b722ef02fbdb65daa045a0eaea39d749b0ffea`, also reached
only this repository's `agents` and was superseded before promotion to
`dev`. The current one is commit `f1c24c41522dd38686986afa07ae3935d246eb3b`
on reprobuild `agents`, kind
`agents-commit`, version 0.2.38 (what `reprobuild.nimble` and
`nix/pkgs/by-name/re/reprobuild/package.nix` report at that commit).

**The Reprobuild pin follows the tip of reprobuild `agents`** (operator,
2026-11-27). A bump takes the `agents` tip at the time the bump starts and
pins exactly that commit, even if `agents` moves while the bump is in review;
`kind` is `agents-commit` and `version` is what that commit's tree reports.
This replaces pinning a fixed release tag: a tag is not a reason to stop at
an older commit, and no bump waits for one.

## Derived references

A consumer that needs one flake input of a pinned tool, not the tool itself,
would otherwise reach it with `nix build --inputs-from <pin> <input>#…`, and
that unpacks the whole pinned tree first. For RunQuota's client that is
reprobuild's tree: on a cold GitHub runner it took 4 min, against 11 s warm.
On nixos-ci-bare-002 (2026-12-01, a fresh `--store` and an empty
`XDG_CACHE_HOME`, pin `44152a6d`) the same build took 234 s and 317 s cold;
fetching the derived reference took 55 s and 51 s, and both were 1–2 s warm.
The `runquota-fetch` job of the `pins` workflow measures both on GitHub
runners. `derived` carries the input's own locked reference instead, so the
consumer fetches only that input:

```json
"derived": {
  "runquota-src": "github:metacraft-labs/runquota/<rev>?narHash=<narHash>"
}
```

- **It is derived, not a second pin.** Each value is exactly what the tool's
  `flake.lock` at `rev` records for that root input (`locked.owner`, `repo`,
  `rev`, `narHash`), so it moves when, and only when, the tool's pin moves.
  There is still one pin per tool; nothing here can be bumped on its own.
- **Who writes it:** `tools/update-pin.sh`, from the `flake.lock` of the same
  tree it fetched to compute `narHash` (`check-pins.py --derive`). Never by
  hand.
- **Which inputs:** exactly those `DERIVED` in `tools/check-pins.py` lists for
  the tool, each with the reader it exists for. Today that is
  `reprobuild` / `runquota-src`, read by `setup-dev-env` to realise the pinned
  RunQuota client. A key the table does not list is refused (nothing reads
  it), and a listed key that is missing fails, so adding an input means
  naming its reader in that table.
- **The gate:** `check-pins.py` checks the keys on every run, and with
  `--remote` it compares every value with the `flake.lock` of the tree it
  fetched for `rev`, failing on any difference (another `rev`, another
  `narHash`, another repository). The `remote` job also runs a negative
  control: the real pin with only the derived `rev` changed must fail.
- **The value is one flake reference string**, usable as it is
  (`nix build "$ref#default"`, `builtins.getFlake ref`); `?narHash=` makes Nix
  refuse a tree that hashes otherwise. It is a string rather than an object
  with `rev` and `narHash` keys because `setup-reprobuild`'s bash reader
  (`resolve-reprobuild-pin.sh`) takes the first `"rev": "…"` in the file with
  a regular expression; a nested `rev` key would be one more thing for it to
  mistake for the pin's own. `derived` is also written last.
- **The store path is the one `--inputs-from` gives, by construction.**
  `--inputs-from` only maps the name `runquota-src` to the locked source
  reprobuild's lock records; Nix then evaluates that tree with RunQuota's own
  `flake.lock`, not with the `follows` reprobuild's lock applies to the
  input. The derived reference names the same source, so both routes
  evaluate the same flake with the same lock. At reprobuild `44152a6d`,
  `nix flake metadata --inputs-from <pin> runquota-src` locks RunQuota's
  `nixos-modules` at `bfcf6b93` (RunQuota's own lock) although reprobuild's
  `follows` would give `1d79a7b6`, and both routes build
  `/nix/store/mzc1d193dpyx8bq006cqx3vyrhy81ab8-runquota-0.1.3`.

## The Nix pin

`nix.json` is the Nix that `setup-nix` installs on a runner without Nix, and
it is **the fleet's Nix: the two move together**, unless `fleet.ahead` says
otherwise (below). The fleet's hosts run the `nix` of devops-modules' locked
`nixpkgs` (infra's default server configuration sets `nix.package` to it); at
devops-modules' `nixos-2605` lock `b25309931c` that is 2.34.8, which is
`nixVersions.stable` there. Until this pin existed, `setup-nix` installed
whatever upstream Nix the newest nix-installer release bundled (2.35.6 from
v3.24.3, 2.36.0 from v3.24.5), so CI ran a Nix no host ran and moved without
any change in this organisation.

```json
{
  "tool": "nix", "owner": "NixOS", "repo": "nix",
  "rev": "<commit of the tag 2.34.8>", "narHash": "<that tree>",
  "flake": false, "version": "2.34.8", "kind": "tag",
  "fleet": {
    "nixpkgs": "github:NixOS/nixpkgs/<rev>?narHash=<narHash>",
    "attr": "nixVersions.stable"
  },
  "tarballs": { "x86_64-linux": "<sha256 hex>", "aarch64-darwin": "…", … },
  "installer": { "tag": "v3.25.0", "nix-installer-x86_64-linux": "<sha256 hex>", … }
}
```

- `rev` and `narHash` are the source tree of the tag `version`. Without
  `fleet.ahead` that is also the tree the fleet's Nix is built from: `fleet.attr` at `fleet.nixpkgs` must
  report `version` and have a source that hashes to `narHash`, on every system
  of `tarballs`. Nixpkgs patches Nix on aarch64-darwin (a test-only patch),
  which reports `2.34.8+1`; the `+N` is ignored, the source hash is not.
  `flake` is `false` because nothing evaluates the tree as a flake.
- `fleet.ahead` is for the time in which CI needs a newer Nix than the hosts
  run: `of` is the version the hosts run and `reason` says why CI doesn't
  wait. The checks then hold the fleet to `of` and don't compare its source
  tree; `rev`, `narHash` and the tarballs are checked as always. As soon as
  the fleet runs any other version, the pinned one included, the checks fail:
  then correct `ahead`, or remove it and move `fleet.nixpkgs`.
- `fleet.nixpkgs` is also the only Nixpkgs the actions build fallback tools
  from: `setup-nix`'s attic-client, `mirror-artifacts-s3`'s awscli2,
  `setup-dev-env`'s archive tools and the `pins` workflow's cache push all read
  it with `setup-nix/pinned-nix.sh nixpkgs`, never the flake registry's
  `nixpkgs`. `tools/check-locked-nixpkgs.py` refuses a registry or channel
  reference anywhere else.
- `tarballs` are the upstream binary tarballs of `version`,
  `https://releases.nixos.org/nix/nix-<version>/nix-<version>-<system>.tar.xz`,
  each with the SHA-256 of the file. `setup-nix` (`setup-nix/pinned-nix.sh`)
  downloads the one for its runner, refuses it unless it hashes as pinned,
  and hands it to nix-installer-action's `nix-package-url` input, so the
  installer installs that Nix and not the one it bundles. The pin must cover
  x86_64-linux, aarch64-linux and aarch64-darwin, where hosted runners run.
  The URL is derived, not stored, so it cannot name another version.
- A runner that already has Nix keeps it, as before: `setup-nix` compares its
  version with the pin and warns when they differ. It does not fail, because
  that Nix is the host's, from the host's own configuration, which can
  differ on purpose (infra's `m3` runs 2.35).
- `setup-nix/pinned-nix.sh` reads the file with bash regular expressions
  (a runner need not have python3 or jq), so `check-pins.py` refuses a Nix
  pin in which `version` or a system key occurs more than once.
- `installer` pins the nix-installer binary that unpacks the tarball, which
  runs as root: the release `tag` of DeterminateSystems/nix-installer and the
  SHA-256 of `nix-installer-<system>` for each system setup-nix installs on
  (there is no Intel macOS binary; the action refuses that platform).
  `pinned-nix.sh fetch-installer` downloads the runner's binary, verifies it
  before making it executable, and hands its directory to the action's
  `local-root` input, so the action neither downloads the newest release nor
  runs one from its tool cache. The revert before the second attempt
  (`install-nix-resilience.sh recover`) runs only a binary that hashes to
  the same value. The action itself is held to the commit of its `v22` tag.
  The `nix-pin` job downloads each binary and checks its hash. Move it by
  setting `tag` and each hash from the release's assets (the GitHub API
  reports a `digest` for each; compare it with a download).

devops-modules' `.github/setup-nix` installs the same Nix: it reads this file
at the `metacraft-github-actions` revision its `flake.lock` records, so a
bump reaches it when devops-modules relocks this repository, as the
Reprobuild pin does. Its `scripts/check-setup-nix-alignment.py` holds the two
actions to the same wiring and `pinned-nix.sh` to the same bytes.

A bump of `nix.json` reaches `setup-dev-env` and `setup-reprobuild` callers
only when those actions' nested `setup-nix@<commit>` moves to a commit that
carries it, the same three commits a `setup-nix` fix lands in (repository
README, "Replaying a run at that commit").

To move it: move the fleet first, or with it (devops-modules' `nixos-2605`
relock, or the Nix attribute infra uses), or set `fleet.ahead` and leave
`fleet.nixpkgs` as it is. Then set `version`, `rev` (the
commit `git ls-remote https://github.com/NixOS/nix refs/tags/<version>^{}`
names), `fleet.nixpkgs` (the Nixpkgs devops-modules now locks) and each
`tarballs` value (`releases.nixos.org`'s `<tarball>.sha256`), and run
`tools/update-pin.sh nix <rev>` to write `narHash`. The `nix-pin` job checks
every one of them against the real artifacts.

## Reading a pin

### From Nix

This repository's flake has no inputs and one output, `pins`: every pin
parsed, plus `flakeRef`, the locked flake reference of its revision. Reading it
fetches nothing. A consumer takes this repository as one input:

```nix
{
  inputs.metacraft-github-actions.url = "github:metacraft-labs/metacraft-github-actions/dev";

  outputs = { self, metacraft-github-actions, ... }:
    let
      pin = metacraft-github-actions.pins.reprobuild;
      # pin.flakeRef is
      # "github:metacraft-labs/reprobuild/<rev>?narHash=<narHash>"
      reprobuild = builtins.getFlake pin.flakeRef;
    in
    { /* reprobuild.packages.${system}.${pin.attrs.repro} */ };
}
```

The same without the flake output, with the input declared `flake = false`:

```nix
let
  p = builtins.fromJSON (builtins.readFile "${metacraft-github-actions}/pins/reprobuild.json");
  src = builtins.getFlake "github:${p.owner}/${p.repo}/${p.rev}?narHash=${p.narHash}";
in
src.packages.${system}.${p.attrs.repro}
```

`builtins.getFlake` accepts that reference in pure evaluation, because the
`rev` and `narHash` lock it; a wrong `narHash` fails with `NAR hash mismatch`.
A flake input's `url` cannot be computed from another input, so the pinned tool
is reached through `getFlake` as above, not declared as an input of its own.

### From the setup actions

`setup-reprobuild` and `setup-dev-env` read `reprobuild.json` from their own
checkout (`setup-reprobuild/resolve-reprobuild-pin.sh`; on Windows through
`read-pin.ps1` and `ConvertFrom-Json`). With no `repro-build-pin` and no
`repro-version`, they install the pin: a `dev-commit` or `agents-commit` pin is
built from source at `rev`, a `release` pin is installed from its prebuilt
archive. On Linux a `dev-commit` or `agents-commit` pin is first asked of the
binary caches the job's Nix trusts: when one holds the package
`github:<owner>/<repo>/<rev>#reprobuild`, it is downloaded instead of built
(`nix build --max-jobs 0`, which never compiles), and a miss builds from source
as before. The `pins` workflow pushes that package for each pinned `rev` to the
organisation's Attic cache (see "The pinned package in the organisation
cache"); only a runner that reaches that cache, which hosted runners do not,
downloads it. On Windows, where there is no Nix, such a pin is first installed
from the prerelease `pin-<rev>` of this repository when it is published: a
release-style bundle, `reprobuild-<version>-windows-x86_64.zip` with its
`SHA256SUMS`, that the `pins` workflow builds from source at `rev` and packages
with that commit's own `scripts/release/package_windows_release.ps1`. It is
installed through the same verified path as a release (`install-pin-release.sh`
and `install-release.sh`); a missing prerelease builds from source as before,
and one that fails verification fails the job. On Linux the same prerelease
also carries `reprobuild-<version>-linux-x86_64.tar.gz`, and its line in the
same `SHA256SUMS`: the commit packaged as reprobuild's release packages its
Linux leg, relocated so it runs without `/nix/store` (its glibc loader and
every library bundled, each `bin/<app>` a `/bin/sh` launcher). It is the
**fallback after the cache**: `setup-reprobuild` installs it only when the
cache step admitted nothing (no configured cache holds the package, or none
could be consulted, which includes a cache `setup-nix`'s substituter
preflight found unreachable and removed), so a self-hosted runner that
reaches the cache keeps the cache's package, and a hosted runner gets the
bundle in seconds instead of a 47-68 minute source build. When the
preflight removed a cache and left only cache.nixos.org, which never holds
the package, the cache step does not ask at all: it logs `cache step
skipped: preflight removed <url>, no remaining substituter can hold the
package; using the pin prerelease` and the bundle is installed at once
(`setup-reprobuild/substitute-repro-package.sh` holds the rule). Asking
anyway cost a hosted job 4 min 22 s of evaluation and closure downloads
before the miss (job 143962215118). On a GitHub-hosted runner the preflight
also probes each cache other than cache.nixos.org once, with no retries
(1 min 10 s there before); self-hosted runners keep every retry, and a
self-hosted skip is a warning, not a notice. A Linux job whose
prerelease has no Linux bundle builds from source as before. A caller that
passes `from-source: true` (setup-dev-env: `repro-from-source: "true"`)
skips the prerelease on both systems and gets the source build of the same
`rev` (on Linux after the cache), for a job that runs `repro` from the engine
source checkout. `install-source` reports `pin-release` for either bundle. Afterwards the installed `repro --version` must report `version`, and
a source build must be at `rev`. `repro-build-pin` and `repro-version` remain
as explicit overrides only.

Consumers name these actions `@dev`, not by commit (operator, 2026-12-01;
this replaces the earlier rule that they pin a full commit). So the
pin a run installs is `pins/reprobuild.json` at the `dev` commit the run
resolved. Every run's log names that commit: the runner's `Download action
repository 'metacraft-labs/metacraft-github-actions@dev' (SHA:…)` line in
**Set up job**, or, in a job that runs the actions from a checkout, the
report step's `metacraft-github-actions: mga-ref '…' (SHA:…)`. A failed run
is replayed at that commit by dispatching the workflow with
`-f mga-ref=<sha>`. The consumer pattern, what it reproduces and what it does
not, is in the repository README, "Naming these actions by commit, and
replaying a run"; `replay/example-workflow.yml` is its canonical copy.

### From shell

`jq -r '.rev, .narHash' pins/agent-harbor.json`, and
`jq -r '.derived["runquota-src"]' pins/reprobuild.json` for a derived
reference. From Nix the same is `pins.reprobuild.derived.runquota-src`.

## Moving a pin

Bump with `tools/update-pin.sh <tool> <rev>`: it rewrites `rev`, `narHash`
and `derived` (from the fetched tree's `flake.lock`) and nothing else; update
`version` and `kind` by hand when the tool has them.
For Reprobuild it also rewrites `pinRelease`, the SHA-256 of each platform
archive of this repository's prerelease `pin-<rev>`, which
`setup-reprobuild` installs on Windows (route 0w) and on a Linux runner no
binary cache serves (route 0l). It reads the hashes from the downloaded
archives and refuses to record one that the prerelease's `SHA256SUMS`
disagrees with. `setup-reprobuild` installs an archive only when it hashes to
this record, and takes nothing from a prerelease whose commit and platform
have no record: those jobs build from source. `SHA256SUMS` comes from the
same release as the archive, so anyone able to replace one can replace both;
it is a cross-check, and the record, reviewed in a commit here, is what an
archive is held to. The `pins` workflow publishes `pin-<rev>` only when
it is started with `publish-pin-archives` (see "Publishing the pin's
archives"), so a bump normally finds no prerelease and drops the record; once
the prerelease is published, record it with
`tools/update-pin.sh --pin-release reprobuild`, as its own reviewed change.
A bump is a deploy for every consumer that follows the pin, so it needs a
review by the consuming repository's owners. Bump commits and pull requests
name the revision and its kind, for example "v0.2.34 (commit on agents; tag
without a release)".

A Reprobuild bump also needs an entry for the new `rev` in every consumer
table keyed by the pinned revision (the Windows review bindings, the
evm-recorder hook-factory reviewed table, and any like them), because those
tables fail closed on a `rev` they do not list. Per the manager's decision of
2026-11-27, a file byte-identical to the one reviewed at the previous pin is
recorded as a carry-forward, "carried forward from reviewed rev `<X>`,
byte-identical (verified by `<who>`, `<date>`)"; a file that differs needs a
review by its owner, recorded with who reviewed what. Hashes are never copied
forward without that byte comparison.

### Checking that the fleet follows the Reprobuild pin

`tools/check-fleet-repro-pin.sh [--local] [host ...]` checks that each host
runs the pinned commit. It compares store paths, not version strings, because
several pins report the same version. The `repro` that a bash login shell on
the host finds, resolved with `readlink -f`, must be the `bin/repro` of
`nix eval --raw "<flakeRef>#packages.<system>.<attrs.repro>.outPath"`. The
script evaluates that path locally, once per system. By default it reads the
pin from this repository's `dev`. `--pin-ref` names another branch and
`--pin-file` a local file. It prints one line per host
(`host system status resolved expected version`), or a JSON array with
`--json`. The exit status is 0 when every host is `ok`, 1 when some host
drifted (`mismatch`, `no-repro`, `windows-pins-mismatch`), 4 when the pin or
an expected path could not be evaluated, and 3 when the only problem is an
unreachable host. Another `repro` later on a host's `PATH` that resolves
elsewhere is noted on stderr (and as `shadowed` in the JSON) without changing
the status. A `--windows-host` has no store path to compare: the script
compares the Reprobuild `rev` in the operator's Windows pin record on that host
with the pin's `rev`, and reports `skipped-windows` when it cannot read the
record. That checks the recorded pin, not the installed bundle. The version
each host reports is recorded beside the result and proves nothing. The script
has no CI mode; it runs where ssh reaches the hosts. In CI the same check is
setup-dev-env's `repro-commit` output, which must equal the pin's `rev`, with
`repro-origin` = `pin`. `tools/test-check-fleet-repro-pin.py` holds the
script's hermetic tests.

## The gate

The `pins` workflow (`.github/workflows/pins.yml`) runs on every pull request
and push. Its job **`pins-gate`** is the required check; it always reports,
and passes trivially when a change touches no pin and none of the readers.

- `tools/check-pins.py` validates every file against the schema and that
  `tool` equals the file name, on every run. With `--remote` it also checks
  that `rev` exists, that the fetched tree matches `narHash`, that each `attrs`
  value is a package of the flake, that `rev` qualifies as its `kind`, and
  that every `derived` reference equals the fetched tree's `flake.lock`.
  Negative controls show that a pin naming a nonexistent commit fails, and so
  does one whose derived reference drifted.
- For the Reprobuild pin it runs sections 0 and 0b of the distribution guide:
  the pinned package, read through the flake output `pins` (which must agree
  with the JSON file), builds on Linux and macOS, and the binary reads the real
  workspace manifests (every metacraft-labs/repro-workspace branch among
  `latest`, `dev` and `agents` that exists; `latest` must, see
  `tools/workspace-manifest-branches.py`) and
  answers the managed-hook contract of the hooks it generates
  (`tools/check-reprobuild-fits-workspace.sh`).
- On a push to `agents` or `dev` that changes the Reprobuild pin or its
  readers, on the schedule, and on a dispatch from one of them, the
  `reprobuild-cache` job publishes the pinned outputs to the organisation's
  Attic cache from self-hosted runners (see "The pinned package in the
  organisation cache"). It is not part of the gate.
- When asked (`publish-pin-archives`), the `windows-pin-release-*` jobs publish the Windows
  bundle of a
  `dev-commit` or `agents-commit` pin as the prerelease `pin-<rev>` of this
  repository when it is missing or incomplete: build `rev` from source on
  GitHub's hosted `windows-2025` through `setup-reprobuild`, package it with the
  commit's `scripts/release/package_windows_release.ps1`, run the commit's
  release checks on the archive (`scripts/verify_release.sh`,
  `check_release_source_closure.sh`, `smoke_release_dev_exec.sh`), write
  `SHA256SUMS`, and publish from a separate job, whose
  `GITHUB_TOKEN` alone has `contents: write`. The prerelease is never
  "Latest", and its tag, title and notes say it is a pin-scoped build, not a
  Reprobuild release. It is not published from pull requests and is not part
  of the gate.
- The same dispatch lets the `windows-arm64-pin-release-*` jobs add
  `reprobuild-<version>-windows-aarch64.zip` to that prerelease when it lacks
  it (see "The Windows ARM64 archive in the pin prerelease").
- The `linux-pin-release-*` jobs do the same for the Linux bundle, into the
  same prerelease (see "The Linux bundle in the pin prerelease").
- It runs `setup-reprobuild` on Linux, macOS and Windows with no override,
  and with a release and a source-revision override. On Windows the pinned
  engine then runs a C compiler and the program it built under
  `repro internal io monitor`, and must pass the program's exit code through,
  let it do its real file I/O and write a trace for both.
- For the Nix pin (`nix-pin`, when the pin, `setup-nix` or the checker
  changed) it runs the remote checks with the workflow's own token, since the
  CI token provider App is not installed on NixOS (`PUBLIC_OWNERS` in
  `check-pins.py`; `--list-owners` leaves such an owner out of the `remote`
  matrix): the tag `version` is `rev`, `fleet.attr` at `fleet.nixpkgs`
  reports `version` and is built from `narHash`'s tree on every system, and
  every tarball downloads, hashes as pinned, matches the `.sha256` beside it
  and unpacks into `nix-<version>-<system>/`. Negative controls show that a
  wrong version and a wrong tarball hash fail. `setup-nix-pin` then runs
  `setup-nix` on hosted runners without Nix and requires the pinned version,
  on x86_64 Linux and arm64 macOS (and arm64 Linux, which is reported but
  not part of the gate), and shows that a pin of another hash or version is
  refused before anything is installed. Outside the gate, `nix-fleet`
  compares the pin with the `nix` of devops-modules `dev`'s locked `nixpkgs`
  (`check-pins.py --fleet-lock`); it runs on the schedule too, so a fleet
  relock that moves Nix without the pin is red within a week.
- For the CodeTracer pin it calls `.github/workflows/codetracer-mac-lock.yml`,
  which solves and checks CodeTracer's aarch64-darwin lock at the pinned
  revision on a hosted arm64 Mac (see "The CodeTracer pin and its Apple
  Silicon lock" in the repository README). It runs only under the rule
  below, and `pins-gate` passes it only when its `outcome` output is
  `confirmed` or `produced`.

The gate's legs cover x86_64 Linux, macOS (arm64) and Windows x64. The
`windows-11-arm` and `ubuntu-24.04-arm` runners are not part of it (manager
decision, 2026-11-26). They were covered only by the
manual-dispatch `validate-tool-candidates.yml` and
`validate-windows-hook-bootstrap.yml` workflows, which this repository has
retired. Outside the gate, the `windows-arm64-pin-release-*` jobs build and
install the pin on `windows-11-arm`; nothing in CI exercises a pin on
`ubuntu-24.04-arm` now.

### Publishing the pin's archives

A push and the weekly schedule never build or publish an archive of the pin.
The workflow has to be started with an input that asks for it. That is a stop
against accidents; it does not prove who asked.

```sh
gh workflow run pins.yml --ref dev -f publish-pin-archives=true
```

On `dev` that builds and publishes every archive the prerelease `pin-<rev>`
lacks; on `agents`, only the Linux one. Add `-f without-windows-arm64=true` to
leave out the Windows ARM64 archive. A dispatch without the input publishes
nothing. On a push to `dev` the plan jobs still run and say in a notice which
archive is missing.

Until the archives are published and recorded in `pinRelease`, a job that
follows a new pin gets Reprobuild from the binary cache where it can reach
one, and otherwise builds the commit from source: 47 to 68 minutes on a hosted
Linux runner, 16 to 19 minutes on `win-ci-bare-001`, and up to six hours on
the other Windows runners.

### The Windows ARM64 archive in the pin prerelease

Four jobs add `reprobuild-<version>-windows-aarch64.zip` to the prerelease
`pin-<rev>`. No other job needs them, so an ARM64 build that is slow or fails
holds up neither the Linux nor the Windows x64 archive.

1. `windows-arm64-pin-release-plan` decides whether the archive is missing and
   whether `pinRelease` records its hash.
2. `windows-arm64-pin-release-build` runs on GitHub's hosted `windows-11-arm`,
   a fresh machine each time. It clones `rev` and its siblings, then runs
   `tools/windows-arm64-pin-release.ps1` once per phase: build, package,
   verify, exec, smoke. The build is native: a compiler or a Nim that is not
   ARM64 is refused, and the commit's `scripts/verify_release.sh` requires
   every image in the archive to be ARM64 and to find its DLLs in the archive
   or in Windows. `exec` unpacks the archive elsewhere and runs one real
   `repro exec` in a new project; `smoke` is the commit's
   `smoke_release_dev_exec.sh`. An archive that fails any phase is not
   published.
3. `windows-arm64-pin-release-publish` verifies the artifact again and adds
   its line to `SHA256SUMS`. It starts after the two other publish
   jobs of its run have ended, with any result: they share one concurrency
   group per tag, which keeps only one waiting job.
4. `windows-arm64-pin-release-check` installs the pin on `windows-11-arm`
   through `setup-reprobuild` and requires the archive's route and an ARM64
   `repro.exe`. It runs once `tools/update-pin.sh --pin-release
reprobuild` has recorded the hash.

Every phase runs through `tools/run-with-silence-limit.ps1`. It ends the phase
after 15 minutes without output, when the phase's own total is used up, or 15
minutes before GitHub would end the job. The minute-by-minute `repro: still ...`
lines do not count as output; what a compiler writes to its log does. Before it
ends the phase it prints and saves (as the artifact
`windows-arm64-pin-release-evidence`) the names of the phase's own processes,
the last compiler line of its log, free disk, the sizes of the build and
temporary folders, memory in use and the page file. The phase then counts as
failed and is not run again.

While a phase runs, the script prints a line of its own every 5 minutes: how
long the phase has run, how long ago it last wrote, and the names of its own
processes. It reads at most 1 MiB of each followed file per poll, and leaves out
a line that grows past 64 KiB without ending (one line says how much), so a file
that grows without end cannot keep the limits from being checked; at the end
it shows the last 4 MiB of what is still unread. A guard
thread watches the loop that prints and checks the limits: when it stands still
for five minutes, the guard saves where it stood and ends the phase. Each
phase's step also has a `timeout-minutes` 10 minutes above the phase's own
total, which ends the step if all of that fails.

The Windows x64 archive is built by `setup-reprobuild`. Its toolchain setup runs
through the same script: 15 minutes without output or new files, or 60 in all,
end it. Each download prints its address first and is given up, and tried again,
after two minutes without an answer or further data.

### The pinned package in the organisation cache

The `reprobuild-cache` job puts the pinned Reprobuild outputs that consumers
install into the organisation's Attic cache, so that they download it instead
of compiling it:

| Leg              | Runner                                            | Outputs                            | Consumers                                                                                                                          |
| ---------------- | ------------------------------------------------- | ---------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------- |
| `x86_64-linux`   | `[self-hosted, linux, x64, ephemeral, x86-64-v3]` | `reprobuild`, `repro-binary-cache` | `setup-reprobuild` on Linux (`#reprobuild`); devops-modules' `checks/repro-*.nix` (`reprobuild`, `repro-binary-cache`), Linux only |
| `aarch64-darwin` | `[self-hosted, macos, arm64]`                     | `reprobuild`                       | `setup-reprobuild` on macOS                                                                                                        |

`default` and `repro` are the same derivation as `reprobuild`. The outputs are
read from the flake output `pins` (`pins.reprobuild.flakeRef`), which is the
reference devops-modules evaluates, so their store paths are the ones its
checks ask for.

It runs on self-hosted runners because `cache.metacraft-labs.com` resolves to
a NetBird overlay address that hosted runners cannot reach. Until 2026-11-26
the hosted `reprobuild-package` job pushed the package it had built; every
push timed out (`Connection timed out (os error 110)`; see runs 45667796580
and 45879841961) and, being `continue-on-error`, left the pin out of the cache
without failing anything.

Each leg:

1. fails unless `secrets.ATTIC_TOKEN` and `vars.ATTIC_CACHE`,
   `vars.ATTIC_ENDPOINT`, `vars.ATTIC_SUBSTITUTER` and
   `vars.ATTIC_TRUSTED_PUBLIC_KEY` are set, and unless `setup-nix`'s
   substituter preflight (`fail` mode) can read the cache with the token;
2. evaluates each output's store path and asks the cache for it
   (`nix path-info --store "$ATTIC_SUBSTITUTER"`);
3. builds or substitutes only the outputs the cache lacks, one derivation at a
   time on four cores (`--max-jobs 1 --cores 4`), since the self-hosted Linux
   runners have 10–20 GiB memory caps;
4. pushes those outputs with `attic push` (which sends their closure, less
   what the upstream caches already hold), with attic's configuration in the
   job's temporary directory rather than the runner's `HOME`,
   deleted when the step ends, and seen by attic alone (nix keeps reading the
   user `nix.conf` that `setup-nix` wrote);
5. fails unless the cache then holds every output, and lists them in the job
   summary.

The upload key, `ATTIC_TOKEN`, belongs in the environment `attic-push`, which
admits the branches `agents` and `dev`, and nowhere else: don't set it for the
repository or share the organisation's with it. Jobs that only read the cache
take `ATTIC_PULL_TOKEN`, the reading key, which may be set for the repository.

It never runs on a pull request: the cache is shared state, filled only from
the branches the pin is declared on, after the change landed. It runs on a
push only when `changes` says the Reprobuild pin or its readers changed; the
schedule and a dispatch always run it. A leg that finds every output in the
cache builds and pushes nothing, so re-running the job, the weekly schedule or
a dispatch completes a publish that failed. It is not in `pins-gate`'s
`needs`: the gate does not depend on the cache being reachable, and a failure
here is a red job on the branch, not a blocked pull request.

To check by hand that the cache holds a pinned output, from a host that
reaches it and has the cache's token in its Nix netrc:

```sh
ref="$(nix eval --raw .#pins.reprobuild.flakeRef)"
nix path-info --store https://cache.metacraft-labs.com/metacraft-private-infrastructure \
  "$(nix eval --raw "$ref#packages.x86_64-linux.repro-binary-cache.outPath")"
```

### The Linux bundle in the pin prerelease

Four jobs add `reprobuild-<version>-linux-x86_64.tar.gz` to the prerelease
`pin-<rev>` of a `dev-commit` or `agents-commit` pin:

1. `linux-pin-release-plan` (hosted) decides whether to build: the prerelease
   is missing, lacks the archive, or its `SHA256SUMS` has no line for it. It
   runs on a push to `agents` or `dev`, on the schedule, on a dispatch from
   one of them, and on a pull request from a branch of this repository whose
   Reprobuild part changed (never a fork's: the build runs the pull request's
   code with a read token at hand, and this repository is public). It asks for
   a build only on such a pull request, which publishes nothing, and on a
   dispatch with `publish-pin-archives`, which publishes. So a pull request builds only while
   the pin's prerelease lacks the bundle (one that moves the pin, or the
   first before any bundle exists), and a new push to it cancels its previous
   run. Outside pull requests one build per prerelease runs at a time.
2. `linux-pin-release-build` runs on `ubuntu-24.04`, a fresh machine for
   every run, with `REPRO_CACHE_DISABLE=1` and an empty
   `REPRO_STORE_ROOT`. It doesn't use the organisation cache, so the build's
   own dependencies are built there. It clones `rev` and the three
   siblings its packaging reads at the revisions `rev` locks (`runquota` and
   `nim-shm-lease` from the flake locks, `reprobuild-packages` from
   `repro.lock`), builds it the way `setup-reprobuild`'s Linux source route
   does (`just build` in reprobuild's dev shell, `REPROBUILD_BUILD_MODE=release`,
   `runquota-src` overridden to the sibling), and packages it with
   `tools/package-linux-pin-release.sh`. That script runs the commit's own
   stagers in the order reprobuild's `release-pipeline.yml` runs them for its
   Linux leg (`stage_release_completions.sh`, `stage_release_sources.sh`,
   `stage_release_runquota.sh`, `scripts/relocate_release_posix.sh`,
   `stage_release_macos_tools.sh`) and tars the tree; only the order is
   restated here, because reprobuild inlines it in that workflow instead of
   shipping a POSIX counterpart of `package_windows_release.ps1`. One step is
   this repository's: `tools/scrub-bundle-store-references.sh`, after the
   relocation, removes the `RPATH`/`RUNPATH` entries and `#!/nix/store/...`
   interpreter lines the relocation leaves. They are not what makes the tree
   run (every launcher passes `--library-path lib`), but the engine's
   old-style `DT_RPATH` is searched before it, so on a Nix host the engine of
   reprobuild's own v0.2.36 archive loaded `libm` and `librt` from
   `/nix/store` (measured 2026-12-02). It also adds `lib/libsqlite3.so.0`, a
   relative symlink to the bundled `lib/libsqlite3.so`: `runquotad` asks for
   the versioned name first, and on a miss in `lib/` the bundled Nix-built
   loader searches its compiled-in directories, which are its store path.
   All of this belongs in `relocate_release_posix.sh`. The job
   then runs the commit's release checks (`scripts/verify_release.sh`,
   `check_release_source_closure.sh`, `smoke_release_dev_exec.sh`) and
   `tools/check-relocatable-bundle.sh`, and uploads the archive and its
   `SHA256SUMS` as an artifact. It builds through its own steps rather than
   `setup-reprobuild` because that action may install the package from a
   cache or an earlier bundle, which never produces the source tree the packaging
   needs. It holds no write permission.
3. `linux-pin-release-publish` (hosted, `contents: write`, never on a pull
   request) re-verifies the artifact and uploads it. The prerelease has one
   `SHA256SUMS` for both archives, so this job and `windows-pin-release-publish`
   each upload the union of their line and the published lines
   (`tools/merge-pin-release-sums.py`), and they share one concurrency group
   per tag so they cannot interleave.
4. `linux-pin-release-check` runs on a hosted `ubuntu-24.04` runner, which has
   no Nix (the job fails if `/nix` exists). It takes the archive from the
   prerelease when it is published there, otherwise from the build's artifact
   (a pull request), verifies it against its `SHA256SUMS` line, unpacks it into
   a random directory and moves it to another, and requires
   `tools/check-relocatable-bundle.sh` with `REQUIRE_NO_NIX_STORE=1`: no
   launcher, script interpreter, executable's `PT_INTERP` or `RPATH`/`RUNPATH`
   names `/nix/store`; every library the bundled loader resolves is inside the
   tree; `repro --version`, `--help` and `capabilities` and the bundled
   RunQuota run with `env -i PATH=/usr/bin:/bin`; and under `LD_DEBUG=libs`
   every object the thin client, the engine and `runquotad` load is the
   bundle's and no search path the bundle sets names the store, nor does a
   library missing from `lib/` send the bundled Nix-built loader to its
   compiled-in directories, which are its store path (the check names the
   library that missed). (The loader-launched `bin/.<app>.real`
   images keep the build's store `PT_INTERP`, which nothing consults; the check
   reports them.) It then runs the commit's `verify_release.sh` with its
   multi-distro Docker sweep required, and writes the install time beside the
   source route's to the job summary.

None of them is in `pins-gate`'s `needs`. A failed build or publish leaves
hosted Linux jobs on the source route, which `setup-reprobuild` announces.

What the bundle install hands later steps: its `bin/` on `PATH`, the
`install-source` (`pin-release`) and `repro-bin-dir` outputs, as the Windows
bundle and a Reprobuild release archive (`install-release.sh`) do, and
`REPROBUILD_NIX_DAEMON_BIN=<bin>/reprobuild-nix-daemon`. Every route exports
that variable on Linux and macOS (the package and cache routes name the Nix
package's `libexec/reprobuild-nix-daemon`, the source route its
`build/bin/reprobuild-nix-daemon`, the release archive and the Linux bundle
their `bin/reprobuild-nix-daemon`), and consumers rely on it: recorder
workflows assert it after setup, and `--tool-provisioning=nix` starts the
helper outside any build shell. The two `bin/` routes share
`setup-reprobuild/export-nix-daemon-bin.sh`, which refuses a tree with no
executable helper; `install-pin-release.sh` calls it on Linux only (macOS
never takes it), the release step on Linux and macOS. Release archives
before v0.2.0 carry no helper (checked: v0.1.3 has none; v0.2.0, v0.2.10 and
v0.2.36 have it on Linux and macOS), so the release route now refuses them
there. Until 2026-12-05 neither route exported it, and a consumer that fell
back to the bundle when the cache timed out failed on
`REPROBUILD_NIX_DAEMON_BIN: unbound variable` (codetracer-ton-recorder PR
#21, job 145499290176). A source build also
exports its build environment (`RUNQUOTAD_BIN`, the `*_SRC` trees,
`REPROBUILD_BOOTSTRAP_PYTHON`, `REPRO_FOREIGN_ENV_BASH`, ...). The bundle
needs none of that: the engine itself also finds its Nix helper at
`bin/reprobuild-nix-daemon` beside itself
(`NixDaemonRelativePaths` in reprobuild's `repro_build_engine.nim`),
`runquotad` in its own `bin/`, and the sources it compiles recipes against in
`share/repro/` (`smoke_release_dev_exec.sh`, which the build job runs, is a
real `repro exec` from the archive alone). The consumers that read the source
route's products (io-mon's `ci-reprobuild.yml` reads
`REPROBUILD_BOOTSTRAP_PYTHON`, and it and runquota's read the source checkout,
which is setup-dev-env's `repro-source-directory` under `RUNNER_TEMP`; they
still name it `.reprobuild-src`, a compatibility link to it that goes once no
workflow reads `.reprobuild-src` from the checkout)
ask for `from-source` and pin `io-mon`, so they never reach the bundle
(checked 2026-12-02 across the workflows of agent-harbor, codetracer, gosti,
io-mon, reprobuild, runquota and this repository).

### When the CodeTracer lock job runs

The job holds a hosted arm64 Mac for half an hour or more, so it does not
follow the "anything unclear counts as changed" rule the other parts use. The
CodeTracer files are `pins/codetracer.json`,
`.github/workflows/codetracer-mac-lock.yml` and
`tools/codetracer-mac-lock.py`. The `changes` job decides:

| Event                    | The Mac job runs when                                                                                                      |
| ------------------------ | -------------------------------------------------------------------------------------------------------------------------- |
| `pull_request`           | the pull request's diff against its base touches a CodeTracer file, or the diff cannot be computed                         |
| `push` (`agents`, `dev`) | the push's diff against `before` touches a CodeTracer file (or cannot be computed), **and** the push is not proven (below) |
| `schedule`               | never                                                                                                                      |
| `workflow_dispatch`      | only when the `codetracer-mac-lock` input is true                                                                          |

A push is proven when HEAD is a merge commit, its second parent (the merged
branch) carries byte-identical CodeTracer files, and a `pull_request` run of
this workflow on that parent succeeded with `codetracer-mac-lock / result`
and `pins-gate` both successful (read with the job's `actions: read` token).
That is the normal landing: a pull request merged with a merge commit, so a
bump runs the Mac once on its pull request into `agents` and once on the
promotion pull request into `dev`, not again on either merge push. A direct
push, a squash or rebase merge, a merge that changed the files itself, or an
API error is not proven, and the Mac runs. `agents` has no ruleset requiring
pull requests, which is why the proof is read from the run rather than
assumed from the branch.

When the job does not run, it is `skipped` and `pins-gate` accepts that
because `codetracer` is false; the required check still reports. To solve
the lock by hand, dispatch `pins` with `codetracer-mac-lock` set, or dispatch
`codetracer-mac-lock.yml` on its own (it also takes an explicit revision and
the negative control).

### Tokens

The `remote` job runs one leg per owner the pins name, and each leg mints a
token from the shared `CI_TOKEN_PROVIDER_APP_ID` / `CI_TOKEN_PROVIDER_PRIVATE_KEY`
secrets: the `metacraft-labs-ci-token-provider` App, id 3115338. The App is
registered with `contents: write`, `pull_requests: write`, `actions: read` and
organization `self_hosted_runners: write`, so the leg narrows its token to the
least it needs:

- `permission-contents: read` and no other `permission-*` input. Everything
  the leg does is a read of repository contents: `check-pins.py --remote` calls
  the commits, compare, `git/ref/tags` and releases endpoints, and Nix fetches
  the pinned tree and its inputs as tarballs.
- `repositories:` the repositories the owner's pins name
  (`check-pins.py --list-repos --owner <owner>`): `codetracer` and
  `reprobuild` for metacraft-labs, `agent-harbor` for agent-harbor. Every
  other flake input the pinned revisions evaluate is public. For CodeTracer
  that includes listing `packages.<system>`: CodeTracer `a7cddd8bc` names
  four private inputs (`codetracer-native-backend`,
  `codetracer-native-recorder`, `codetracer-visual-replay`, `lldb-sys.rs`),
  but on 2026-11-24 both systems' package names evaluated with no token at
  all, in an empty store.

An empty `repositories:` input would mint a token for every repository the
owner's installation covers, so the step that lists the repositories fails
rather than hand the minting step an empty list.

The CodeTracer lock job (`codetracer-mac-lock.yml`) mints its own tokens from
the same secrets, with `permission-contents: read` but no `repositories:`
input: it reads and clones every sibling CodeTracer's locks name, some of them
private, and that set moves with CodeTracer rather than with the pins.

The Windows pin prerelease jobs use two credentials. `windows-pin-release-build`
mints an App token with `permission-contents: read` and no `repositories:`
input, as the lock job does: it clones the pinned reprobuild commit and the
siblings its Windows build reads, which move with reprobuild's lock. It holds
no write permission. `windows-pin-release-publish` uses no App token: its
`GITHUB_TOKEN` with `contents: write` creates the release in this repository;
only the three publish jobs of the workflow write. Publishing the prerelease in
`metacraft-labs/reprobuild` instead would need a token that can create a tag
there; the App is not registered with the `workflows` permission, which a
tag on a commit whose workflow files differ from the default branch may need
(reprobuild's own clingo producer workflow notes that its `GITHUB_TOKEN` may
not create a tag there).

The Linux pin bundle jobs use the same two, with the same scopes:
`linux-pin-release-build` mints the read-only App token for the reprobuild
commit, its siblings and the dev shell's private flake inputs, handed to the
clone and build steps through `refresh-build-auth/step-token-env.sh` in their
own environment only (`setup-nix` installs no GitHub credential for later
steps; the packaging and verification steps after the build, which can outlast
it, each run inside `refresh-build-auth`, which mints a token for that step
only), and uses no cache credential;
`linux-pin-release-publish` writes with its `GITHUB_TOKEN`.

**The App is public and installed on the agent-harbor organization** as
installation 185313720, with repository selection **all** (verified
2026-11-24 with `gh api orgs/agent-harbor/installations`). The installation
exists so this workflow can verify the revisions in `pins/agent-harbor.json`
and `pins/agent-harbor-llm-proxy.json`. The first three attempts to install
it produced no installation the workflow could see (`GET
/repos/agent-harbor/agent-harbor/installation` answered 404): the App was
then private ("Only on this account") and could not be installed on another
organization. The operator made it public and then installed it.

Because the installation covers every agent-harbor repository, it no longer
limits which repositories this workflow's token can reach. The narrowing on
the minting step is now the only limit: `repositories:` keeps the
agent-harbor token to the pinned repository, and `permission-contents: read`
keeps it from the App's write permissions. A pin naming another agent-harbor
repository needs no change to the installation; the workflow adds that
repository to the owner's token. `tools/test-check-pins.py` checks that the
minting step keeps both inputs and that the listing step fails rather than
hand it an empty list.
