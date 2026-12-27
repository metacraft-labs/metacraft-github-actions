#!/usr/bin/env bash
#
# record-git-access.sh -- record the job's Git runtime configuration as this
# action found it, for the closing check (check-git-config-untouched.sh).
#
# This action installs no Git credential for later steps, whatever
# `git-access` says; the closing check holds it to that.
#
# Outputs: the job's GIT_CONFIG_COUNT and GIT_CONFIG_PARAMETERS as this step
# found them, `unset` when absent (the latter by presence only: its value may
# carry a credential).
#
# `credentials`: what check-git-config-untouched.sh --scan finds already
# there (a token file, a GitHub access token in Nix's configuration, a
# github.com netrc entry), on one line; empty when nothing.
#
# Environment: GITHUB_OUTPUT.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

: "${GITHUB_OUTPUT:?GitHub Actions did not set GITHUB_OUTPUT}"
{
  printf 'git-config-count=%s\n' "${GIT_CONFIG_COUNT-unset}"
  if [[ -n ${GIT_CONFIG_PARAMETERS+set} ]]; then
    printf 'git-config-parameters=set\n'
  else
    printf 'git-config-parameters=unset\n'
  fi
  found="$(bash "$HERE/check-git-config-untouched.sh" --scan)"
  printf 'credentials=%s\n' "${found//$'\n'/; }"
} >>"$GITHUB_OUTPUT"
