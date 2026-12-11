# Composite actions use third-party actions by movable tag in steps that hold secrets

|             |                                                                               |
| ----------- | ----------------------------------------------------------------------------- |
| Status      | open (audit-mgr #608, routed)                                                 |
| Recorded    | 2026-12-11                                                                    |
| Observed in | metacraft-github-actions @ 6b8f97073e                                         |
| Area        | setup-dev-env/action.yml, setup-nix/action.yml, refresh-build-auth/action.yml |
| Severity    | medium (depends on an upstream tag being moved)                               |

## Observed

Every reference these composite actions make to this repository's own actions
is a full commit SHA. The third-party references are tags:

- `actions/github-script@v7` appears five times in setup-dev-env, once in setup-nix
  and once in refresh-build-auth. In setup-dev-env's step "Start the job credential
  broker" it receives the CI App private key in its environment.
- `actions/create-github-app-token@v2` in refresh-build-auth receives the App private key.
- `DeterminateSystems/nix-installer-action@v22` in setup-nix installs Nix with root
  privileges. `pinned-nix.sh` notes that the installer binary it fetches is not verified.

These actions run in about 43 repositories' jobs. A tag that moved upstream would
change, at once and without a commit here, the code that holds the App key and root
on the self-hosted runners.

## Expected

Not specified. Proposed: the same rule this repository already applies to its own
actions and in `release-tools.yml`. Every `uses:` in a composite action names a
full commit SHA, with the tag in a comment, and a lint enforces it.

## Evidence

Read at 6b8f97073e: `rg -n 'uses: ' */action.yml` lists 11 references without a 40-hex
SHA, all third-party, in setup-dev-env, setup-nix and refresh-build-auth.

## Suggested direction

Pin each to a commit SHA. Add a check in `tools/lint.sh` that rejects non-SHA `uses:`
in `*/action.yml`. Pin the Nix installer binary by checksum. Trade-off: upgrades
become explicit commits (Dependabot or Renovate can propose them).

## Related

The consumer policy of following `@dev` (README.md, "Following dev"); #603, #607.
