# A prebuilt repro leaves the engine's sibling-first sources unprovisioned

|             |                                                                                                                |
| ----------- | -------------------------------------------------------------------------------------------------------------- |
| Status      | open                                                                                                           |
| Recorded    | 2026-12-16                                                                                                     |
| Observed in | metacraft-github-actions @ 0df1242e98 (dev), pinned engine reprobuild 59bfc5b74e (0.2.38)                      |
| Area        | setup-reprobuild (prebuilt install path), setup-dev-env, reprobuild-provision/provision-reprobuild-siblings.sh |
| Severity    | high for consumers: a Windows job stops in setup-dev-env, before any of its own work                           |

## Observed

agent-harbor release dry run 49732715414 (2026-12-16, ref `pin/0.6.29`,
`mga-ref` = `dev` = 0df1242e98), job "Build Windows installers (x64)" on a garm
Windows runner. `setup-reprobuild` installed the pinned prebuilt Reprobuild
0.2.38 (agents-commit 59bfc5b74e), the job checked the reprobuild sibling out
at that commit, and `setup-dev-env` then stopped:

```
repro exec: error: 2 packages have no acceptable source:
  - no acceptable source for SHM_GSET_SRC (shm_gset.nim): ...\reprobuild pins 'nim-shm-gset' at d0bef92147533b0767246dc37f0340c358c91e0d, there is no checkout of it at ...\nim-shm-gset, and $SHM_GSET_SRC is not set
  - no acceptable source for CLI_SPEC_SRC (clispec.nim): ...\reprobuild pins 'nim-cli-spec' at 4b25b3fda304a567be036dfadbe4ef42b0c93924, there is no checkout of it at ...\nim-cli-spec, and $CLI_SPEC_SRC is not set
```

The engine's `config.nims` (59bfc5b74e) registers five sibling-first packages
with `addSiblingFirstPackagePath`: `nim-shm-gset`, `nim-cli-spec`,
`nim-entrypoints`, `nim-exec-protocols` and `nim-confutils`. `repro exec`
compiling a consumer's `repro.nim` needs each one, as a checkout beside the
consumer or through its `*_SRC` variable.

`provision-reprobuild-siblings.sh` clones exactly these on Windows (lines
~385-412: `nim-shm-gset` from `dev`, the other four when the reprobuild lock
pins them). But it runs only on the **source-build** path ("Only the source
constructor clones the Reprobuild worktree and provisions"). On the
**prebuilt** path, which this job took, nothing provisions them, so each
consumer has to list the engine's sibling-first packages in its own
`.github/sibling-repos`, at the engine's pins, and keep that list in step with
every engine bump on `dev`. That is how agent-harbor broke: its 0.6.19 run did
not need these siblings, and the engine `dev` moved to does.

In the same run, `nim-entrypoints`, `nim-exec-protocols` and `nim-confutils`
did not fail; the mechanism that supplied them was not established. Also,
`nim-shm-gset` is cloned from `dev` on the source path although the engine pins
it (its `.github/sibling-repos` says `nim-shm-gset=d0bef921...`, and its
`flake.nix` input names that commit).

## Expected

Proposed: whichever path installs the engine, the action that runs
`repro exec` for a consumer provides every sibling-first source the engine's
`config.nims` registers, at the revision the engine pins for it (its
`repro.lock`, else a direct `flake.lock` input, else its
`.github/sibling-repos`, as `pinnedSiblingRevision` reads them). It does this
either by cloning them beside the consumer or by exporting their `*_SRC`
variables to trees at those revisions. Consumers then list only their own
siblings, and an engine bump on `dev` cannot break them by needing a new one.

## Evidence

- Run: https://github.com/agent-harbor/agent-harbor/actions/runs/49732715414,
  job "Build Windows installers (x64)" (job id 153202586759): the
  `setup-dev-env: repro exec failed (exit 1)` step and the two lines above.
- metacraft-github-actions @ 0df1242e98: `pins/reprobuild.json` (rev
  59bfc5b74e, kind `agents-commit`);
  `reprobuild-provision/provision-reprobuild-siblings.sh` (Windows block,
  `LOCKED_ONLY_SIBLINGS`); `setup-reprobuild/action.yml` (the source-only
  provisioning note).
- reprobuild @ 59bfc5b74e: `config.nims` (`addSiblingFirstPackagePath` calls,
  lines ~1224-1257; `pinnedSiblingRevision`, ~715).
- Consumer workaround: agent-harbor adds the five packages to its own
  `.github/sibling-repos` at the engine's pins, with a contract that reads
  `dev`'s engine pin and that engine's `config.nims` (agent-harbor
  `tests/release_engine_siblings_contract.py`).
