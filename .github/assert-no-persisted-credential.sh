#!/usr/bin/env bash
#
# assert-no-persisted-credential.sh — fail if the checkout this runs inside
# carries a credential in its local git configuration.
#
# WHY THIS EXISTS
# ---------------
# `actions/checkout` defaults to `persist-credentials: true` and writes
#
#     http.https://github.com/.extraheader = AUTHORIZATION: basic <workflow token>
#
# into the checkout's LOCAL `.git/config`. That is a catch-all: git matches
# `http.<url>.*` by scheme + host + port + slash-delimited path prefix, and
# `https://github.com/` is a prefix of every github.com URL. So any `git`
# command a job runs with its cwd inside the checkout presents the workflow
# token to every github.com URL it touches — including third-party ones — and
# on a runner that reuses workspaces the file outlives the job that minted it.
#
# The jobs in `test.yml` set `persist-credentials: false` because they perform
# no git operation after the checkout. This script is the executable form of
# that claim: it asserts the credential is actually absent rather than trusting
# the input to keep meaning what it means today.
#
# WHAT IT DOES NOT DO
# -------------------
# It never prints a credential. Every check reports only whether a key is set
# and, for URL rewrites, only the configuration KEY — which is why the
# `x-access-token` test below matches on the key name (`git config --name-only`)
# and never reads a value.
#
# MINTED TOKENS
# -------------
# A job that mints an App installation token runs this after the token's last
# use, with each token in an environment variable named ASSERT_TOKEN* (the
# app-token check, assert-app-token-read-only.cjs, requires it). The script
# then also searches, for each token's exact value, every place a later step,
# a later job on a reused runner, or another process could read it from:
# git's global, XDG and system configuration, ~/.git-credentials, ~/.netrc,
# the gh CLI's hosts file and every nix.conf Nix reads. The value reaches grep
# through a pipe, never argv, and is never printed. An empty ASSERT_TOKEN* (a
# mint step that did not run) is skipped.
#
# Two places a script a step ran could have put it, which the static check of
# the workflow (assert-app-token-read-only.cjs) cannot see:
#
# - The environment. A `GITHUB_ENV` export by a script makes the token an
#   environment variable of every later step, under any name. This step runs
#   later, so its own environment shows it: every variable other than
#   ASSERT_TOKEN* is compared with each token (by value, in Bash, never
#   printed). On Linux the records are read from /proc/<pid>/environ, so a
#   name Bash cannot hold (`A-B`) is compared too.
# - RUNNER_TEMP, where a script keeps its temporary files. The files under it
#   are searched for each token, bounded: at most ASSERT_MAX_TEMP_FILES
#   (20000) files of under 4 MiB each, at most 8 directories deep. A search
#   that reaches the bound says so.
#
# Run: bash .github/assert-no-persisted-credential.sh [DIR...]
# DIR defaults to the current directory; each must be a git checkout.
set -uo pipefail

FAIL=0
ok() { echo "ok   $1"; }
bad() {
  FAIL=1
  echo "FAIL $1"
  [[ -n ${2:-} ]] && echo "     $2"
}

[[ $# -gt 0 ]] || set -- .
for dir in "$@"; do
  if ! git -C "$dir" rev-parse --git-dir >/dev/null 2>&1; then
    echo "assert-no-persisted-credential: $dir is not a git repository; nothing to assert" >&2
    exit 2
  fi
done

check_checkout() {
  local dir=$1 n key
  # 1. The `actions/checkout` header itself. `--get-all` exits 1 when the key is
  #    unset, which is the passing case; count the lines rather than reading any.
  n="$({ git -C "$dir" config --local --get-all 'http.https://github.com/.extraheader' 2>/dev/null || true; } | grep -c . || true)"
  if [[ $n -eq 0 ]]; then
    ok "no http.https://github.com/.extraheader in $dir/.git/config"
  else
    bad "the checkout persisted a catch-all Authorization header" \
      "$n value(s) set for http.https://github.com/.extraheader; set persist-credentials: false"
  fi

  # 2. The same shape written under any other URL prefix — a narrower scope is
  #    still a persisted credential, so report it, and report only the key.
  while IFS= read -r key; do
    [[ -z $key ]] && continue
    bad "a persisted extraheader is configured" "key: $key"
  done < <({ git -C "$dir" config --local --name-only --get-regexp '^http\..*\.extraheader$' 2>/dev/null || true; })

  # 3. A credential-bearing URL rewrite, the other way the same thing gets stored.
  while IFS= read -r key; do
    [[ -z $key ]] && continue
    case "$key" in
    *x-access-token*) bad "a credential-bearing url rewrite is configured" "key: ${key//x-access-token*@/x-access-token:***@}" ;;
    esac
  done < <({ git -C "$dir" config --local --name-only --get-regexp '^url\..*\.insteadof$' 2>/dev/null || true; })
}

for dir in "$@"; do
  check_checkout "$dir"
done

# 4. Each minted token's value, in every credential store outside the checkout.
credential_stores() {
  local xdg="${XDG_CONFIG_HOME:-$HOME/.config}" d
  printf '%s\n' "$HOME/.gitconfig" "$xdg/git/config" "$HOME/.git-credentials" \
    "$xdg/git/credentials" "$HOME/.netrc" "$HOME/_netrc" "$xdg/gh/hosts.yml" \
    "$xdg/nix/nix.conf" "$HOME/.config/nix/nix.conf" "/etc/nix/nix.conf" \
    "/etc/nix/nix.custom.conf" "/etc/gitconfig"
  [[ -z ${NIX_CONF_DIR:-} ]] || printf '%s\n' "$NIX_CONF_DIR/nix.conf"
  for d in ${XDG_CONFIG_DIRS:-}; do printf '%s\n' "$d/nix/nix.conf"; done
  # --show-origin separates the origin from the entry with a tab; the path
  # itself may hold spaces (C:/Program Files/Git/etc/gitconfig).
  git config --system --list --show-origin 2>/dev/null | cut -f1 | sed -n 's/^file://p' | sort -u
  for dir in "$@"; do
    printf '%s\n' "$(git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null)/config"
  done
}

holds_value() { # holds_value FILE: the value arrives on stdin, never in argv
  grep -qF -f /dev/stdin -- "$1" 2>/dev/null
}

MAX_TEMP_FILES="${ASSERT_MAX_TEMP_FILES:-20000}"

# NAME=VALUE records of this script's environment, NUL-separated.
environment_records() {
  if [[ -r /proc/$$/environ ]]; then
    cat "/proc/$$/environ"
  else
    local n
    while IFS= read -r n; do printf '%s=%s\0' "$n" "${!n}"; done < <(compgen -e)
  fi
}

# Names of environment variables, other than ASSERT_TOKEN*, whose value
# contains $1. The value is compared in Bash and never printed.
env_holding() {
  local kv name
  while IFS= read -r -d '' kv; do
    name="${kv%%=*}"
    [[ $name == ASSERT_TOKEN* ]] && continue
    [[ ${kv#*=} == *"$1"* ]] && printf '%s\n' "$name"
  done < <(environment_records)
}

# Files under RUNNER_TEMP that contain the token read from stdin, bounded.
# Each grep batch gets the token through a here-string, never argv.
temp_holding() {
  local value f n=0
  local files=()
  IFS= read -r value
  [[ -n ${RUNNER_TEMP:-} && -d $RUNNER_TEMP ]] || return 0
  while IFS= read -r -d '' f; do
    n=$((n + 1))
    if [[ $n -gt $MAX_TEMP_FILES ]]; then
      echo "note: RUNNER_TEMP holds more than $MAX_TEMP_FILES files; only the first $MAX_TEMP_FILES were searched" >&2
      break
    fi
    files+=("$f")
    if [[ ${#files[@]} -ge 500 ]]; then
      grep -lF -f /dev/stdin -- "${files[@]}" 2>/dev/null <<<"$value" || true
      files=()
    fi
  done < <(find "$RUNNER_TEMP" -maxdepth 8 -type f -size -4096k -print0 2>/dev/null)
  if [[ ${#files[@]} -gt 0 ]]; then
    grep -lF -f /dev/stdin -- "${files[@]}" 2>/dev/null <<<"$value" || true
  fi
}

checked=0
while IFS= read -r name; do
  [[ $name == ASSERT_TOKEN* ]] || continue
  value="${!name}"
  [[ -n $value ]] || {
    echo "skip $name is empty (its mint step did not run)"
    continue
  }
  checked=$((checked + 1))
  found=0
  while IFS= read -r file; do
    [[ -n $file && -r $file ]] || continue
    if printf '%s\n' "$value" | holds_value "$file"; then
      found=1
      bad "the token in $name is stored in $file" "remove it from $file and pass the token through one step's env instead"
    fi
  done < <(credential_stores "$@" | sort -u)
  [[ $found -ne 0 ]] || ok "the token in $name is in no git configuration, credential file or nix.conf"
  held=0
  while IFS= read -r other; do
    [[ -n $other ]] || continue
    held=1
    bad "the token in $name is in the environment variable $other" "a step exported it (GITHUB_ENV?); pass the token through one step's env instead"
  done < <(env_holding "$value")
  [[ $held -ne 0 ]] || ok "the token in $name is in no other environment variable"
  held=0
  while IFS= read -r file; do
    [[ -n $file ]] || continue
    held=1
    bad "the token in $name is stored in $file" "a step wrote it under RUNNER_TEMP; pass the token through one step's env instead"
  done < <(printf '%s\n' "$value" | temp_holding)
  [[ $held -ne 0 ]] || ok "the token in $name is in no file under RUNNER_TEMP"
done < <(compgen -e)
[[ $checked -gt 0 ]] || echo "note: no ASSERT_TOKEN* variable was set; only the checkout configuration was checked"

if [[ $FAIL -eq 0 ]]; then
  echo "assert-no-persisted-credential: no stored credential found."
else
  echo "assert-no-persisted-credential: STORED CREDENTIAL PRESENT." >&2
fi
exit "$FAIL"
