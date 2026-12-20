# devops-modules setup-nix still runs an unpinned nix-installer

|             |                                                                                                                |
| ----------- | -------------------------------------------------------------------------------------------------------------- |
| Status      | open                                                                                                           |
| Recorded    | 2026-12-20                                                                                                     |
| Observed in | metacraft-github-actions setup-nix with `setup-nix/nix-installer.pin`; devops-modules `dev` @ d23a2edd79       |
| Area        | devops-modules `.github/setup-nix`, its `scripts/check-setup-nix-alignment.py`; test.yml `setup-nix-alignment` |
| Severity    | medium: the setup-nix alignment check fails on both sides until devops-modules follows                         |

## Observed

This repository's setup-nix names `DeterminateSystems/nix-installer-action` by commit
(`ef8a148080ab6020fd15196c2084a2eea5ff2d25`, the commit `v22` names) and runs the
nix-installer release `setup-nix/nix-installer.pin` names: `setup-nix/pinned-installer.sh`
downloads it, checks its SHA-256 and hands it to both install steps through `source-binary`.

devops-modules' `.github/setup-nix` still names the action `@v22` and lets it download
whatever nix-installer its stable channel serves when it runs.

`scripts/check-setup-nix-alignment.py` runs in two places: in test.yml's
`setup-nix-alignment` job, against devops-modules' `dev`, and daily in devops-modules,
against this repository's `dev`. It reports three differences:

    setup-nix drift: installer action differs: devops-modules DeterminateSystems/nix-installer-action@v22, metacraft-github-actions DeterminateSystems/nix-installer-action@ef8a148080ab6020fd15196c2084a2eea5ff2d25
    setup-nix drift: installer install step: source-binary differs: devops-modules None, metacraft-github-actions '${{ steps.pinned-installer.outputs.path }}'
    setup-nix drift: installer retry step: source-binary differs: devops-modules None, metacraft-github-actions '${{ steps.pinned-installer.outputs.path }}'

## Expected

- Both actions run the same installer-action commit and the same verified nix-installer.
- The check compares the installer script, its pin and its suite byte for byte, as it
  already does for `pinned-nix.sh`.

## Proposed change

The patch is `2026-12-20-devops-modules-setup-nix-still-runs-an-unpinned-nix-installer.devops-modules.patch`,
beside this file. It applies with `git am` to devops-modules `dev` at d23a2edd79.

- Both install steps name the action by the same commit. They take `source-binary` from a
  new "Download the pinned nix-installer" step, which runs `pinned-installer.sh fetch`.
- It adds byte-identical copies of `pinned-installer.sh`, `nix-installer.pin` and
  `tests/pinned-installer-test.sh`.
- The alignment check compares those three files. Its fixture is refreshed from this
  repository's `setup-nix/action.yml`, and its suite gains drift cases for the three files.
- The suite runs in the Nix sandbox (`checks.setup-nix-pinned-installer`) and on the
  self-hosted legs of ci.yml.

With the patch applied, the check reports that the two actions agree. The checker's suite,
devops-modules' setup-nix suites and the new suite (also under Bash 3.2) pass. The Nix
sandbox checks and the hosted install job were not run.

## Landing order

Each side's check compares against the other side's `dev`. Whichever change lands first
therefore fails its alignment job until the other lands, so land the two back to back.

## Related

The pinned nix-installer in this repository: `setup-nix/nix-installer.pin` and
`setup-nix/pinned-installer.sh`.
