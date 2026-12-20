# shellcheck shell=bash
#
# step-token-env.sh -- source it at the top of ONE step's `run:` to give that
# step's processes a GitHub token, and nothing after the step.
#
#   env:
#     STEP_GITHUB_TOKEN: ${{ steps.<mint>.outputs.token }}
#   run: |
#     . "<path>/refresh-build-auth/step-token-env.sh"
#     nix build ... ; git fetch ...
#
# It exports, into this shell only (and so to its children):
#
#   GH_TOKEN               the token, for gh and the API clients.
#   GIT_CONFIG_*           appended: `credential.helper=` (no helper collected
#                          before it answers), then a helper for
#                          https://github.com that reads the token from
#                          MCL_STEP_GITHUB_TOKEN when Git asks.
#   NIX_CONFIG             appended: `access-tokens = github.com=<token>`.
#
# Nothing is written to a file, to GITHUB_ENV, to a netrc, or to a Git or Nix
# configuration file, so the next step finds none of it. This is the
# environment refresh-build-auth's `run:` gives its command
# (scoped-token.cjs, stepEnvironment), for steps that already hold a token
# minted for the repositories they read. The token's scope is the mint's:
# mint it with `repositories:`.
#
# STEP_GITHUB_TOKEN_URL_BASE is a TEST knob: the URL the Git helper answers
# for, https://github.com by default, and otherwise only a loopback
# http://127.0.0.1:<port> or http://localhost:<port>, so it cannot point the
# token at another host.
#
# Contract suite: ./step-token-env-test.sh.

if [ -z "${STEP_GITHUB_TOKEN:-}" ]; then
  STEP_GITHUB_TOKEN="${GH_TOKEN:-}"
fi
if [ -z "${STEP_GITHUB_TOKEN:-}" ]; then
  echo "step-token-env: no token (STEP_GITHUB_TOKEN or GH_TOKEN); this step runs anonymously" >&2
else
  case "$STEP_GITHUB_TOKEN" in
  *[[:space:]]*)
    echo "::error::step-token-env: the token contains whitespace" >&2
    return 1 2>/dev/null || exit 1
    ;;
  esac
  _step_token_base="${STEP_GITHUB_TOKEN_URL_BASE:-https://github.com}"
  case "$_step_token_base" in
  https://github.com | http://127.0.0.1:[0-9]* | http://localhost:[0-9]*) ;;
  *)
    echo "::error::step-token-env: STEP_GITHUB_TOKEN_URL_BASE may only be https://github.com or a loopback test server" >&2
    return 1 2>/dev/null || exit 1
    ;;
  esac
  export GH_TOKEN="$STEP_GITHUB_TOKEN"
  export MCL_STEP_GITHUB_TOKEN="$STEP_GITHUB_TOKEN"
  _step_token_n="${GIT_CONFIG_COUNT:-0}"
  case "$_step_token_n" in
  '' | *[!0-9]*) _step_token_n=0 ;;
  esac
  # shellcheck disable=SC2016 # expanded by the helper's shell, not here
  _step_token_helper='!f() { test "$1" = get || exit 0; echo username=x-access-token; echo "password=$MCL_STEP_GITHUB_TOKEN"; }; f'
  export "GIT_CONFIG_KEY_${_step_token_n}=credential.helper" "GIT_CONFIG_VALUE_${_step_token_n}="
  _step_token_n=$((_step_token_n + 1))
  export "GIT_CONFIG_KEY_${_step_token_n}=credential.${_step_token_base}.helper" \
    "GIT_CONFIG_VALUE_${_step_token_n}=${_step_token_helper}"
  _step_token_n=$((_step_token_n + 1))
  export "GIT_CONFIG_KEY_${_step_token_n}=credential.${_step_token_base}.username" \
    "GIT_CONFIG_VALUE_${_step_token_n}=x-access-token"
  _step_token_n=$((_step_token_n + 1))
  export GIT_CONFIG_COUNT="$_step_token_n"
  export GIT_TERMINAL_PROMPT=0
  if [ -n "${NIX_CONFIG:-}" ]; then
    NIX_CONFIG="${NIX_CONFIG%$'\n'}"$'\n'
  fi
  export NIX_CONFIG="${NIX_CONFIG:-}access-tokens = github.com=${STEP_GITHUB_TOKEN}"$'\n'
  unset _step_token_n _step_token_helper _step_token_base
fi
