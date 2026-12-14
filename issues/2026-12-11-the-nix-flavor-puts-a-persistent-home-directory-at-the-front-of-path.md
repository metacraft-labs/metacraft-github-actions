# The nix flavor of setup-dev-env puts a persistent home directory at the front of PATH

|             |                                                       |
| ----------- | ----------------------------------------------------- |
| Status      | open (audit-mgr #604, routed to cloud-supply)         |
| Recorded    | 2026-12-11                                            |
| Observed in | metacraft-github-actions @ 6b8f97073e                 |
| Area        | setup-dev-env/action.yml, nix flavor dev-exec wrapper |
| Severity    | medium                                                |

## Observed

For `env-flavor: nix`, setup-dev-env writes `dev-exec` to `$HOME/.local/bin` and
appends that directory to `$GITHUB_PATH`, which prepends it for every later step.
On persistent self-hosted runners `$HOME` outlives the job and is shared by every job
of that runner user. Whatever else is in that directory, from an earlier or a
concurrent job, then resolves ahead of the system tools (`git`, `nix`, ...) for the
rest of a job that may hold credentials. Concurrent jobs also overwrite each other's `dev-exec`.

The windows-diy and reprobuild flavors already avoid this. They create the wrapper in a
fresh directory under `RUNNER_TEMP`, and their comment explains why: "The runner
profile is persistent, so a wrapper an earlier job left in a shared directory such as
%USERPROFILE%\.local\bin must never be the one that resolves".

## Expected

The same rule for all three flavors: PATH entries the action adds are owned by
this run (setup-dev-env's own windows-diy comment, quoted above).

## Evidence

Read at 6b8f97073e: setup-dev-env/action.yml, the nix-flavor step that writes the
`dev-exec (nix flavor)` heredoc (`mkdir -p "$HOME/.local/bin"` ... `echo "$HOME/.local/bin" >> "$GITHUB_PATH"`),
and the windows-diy step building `$binDir` under `RUNNER_TEMP`.

## Suggested direction

Create the nix wrapper in `mktemp -d "$RUNNER_TEMP/nix-dev-exec.XXXXXX"` and put
only that directory on PATH. While there, quote the flake arguments in the
generated script with `printf %q`. They are now spliced in as raw text
(`$OVERRIDE_FLAGS$ATTR_FLAG$EXTRA_FLAGS`).

## Related

#412, #603, #605.
