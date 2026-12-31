# Jobs on one persistent runner share Nix's fetcher cache

|             |                                                                                 |
| ----------- | ------------------------------------------------------------------------------- |
| Status      | fixed in setup-nix by the commit that adds `setup-nix/job-nix-cache.sh`         |
| Recorded    | 2026-12-28                                                                      |
| Observed in | jobs of different repositories on one persistent macOS arm64 runner, Nix 2.34   |
| Area        | setup-nix, and through their pins setup-dev-env and setup-reprobuild            |
| Severity    | medium: an unrelated job stops with `NAR hash mismatch` until the entry is gone |

## Observed

A job checks out a repository that has submodules and evaluates its flake from
the checkout. A later job on the same runner fetches the same revision as a
`github:` input, locked in its own repository, and stops:

```
error: NAR hash mismatch in input 'github:<owner>/<repo>/<rev>?narHash=...',
expected 'sha256-uLus...' but got 'sha256-TU0c...'
```

## Cause

Nix files the hash of a fetched tree in `fetcher-cache-v*.sqlite`, below
`~/.cache/nix`, under a fingerprint of the input. For a clean Git checkout and
for a `github:` archive that fingerprint is the bare revision. The two trees
differ when the repository has submodules: the archive holds an empty directory
for each one, and Nix's reading of a checkout does not. The first job's hash is
then compared with the second job's tree.

Nix fixed the reading of the checkout in 2.35.3 and 2.36.0
(NixOS/nix pull request 16397 for issue 13698; see also issue 14317). 2.34 does not have the
fix.

## Resolution

Each job uses its own Nix cache directory. `setup-nix`'s first step makes a new
`$RUNNER_TEMP/nix-cache.XXXXXX` and exports it as `NIX_CACHE_HOME`, which Nix
uses for the fetcher cache, the Git cache, the tarball cache and the evaluation
cache. The runner empties `RUNNER_TEMP` when a job completes, also a cancelled
one, and again before the next job. It skips what it cannot delete, so the name
is new for every job and a leftover is never used again.

A locked input that is still in the Nix store is mostly not fetched again.
Measured on Linux with the inputs in the store: evaluating one small dev shell
took 10.5 s with an empty cache and 8.6 s with a warm one; resolving every input
of a very large flake took 27.5 s and 1.4 s.

Test: `setup-nix/tests/job-nix-cache-test.sh`.
