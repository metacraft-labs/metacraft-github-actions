#!/usr/bin/env bash
#
# run-step.sh -- refresh-build-auth's command step: run the caller's `run`
# with the token the mint step minted, and nothing else of the action's.
#
# action.yml runs it as a step of its own, after the mint step has exited and
# before the revoke step. Its environment is the job's plus four variables
# the step sets:
#
#   MCL_STEP_TOKEN           the token (the mint step's output)
#   MCL_STEP_OWNER           the owner it was minted for
#   MCL_STEP_COMMAND         the caller's command
#   MCL_STEP_CARRIED_TOKENS  Nix's access tokens for other hosts, as
#                            `host=token` pairs (nix-access-tokens.cjs)
#
# The App private key is in no process this command descends from or runs
# beside: only the mint step's environment held it, and that step has ended
# (scoped-token.cjs, "WHY THREE STEPS"). The script refuses to run the
# command if the runner handed this step any action input as INPUT_*, which a
# composite action's steps never receive.
#
# The command gets the token in its environment only: GH_TOKEN, a Git
# credential helper for https://github.com that comes after (and clears) every
# helper configured before it, and an `access-tokens` line appended to
# NIX_CONFIG that keeps every other host's entry. Nothing is written to a file,
# GITHUB_ENV, a netrc, or a Git or Nix configuration file.
#
# Contract suite: ./scoped-token-test.cjs.
set -euo pipefail

input_vars() { # names of INPUT_* variables in this process's environment
  local kv
  if [ -r "/proc/$$/environ" ]; then
    while IFS= read -r -d '' kv; do
      case "$kv" in INPUT_*) printf '%s\n' "${kv%%=*}" ;; esac
    done <"/proc/$$/environ"
  else
    env | sed -n 's/^\(INPUT_[^=]*\)=.*/\1/p'
  fi
}
leaked="$(input_vars)"
if [ -n "$leaked" ]; then
  echo "::error::refresh-build-auth: this step received action inputs in its environment ($(printf '%s' "$leaked" | tr '\n' ' ')); not running the command" >&2
  exit 1
fi

token="${MCL_STEP_TOKEN:-}"
owner="${MCL_STEP_OWNER:-metacraft-labs}"
command="${MCL_STEP_COMMAND:-}"
carried_input="${MCL_STEP_CARRIED_TOKENS:-}"
unset MCL_STEP_TOKEN MCL_STEP_OWNER MCL_STEP_COMMAND MCL_STEP_CARRIED_TOKENS
if [ -z "$token" ]; then
  echo "::error::refresh-build-auth: the mint step handed out no token; not running the command" >&2
  exit 1
fi
if [ -z "${command//[[:space:]]/}" ]; then
  echo "::error::refresh-build-auth: run is empty" >&2
  exit 1
fi

# Nix: a later `access-tokens` assignment replaces the whole map, so every
# other host's entry is carried over. The previous step read them from Nix's
# JSON configuration (nix-access-tokens.cjs) and masked them; they arrive as
# `host=token` pairs. Anything else is refused rather than written into
# NIX_CONFIG.
carried=()
read -r -a pairs <<<"$carried_input"
for pair in ${pairs[@]+"${pairs[@]}"}; do
  case "$pair" in
  github.com=* | github.com/*=*)
    echo "::error::refresh-build-auth: a carried Nix access token names github.com" >&2
    exit 1
    ;;
  *?=?*) carried+=("$pair") ;;
  *)
    echo "::error::refresh-build-auth: a carried Nix access token is not host=token" >&2
    exit 1
    ;;
  esac
done

# Git and GH_TOKEN, as every step-scoped token gets them. The URL base is
# github.com here, whatever the job's environment says.
unset STEP_GITHUB_TOKEN_URL_BASE
# shellcheck disable=SC2034 # read by step-token-env.sh
STEP_GITHUB_TOKEN="$token"
# shellcheck source=refresh-build-auth/step-token-env.sh
. "$(dirname "${BASH_SOURCE[0]}")/step-token-env.sh"
unset STEP_GITHUB_TOKEN
# step-token-env.sh appended `access-tokens = github.com=<token>`; replace
# that line with one that also keeps the other hosts and names the owner.
NIX_CONFIG="${NIX_CONFIG%"access-tokens = github.com=${token}"$'\n'}"
NIX_CONFIG+="access-tokens = ${carried[*]+"${carried[*]} "}github.com=${token} github.com/${owner}=${token}"$'\n'
export NIX_CONFIG

exec bash --noprofile --norc -eo pipefail -c "$command"
