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
#   printed). `env -0` lists them, so a name Bash cannot hold (`A-B`), an
#   exported function and a value that is not valid UTF-8 are compared too.
# - RUNNER_TEMP, where a script keeps its temporary files. The files under it
#   are searched for each token, bounded: at most ASSERT_MAX_TEMP_FILES
#   (20000) files of under 4 MiB each, at most 8 directories deep. A search
#   that reaches the bound says so.
#
#   One form is accepted there, because a job with a minted token cannot be
#   without it: a step's `token` output, and the mint action's `token` state
#   (which its post step revokes the token with). The runner hands a step a
#   file for each, RUNNER_TEMP/_runner_file_commands/set_output_<guid> and
#   save_state_<guid>, and may leave them until it empties RUNNER_TEMP at the
#   end of the job and before the next one. In a file directly in that
#   directory with exactly such a name, the token may be the whole value of a
#   record named `token`, in the form @actions/core writes:
#
#       token<<ghadelimiter_<guid>
#       <the token>
#       ghadelimiter_<guid>
#
#   The token anywhere else in such a file (another name, `token=...`, part of
#   a longer value), or in any other file (set_env_*, add_path_*,
#   step_summary_* included), fails.
#
# Run: bash .github/assert-no-persisted-credential.sh [DIR...]
# DIR defaults to the current directory; each must be a git checkout.
# No trace: it would print the values this script compares.
set +x
set -uo pipefail

# This script's environment, one NAME=VALUE record per entry, read before the
# script assigns any variable that could take the place of an exported one.
# The last record is there only if `env -0` listed all of them.
ASSERT_ENVIRONMENT=()
while IFS= read -r -d '' ASSERT_RECORD; do
  ASSERT_ENVIRONMENT+=("$ASSERT_RECORD")
done < <(command env -0 && printf 'end of the environment\0')
unset ASSERT_RECORD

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

environment_was_read() { # every record is there, as the closing one shows
  local count=${#ASSERT_ENVIRONMENT[@]}
  [[ $count -gt 1 && ${ASSERT_ENVIRONMENT[$((count - 1))]} == "end of the environment" ]]
}

# Names of environment variables, other than ASSERT_TOKEN*, whose value
# contains $1. The value is compared in Bash and never printed.
env_holding() {
  local LC_ALL=C kv name
  for kv in "${ASSERT_ENVIRONMENT[@]}"; do
    name="${kv%%=*}"
    [[ $name == ASSERT_TOKEN* ]] && continue
    [[ ${kv#*=} == *"$1"* ]] && printf '%s\n' "$name"
  done
}

# Files under RUNNER_TEMP that contain the token read from stdin, bounded,
# each name ended by a NUL.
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
      grep -lF --null -f /dev/stdin -- "${files[@]}" 2>/dev/null <<<"$value" || true
      files=()
    fi
  done < <(find "$RUNNER_TEMP" -maxdepth 8 -type f -size -4096k -print0 2>/dev/null)
  if [[ ${#files[@]} -gt 0 ]]; then
    grep -lF --null -f /dev/stdin -- "${files[@]}" 2>/dev/null <<<"$value" || true
  fi
}

GUID_RE='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
COMMAND_FILE_RE="^(set_output|save_state)_${GUID_RE}\$"
RECORD_RE="^([^<=]+)<<(ghadelimiter_${GUID_RE})\$"

# is_token_record_only FILE: FILE is the runner's own file for a step's outputs
# or state, and the token read from stdin is in it only as the whole value of
# records named `token` (the header says why that is accepted). Compared in
# Bash, so the value is in no argv.
is_token_record_only() {
  local file=$1 dir="${RUNNER_TEMP%/}/_runner_file_commands/"
  local value line name="" delimiter="" lines=0 holds=0 seen=0
  IFS= read -r value
  [[ $file == "$dir"* && ${file#"$dir"} =~ $COMMAND_FILE_RE ]] || return 1
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%$'\r'}"
    if [[ -z $delimiter ]]; then
      [[ $line != *"$value"* ]] || return 1
      if [[ $line =~ $RECORD_RE ]]; then
        name="${BASH_REMATCH[1]}"
        delimiter="${BASH_REMATCH[2]}"
        lines=0
        holds=0
      elif [[ $line == *"<<"* ]]; then
        return 1 # a record in another form, which could hold one like ours
      fi
    elif [[ $line == "$delimiter" ]]; then
      [[ $holds -eq 0 || $lines -eq 1 ]] || return 1
      [[ $holds -eq 0 ]] || seen=1
      delimiter=""
    else
      lines=$((lines + 1))
      if [[ $line == *"$value"* ]]; then
        [[ $name == token && $line == "$value" ]] || return 1
        holds=1
      fi
    fi
  done <"$file"
  [[ -z $delimiter && $seen -eq 1 ]]
}

checked=0
for name in "${!ASSERT_TOKEN@}"; do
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
  if ! environment_was_read; then
    held=1
    bad "the environment could not be searched for $name" "env -0 did not list it; put an env that has -0 on PATH"
  fi
  while IFS= read -r other; do
    [[ -n $other ]] || continue
    held=1
    bad "the token in $name is in the environment variable $other" "a step exported it (GITHUB_ENV?); pass the token through one step's env instead"
  done < <(env_holding "$value")
  [[ $held -ne 0 ]] || ok "the token in $name is in no other environment variable"
  held=0
  other=""
  while IFS= read -r -d '' file; do
    [[ -n $file ]] || continue
    if printf '%s\n' "$value" | is_token_record_only "$file"; then
      echo "note: the token in $name is a step's \`token\` output or state in $file"
      other="other "
      continue
    fi
    held=1
    bad "the token in $name is stored in $file" "a step wrote it under RUNNER_TEMP; pass the token through one step's env instead"
  done < <(printf '%s\n' "$value" | temp_holding)
  [[ $held -ne 0 ]] || ok "the token in $name is in no ${other}file under RUNNER_TEMP"
done
[[ $checked -gt 0 ]] || echo "note: no ASSERT_TOKEN* variable was set; only the checkout configuration was checked"

if [[ $FAIL -eq 0 ]]; then
  echo "assert-no-persisted-credential: no stored credential found."
else
  echo "assert-no-persisted-credential: STORED CREDENTIAL PRESENT." >&2
fi
exit "$FAIL"
