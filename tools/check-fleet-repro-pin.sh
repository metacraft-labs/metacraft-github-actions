#!/usr/bin/env bash
# Check that every fleet host runs the pinned Reprobuild: the `rev` in
# pins/reprobuild.json on this repository's `dev` (or --pin-ref / --pin-file).
#
# usage: tools/check-fleet-repro-pin.sh [options] [host ...]
#
#   host ...               POSIX hosts, probed over ssh (BatchMode, no
#                          connection sharing)
#   --local                also probe the host this script runs on, in a
#                          login shell started with a clean environment
#   --windows-host HOST    a Windows host (repeatable); see below
#   --pin-file PATH        read the pin from PATH instead of fetching it
#   --pin-ref REF          fetch the pin from this branch (default: dev)
#   --timeout SECONDS      bound on each host probe (default: 60)
#   --eval-timeout SECONDS bound on each `nix eval` (default: 600; the first
#                          evaluation of a rev fetches its source)
#   --json                 print a JSON array instead of one line per host
#   -h, --help             this text
#
# It compares commits, not version strings: several pins report the same
# `repro --version`. On each POSIX host it compares two store paths:
#
#   resolved  readlink -f "$(command -v repro)", in a bash login shell
#   expected  nix eval --raw "<flakeRef>#packages.<system>.<attrs.repro>.outPath"
#             plus /bin/repro, evaluated here once per system (evaluation
#             builds nothing, so darwin systems evaluate from Linux)
#
# where flakeRef is github:<owner>/<repo>/<rev>?narHash=<narHash>, as
# pins/default.nix builds it. devops-modules builds the fleet's repro with
# `builtins.getFlake` of that same reference, so a host on the pin resolves to
# exactly that path. The Nix package's bin/repro is a wrapper script around
# bin/.repro-wrapped, so readlink -f stops at it (a profile symlink resolves to
# it) and the comparison is with <out>/bin/repro, not with anything inside it.
# `repro --version` is recorded beside each result and proves nothing.
#
# Output, one line per host:  host system status resolved expected version
# (`-` for an empty field; the last column may contain spaces). Another
# `repro` later on the host's PATH that resolves elsewhere is reported as a
# `# host: also on PATH, not used` line on stderr, and in the JSON as
# `shadowed`; it does not change the status.
#
#   ok             the resolved path is the pinned package's bin/repro
#   mismatch       repro resolves to some other path
#   no-repro       repro is not on the login shell's PATH
#   unreachable    ssh failed, timed out, or the probe printed nothing
#   eval-failed    the expected path could not be evaluated for that system
#                  (or the host's uname maps to no Nix system)
#
# Windows hosts have no Nix, so there is no store path to compare. For a
# --windows-host the check reads `reprobuild.rev` of
# %USERPROFILE%\dotfiles\config\windows-pins.json over ssh with PowerShell;
# that rev must equal the pin's. Its statuses are windows-pins-ok,
# windows-pins-mismatch, and skipped-windows when the file cannot be read.
# This checks the recorded Windows pin, not the installed bundle.
#
# Exit status, in this order of precedence:
#   2  usage error
#   1  some host drifted: mismatch, no-repro or windows-pins-mismatch
#   4  the pin could not be read, or some expected path could not be evaluated
#   3  some host was unreachable, and every reachable host was ok
#   0  every host is ok (skipped-windows does not count against this)
#
# The script has no CI mode: it runs where ssh reaches the hosts. The CI side
# of the same check is setup-dev-env's `repro-commit` output, which must equal
# the pin's `rev` with `repro-origin` = `pin`
# (setup-dev-env/report-installed-repro.sh).
#
# Needs bash, jq and nix here; gh or curl when the pin is fetched. On a remote
# host: bash and ssh access only. Read-only everywhere.
set -uo pipefail

PIN_REPO=metacraft-labs/metacraft-github-actions
PIN_PATH=pins/reprobuild.json

usage() {
  sed -n '2,/^set -uo pipefail$/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'
}
die_usage() {
  printf 'error: %s\n' "$*" >&2
  echo "usage: tools/check-fleet-repro-pin.sh [--local] [--windows-host HOST] [--pin-file PATH | --pin-ref REF] [--timeout S] [--json] [host ...]" >&2
  exit 2
}
die_pin() {
  printf 'error: %s\n' "$*" >&2
  exit 4
}

pin_file=
pin_ref=
local_host=false
json=false
probe_timeout=60
eval_timeout=600
hosts=()
windows_hosts=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --pin-file)
      [ "$#" -ge 2 ] || die_usage "--pin-file needs a path"
      pin_file=$2
      shift 2
      ;;
    --pin-ref)
      [ "$#" -ge 2 ] || die_usage "--pin-ref needs a branch"
      pin_ref=$2
      shift 2
      ;;
    --windows-host)
      [ "$#" -ge 2 ] || die_usage "--windows-host needs a host"
      windows_hosts+=("$2")
      shift 2
      ;;
    --timeout)
      [ "$#" -ge 2 ] || die_usage "--timeout needs a number of seconds"
      [[ $2 =~ ^[1-9][0-9]*$ ]] || die_usage "--timeout must be a positive integer"
      probe_timeout=$2
      shift 2
      ;;
    --eval-timeout)
      [ "$#" -ge 2 ] || die_usage "--eval-timeout needs a number of seconds"
      [[ $2 =~ ^[1-9][0-9]*$ ]] || die_usage "--eval-timeout must be a positive integer"
      eval_timeout=$2
      shift 2
      ;;
    --local)
      local_host=true
      shift
      ;;
    --json)
      json=true
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    --)
      shift
      hosts+=("$@")
      break
      ;;
    -*) die_usage "unknown option: $1" ;;
    *)
      hosts+=("$1")
      shift
      ;;
  esac
done
[ -z "$pin_file" ] || [ -z "$pin_ref" ] || die_usage "--pin-file and --pin-ref are exclusive"
[ "$local_host" = true ] || [ "${#hosts[@]}" -gt 0 ] || [ "${#windows_hosts[@]}" -gt 0 ] \
  || die_usage "name at least one host, or --local"
for h in "${hosts[@]}" "${windows_hosts[@]}"; do
  case "$h" in
    "" | -* | *[[:space:]]*) die_usage "invalid host: '$h'" ;;
  esac
done
command -v jq > /dev/null || die_usage "jq is required"

# --- The pin ---------------------------------------------------------------

if [ -n "$pin_file" ]; then
  pin_json=$(cat -- "$pin_file") || die_pin "cannot read $pin_file"
  pin_source=$pin_file
else
  ref=${pin_ref:-dev}
  case "$ref" in
    "" | -* | *[!A-Za-z0-9._/-]*) die_usage "invalid --pin-ref: '$ref'" ;;
  esac
  pin_json=
  # The contents API through gh is uncached; raw.githubusercontent.com can
  # serve a copy up to minutes old right after a bump. The repository is
  # public, so the fallback needs no token.
  if command -v gh > /dev/null; then
    pin_json=$(gh api -H 'Accept: application/vnd.github.raw' \
      "repos/$PIN_REPO/contents/$PIN_PATH?ref=$ref" 2> /dev/null) || pin_json=
    pin_source="gh api $PIN_REPO@$ref"
  fi
  if [ -z "$pin_json" ]; then
    command -v curl > /dev/null || die_pin "neither gh nor curl can fetch the pin; pass --pin-file"
    pin_json=$(curl -fsSL --max-time 30 \
      "https://raw.githubusercontent.com/$PIN_REPO/$ref/$PIN_PATH") \
      || die_pin "cannot fetch $PIN_PATH from $PIN_REPO@$ref"
    pin_source="raw.githubusercontent.com $PIN_REPO@$ref"
  fi
fi

pin_field() { jq -er "$1" <<< "$pin_json" 2> /dev/null; }
[ "$(pin_field .schema)" = 1 ] || die_pin "$pin_source: not a schema-1 pin"
[ "$(pin_field .tool)" = reprobuild ] || die_pin "$pin_source: not the reprobuild pin"
# Not `.flake // true`: jq's `//` replaces false as well as null.
[ "$(pin_field 'if has("flake") then .flake else true end')" = true ] \
  || die_pin "$pin_source: the pin is not a flake"
pin_rev=$(pin_field .rev) || die_pin "$pin_source: no rev"
[[ $pin_rev =~ ^[0-9a-f]{40}$ ]] || die_pin "$pin_source: rev is not a full commit SHA"
pin_owner=$(pin_field .owner) || die_pin "$pin_source: no owner"
[[ $pin_owner =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || die_pin "$pin_source: bad owner"
pin_repo=$(pin_field .repo) || die_pin "$pin_source: no repo"
[[ $pin_repo =~ ^[A-Za-z0-9._-]+$ ]] || die_pin "$pin_source: bad repo"
pin_nar=$(pin_field .narHash) || die_pin "$pin_source: no narHash"
[[ $pin_nar =~ ^sha256-[A-Za-z0-9+/]{43}=$ ]] || die_pin "$pin_source: bad narHash"
pin_attr=$(pin_field '.attrs.repro // "default"') || die_pin "$pin_source: bad attrs.repro"
[[ $pin_attr =~ ^[A-Za-z0-9_-]+$ ]] || die_pin "$pin_source: bad attrs.repro '$pin_attr'"
pin_version=$(pin_field '.version // "-"') || pin_version=-
# Every field above is checked against pins/pin.schema.json's patterns. The pin
# is data: nothing from it reaches a shell, only nix's flake reference.
flake_ref="github:$pin_owner/$pin_repo/$pin_rev?narHash=$pin_nar"
printf '# pin %s (%s) from %s\n# flakeRef %s\n' \
  "$pin_rev" "$pin_version" "$pin_source" "$flake_ref" >&2

# --- Expected paths, one evaluation per system ------------------------------

eval_systems=()
eval_results=()
expected=
eval_log=$(mktemp) || die_pin "mktemp failed"
trap 'rm -f -- "$eval_log"' EXIT
evaluate_expected() {
  # Sets `expected` to <out>/bin/repro for system $1, or fails. Called without
  # a subshell, so the cache survives.
  local system=$1 i out
  for i in "${!eval_systems[@]}"; do
    if [ "${eval_systems[$i]}" = "$system" ]; then
      expected=${eval_results[$i]}
      [ -n "$expected" ]
      return
    fi
  done
  # min-free 0: on a host below min-free, evaluating would otherwise start an
  # auto-GC, or wait behind another one for the big GC lock, until the eval
  # timeout. Fetching one source tree is small. A daemon ignores the setting
  # from an untrusted user, with a warning.
  out=$(bounded "$eval_timeout" nix --extra-experimental-features 'nix-command flakes' \
    --option min-free 0 eval --raw \
    "$flake_ref#packages.$system.$pin_attr.outPath" 2> "$eval_log") || out=
  case "$out" in
    /?*) out="$out/bin/repro" ;;
    *)
      out=
      printf '# nix eval for %s failed: %s\n' "$system" \
        "$(grep -v '^warning:' "$eval_log" | tail -n 1)" >&2
      ;;
  esac
  eval_systems+=("$system")
  eval_results+=("$out")
  expected=$out
  [ -n "$expected" ]
}

nix_system() {
  local kernel=$1 machine=$2 arch os
  case "$machine" in
    x86_64 | amd64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) return 1 ;;
  esac
  case "$kernel" in
    Linux) os=linux ;;
    Darwin) os=darwin ;;
    *) return 1 ;;
  esac
  printf '%s-%s\n' "$arch" "$os"
}

# --- Probing ---------------------------------------------------------------

# Runs in a bash login shell on the host (bash 3.2 suffices). It only reads.
# Each answer carries a marker made fresh for this run, so neither a chatty
# login profile nor one that echoes a fixed marker can be mistaken for it.
marker=__fleet_check_$(od -An -N8 -tx1 /dev/urandom 2> /dev/null | tr -dc 0-9a-f)_${RANDOM}${RANDOM}__
# shellcheck disable=SC2016 # expanded on the host, not here
PROBE="m=$marker"'
printf "%s kernel %s\n" "$m" "$(uname -s)"
printf "%s machine %s\n" "$m" "$(uname -m)"
p=$(command -v repro 2>/dev/null)
case "$p" in /*) ;; *) p=$(type -P repro 2>/dev/null) ;; esac
if [ -z "$p" ]; then
  printf "%s repro -\n" "$m"
else
  r=$(readlink -f "$p" 2>/dev/null) || r=
  [ -n "$r" ] || r=$(realpath "$p" 2>/dev/null) || r=
  printf "%s command %s\n" "$m" "$p"
  printf "%s resolved %s\n" "$m" "${r:-?}"
  printf "%s version %s\n" "$m" "$("$p" --version </dev/null 2>/dev/null | head -n 1)"
  # Other repro on PATH that resolve elsewhere: informational only.
  type -aP repro 2>/dev/null | while IFS= read -r o; do
    s=$(readlink -f "$o" 2>/dev/null) || s=
    [ -n "$s" ] || s=$(realpath "$o" 2>/dev/null) || s=
    [ "${s:-?}" = "${r:-?}" ] || printf "%s shadowed %s\t%s\n" "$m" "$o" "${s:-?}"
  done
fi
printf "%s done\n" "$m"
'

SSH_OPTS=(-o ControlMaster=no -o ControlPath=none -o BatchMode=yes -o ConnectTimeout=10)
bounded() {
  # bounded <seconds> <command...>
  local seconds=$1
  shift
  if command -v timeout > /dev/null; then
    timeout "$seconds" "$@"
  else
    "$@"
  fi
}

results=()
shadowed=
add_result() {
  # host system status resolved expected version-or-note; `shadowed` holds
  # "path<TAB>resolved" lines for the host just probed.
  results+=("$(jq -cn --arg host "$1" --arg system "$2" --arg status "$3" \
    --arg resolved "$4" --arg expected "$5" --arg version "$6" --arg shadowed "$shadowed" \
    '{host: $host, system: $system, status: $status, resolved: $resolved,
      expected: $expected, version: $version,
      shadowed: [$shadowed | splits("\n") | select(. != "") | split("\t")
        | {path: .[0], resolved: (.[1] // "?")}]}')")
  shadowed=
}

check_posix() {
  local host=$1 output kernel='' machine='' repro='' resolved='' version='' done='' system key value line
  shadowed=
  if [ "$host" = "@local" ]; then
    host=$(uname -n)
    # A fresh login environment, as ssh gives a remote host: the caller's
    # PATH (a dev shell, an agent harness) is not the host's.
    output=$(bounded "$probe_timeout" env -i HOME="$HOME" USER="${USER:-}" LOGNAME="${LOGNAME:-${USER:-}}" \
      PATH=/usr/bin:/bin "$BASH" -l -s <<< "$PROBE" 2> /dev/null)
  else
    output=$(bounded "$probe_timeout" ssh "${SSH_OPTS[@]}" "$host" 'bash -l -s' <<< "$PROBE" 2> /dev/null)
  fi
  while IFS= read -r line; do
    case "$line" in
      "$marker "*) ;;
      *) continue ;;
    esac
    line=${line#"$marker "}
    key=${line%% *}
    value=
    [ "$key" = "$line" ] || value=${line#* }
    case "$key" in
      kernel) kernel=$value ;;
      machine) machine=$value ;;
      repro) repro=none ;;
      resolved) resolved=$value ;;
      version) version=$value ;;
      shadowed) shadowed+="$value"$'\n' ;;
      done) done=yes ;;
    esac
  done <<< "$output"
  if [ -z "$done" ]; then
    shadowed=
    add_result "$host" - unreachable - - -
    return
  fi
  if ! system=$(nix_system "$kernel" "$machine"); then
    system="$kernel/$machine"
    expected=
  elif ! evaluate_expected "$system"; then
    expected=
  fi
  if [ "$repro" = none ]; then
    add_result "$host" "$system" no-repro - "$expected" "repro not on PATH"
  elif [ -z "$expected" ]; then
    add_result "$host" "$system" eval-failed "$resolved" - "$version"
  elif [ "$resolved" = "$expected" ]; then
    add_result "$host" "$system" ok "$resolved" "$expected" "$version"
  else
    add_result "$host" "$system" mismatch "$resolved" "$expected" "$version"
  fi
}

# PowerShell, sent as -EncodedCommand so neither cmd.exe nor a PowerShell
# default shell re-parses it.
# shellcheck disable=SC2016 # PowerShell variables
WINDOWS_PROBE='$p = Join-Path $env:USERPROFILE "dotfiles\config\windows-pins.json"; if (Test-Path $p) { "__fleet_check__ rev " + (Get-Content -Raw $p | ConvertFrom-Json).reprobuild.rev } else { "__fleet_check__ rev -" }; "__fleet_check__ done"'
WINDOWS_NOTE='compare reprobuild.rev in ~/dotfiles/config/windows-pins.json with the pin'

check_windows() {
  local host=$1 encoded output rev='' done='' line
  if ! encoded=$(printf '%s' "$WINDOWS_PROBE" | iconv -t UTF-16LE 2> /dev/null | base64 | tr -d '\n') \
    || [ -z "$encoded" ]; then
    add_result "$host" windows skipped-windows - "$pin_rev" "$WINDOWS_NOTE (cannot encode the probe here)"
    return
  fi
  output=$(bounded "$probe_timeout" ssh "${SSH_OPTS[@]}" "$host" \
    "powershell -NoProfile -NonInteractive -EncodedCommand $encoded" < /dev/null 2> /dev/null)
  while IFS= read -r line; do
    line=${line%$'\r'}
    case "$line" in
      "__fleet_check__ rev "*) rev=${line#__fleet_check__ rev } ;;
      "__fleet_check__ done") done=yes ;;
    esac
  done <<< "$output"
  if [ -z "$done" ]; then
    add_result "$host" windows unreachable - "$pin_rev" "$WINDOWS_NOTE"
  elif [ -z "$rev" ] || [ "$rev" = - ]; then
    add_result "$host" windows skipped-windows - "$pin_rev" "$WINDOWS_NOTE (file not readable)"
  elif [ "$rev" = "$pin_rev" ]; then
    add_result "$host" windows windows-pins-ok "$rev" "$pin_rev" "$WINDOWS_NOTE"
  else
    add_result "$host" windows windows-pins-mismatch "$rev" "$pin_rev" "$WINDOWS_NOTE"
  fi
}

[ "$local_host" = false ] || check_posix @local
for h in "${hosts[@]}"; do check_posix "$h"; done
for h in "${windows_hosts[@]}"; do check_windows "$h"; done

# --- Report ----------------------------------------------------------------

if [ "$json" = true ]; then
  printf '%s\n' "${results[@]}" | jq -s .
else
  printf '%s\n' "${results[@]}" | jq -r \
    '[.host, .system, .status, .resolved, .expected, .version]
    | map(if . == "" then "-" else gsub("[\u0001-\u001f\u007f]"; "?") end) | join(" ")'
  printf '%s\n' "${results[@]}" | jq -r \
    '.host as $h | .shadowed[]
    | "# \($h): also on PATH, not used: \(.path) -> \(.resolved)"
    | gsub("[\u0001-\u001f\u007f]"; "?")' >&2
fi

drift=0 failed=0 unreachable=0
statuses=$(printf '%s\n' "${results[@]}" | jq -r .status)
while IFS= read -r s; do
  case "$s" in
    mismatch | no-repro | windows-pins-mismatch) drift=$((drift + 1)) ;;
    eval-failed) failed=$((failed + 1)) ;;
    unreachable) unreachable=$((unreachable + 1)) ;;
  esac
done <<< "$statuses"
printf '# %d host(s): %d drifted, %d not evaluated, %d unreachable\n' \
  "${#results[@]}" "$drift" "$failed" "$unreachable" >&2
[ "$drift" -eq 0 ] || exit 1
[ "$failed" -eq 0 ] || exit 4
[ "$unreachable" -eq 0 ] || exit 3
exit 0
