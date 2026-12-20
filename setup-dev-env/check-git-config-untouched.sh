#!/usr/bin/env bash
#
# check-git-config-untouched.sh -- the closing check: this action left later
# steps no GitHub credential.
#
# It runs as a later step does, with the job environment the action's steps
# wrote, and fails when it finds
#
#   * the job's Git runtime configuration changed during the action:
#     GIT_CONFIG_COUNT by value (an installed credential helper always
#     changes it), GIT_CONFIG_PARAMETERS by presence (its value is not
#     recorded: it may carry a credential);
#   * a token file in the job credential directory (`git-token`,
#     `nix-access-tokens.conf`), which older revisions of setup-nix and the
#     setup-dev-env credential broker wrote;
#   * a GitHub `access-tokens` entry in NIX_CONFIG, in $HOME's nix.conf or in
#     Nix's effective configuration (every include and layer, when `nix` is on
#     PATH), or a `machine github.com` entry in the job's netrc.
#
# A credential of the last three kinds that was already there when the action
# started (START_CREDENTIALS non-empty: an earlier step of the job put it
# there) is reported as a warning: it is not this action's.
#
# `--scan` prints what it finds of the last three kinds, one per line, and
# exits 0; record-git-access.sh records that at the start.
#
# Environment: START_GIT_CONFIG_COUNT, START_GIT_CONFIG_PARAMETERS and
# START_CREDENTIALS, the recording step's outputs (`unset` when absent;
# `set`/`unset` for the second).
set -euo pipefail

problems=()

dir="${MCL_JOB_CREDENTIALS_DIR:-}"
if [[ -n $dir && -d $dir ]]; then
  for f in git-token nix-access-tokens.conf; do
    [[ -e $dir/$f ]] && problems+=("a token file is left for later steps: \$MCL_JOB_CREDENTIALS_DIR/$f")
  done
  if [[ -f $dir/netrc ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      [[ $line =~ (^|[[:space:]])machine[[:space:]]+github\.com([[:space:]]|$) ]] &&
        problems+=("the job netrc has a github.com entry") && break
    done <"$dir/netrc"
  fi
fi

github_access_tokens() { # <text>
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^[[:space:]]*(extra-)?access-tokens[[:space:]]*=.*github\.com ]] && return 0
  done <<<"$1"
  return 1
}
if [[ -n ${NIX_CONFIG:-} ]] && github_access_tokens "$NIX_CONFIG"; then
  problems+=("NIX_CONFIG carries a github.com access token")
fi
conf="${HOME:-}/.config/nix/nix.conf"
if [[ -f $conf ]] && github_access_tokens "$(<"$conf")"; then
  problems+=("$conf carries a github.com access token")
fi
# What Nix itself would use, through every include and configuration layer.
if command -v nix >/dev/null 2>&1; then
  effective="$(nix --extra-experimental-features nix-command config show access-tokens 2>/dev/null || true)"
  if [[ $effective =~ (^|[[:space:]])github\.com= ]]; then
    problems+=("Nix's effective access-tokens has a github.com entry")
  fi
fi

if [[ ${1:-} == --scan ]]; then
  [[ ${#problems[@]} -eq 0 ]] || printf '%s\n' "${problems[@]}"
  exit 0
fi
if [[ ${#problems[@]} -gt 0 && -n ${START_CREDENTIALS:-} ]]; then
  for p in "${problems[@]}"; do
    echo "::warning::setup-dev-env: an earlier step left later steps a GitHub credential: $p" >&2
  done
  problems=()
fi
now_count="${GIT_CONFIG_COUNT-unset}"
if [[ -n ${GIT_CONFIG_PARAMETERS+set} ]]; then now_parameters='set'; else now_parameters='unset'; fi
start_count="${START_GIT_CONFIG_COUNT:-unset}"
start_parameters="${START_GIT_CONFIG_PARAMETERS:-unset}"
if [[ $now_count != "$start_count" || $now_parameters != "$start_parameters" ]]; then
  problems+=("the job's Git configuration changed (GIT_CONFIG_COUNT ${start_count} -> ${now_count}, GIT_CONFIG_PARAMETERS ${start_parameters} -> ${now_parameters})")
fi

if [[ ${#problems[@]} -gt 0 ]]; then
  for p in "${problems[@]}"; do
    echo "::error::setup-dev-env: this action must leave later steps no GitHub credential, but $p" >&2
  done
  exit 1
fi
echo "setup-dev-env: later steps get no GitHub credential from this action"
