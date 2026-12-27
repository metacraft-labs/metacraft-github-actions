# check-app-key-flow

Reports every place a GitHub App private key goes other than the key
input of a reviewed minting step at a reviewed commit. The check itself is
[`tools/check-app-key-flow.py`](../tools/check-app-key-flow.py)
(python3 with PyYAML), which reads every workflow under
`.github/workflows/` and every `action.yml` in the checkout. It refuses a
key that reaches:

- a `run:` step or any `env:` block;
- a composite or another action (third-party, first-party or local);
- a reusable workflow that misuses it (`secrets:`, including `inherit`).

It also refuses a minting action named by a tag or a branch.

```yaml
- uses: actions/checkout@fbc6f3992d24b796d5a048ff273f7fcc4a7b6c09 # v5.1.0
  with:
    persist-credentials: false
- uses: metacraft-labs/metacraft-github-actions/check-app-key-flow@<sha> # a full 40-hex commit
  with:
    mode: warn # or refuse
```

## Modes

- **`warn`** (the default) annotates each finding as a warning and never
  fails the job. That holds even when a file cannot be parsed or the check
  cannot run, for example because PyYAML is missing.
- **`refuse`** annotates each finding as an error and fails the job on
  any finding, on an unreadable file, or when the check cannot run.

A repository listed under `refuse` in [`policy.json`](policy.json) is
refused whatever `mode` says. A repository moves to `refuse` by being added
to that list once its workflows pass, and cannot move back from its own
workflow. Any other `mode` value fails the step.

## Reviewed minting steps

`policy.json` names each minting action, its key input, and the only full
commits at which it is accepted:

- `actions/create-github-app-token`, at v3.4.0 (`private-key`);
- `refresh-build-auth` (`private-key`) and `setup-dev-env`
  (`app-private-key`) of this repository, at the listed commits.

A minting action at any other commit, at a tag, or at a branch such as
`@dev` is a finding. A key input outside that list is a finding too.

Run against this repository itself, the check also accepts
`./refresh-build-auth` and `./setup-dev-env` by path, and trusts their own
`action.yml`. In any other repository a local `./refresh-build-auth` is an
ordinary composite.

## Tests

```sh
python3 -I tools/test_check_app_key_flow.py            # the check
python3 -I tools/test_check_app_key_flow.py --mutants  # 25 mutants, all must be killed
python3 -I check-app-key-flow/test-run.py              # this action: modes, policy, this repository
python3 -I check-app-key-flow/test-run.py --mutants
```
