# setup-dev-env reuses leftover sibling checkouts and runs Git under their own configuration

|             |                                                                                                                                                   |
| ----------- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| Status      | open (audit-mgr #605, routed to cloud-supply)                                                                                                     |
| Recorded    | 2026-12-11                                                                                                                                        |
| Observed in | metacraft-github-actions @ 6b8f97073e                                                                                                             |
| Area        | setup-dev-env/reconcile-locked-sibling.sh, setup-reprobuild/reveal-sibling-pin-ancestry.sh, reprobuild-provision/provision-reprobuild-siblings.sh |
| Severity    | medium                                                                                                                                            |

## Observed

On persistent runners, sibling checkouts that an earlier job left next to the consumer are reused:

- `reconcile_locked_sibling()` accepts an existing `$RUNNER_WORKSPACE/<name>` whose
  origin URL matches `repro.lock`. It then runs `git status`, `git fetch`
  (with the job's scoped GitHub auth) and `git checkout` inside it. Git honours
  that repository's own `.git/config` and hooks, so a previous job's checkout
  decides which programs run and where the fetch sends the auth header.
- `reveal-sibling-pin-ancestry.sh` fetches into shallow leftovers in the
  consumer's parent directory without checking their origin. It runs by default
  where Reprobuild is built from source, e.g. macOS.
- `provision-reprobuild-siblings.sh` skips the clone when `../<name>` already
  exists, so the existing tree is built as the sibling. Its later ancestry check
  accepts local commits on top of the pin.

`clone-siblings` deletes and re-clones instead, which does not have this exposure.

## Expected

Not specified. Proposed: a checkout the current run did not create is not
trusted for configuration or content. Either it is re-cloned, or Git runs
with the repository-config features that execute programs or redirect
traffic disabled.

## Evidence

Read at 6b8f97073e: `locked_sibling_clean()` and `reconcile_locked_sibling()` in
setup-dev-env/reconcile-locked-sibling.sh; the shallow-unshallow fetch loop in
setup-reprobuild/reveal-sibling-pin-ancestry.sh; the existing-directory skip in
reprobuild-provision/provision-reprobuild-siblings.sh. Inferred from code.

## Suggested direction

Re-clone, as `clone-siblings` does. Trade-off: time and bandwidth on large siblings.
The alternative is to run every Git command in those trees with
`-c core.fsmonitor=false -c core.hooksPath=/dev/null -c protocol.ext.allow=never`,
an empty `http.proxy`, `GIT_CONFIG_NOSYSTEM`, and to refuse checkouts whose
`.git/config` carries keys outside an allowlist.

## Related

#412, #603, #604.
