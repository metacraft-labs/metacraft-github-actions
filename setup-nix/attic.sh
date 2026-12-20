#!/usr/bin/env bash
# attic.sh — the Attic client setup-nix runs to UPLOAD to the binary cache:
# the pinned binary, and a configuration that lives only as long as the attic
# process that reads it.
#
# WHAT THIS REPLACES
# ------------------
# The "Start Attic watch-store" step used to run
#
#     nix shell --accept-flake-config nixpkgs#attic-client -c \
#       attic login --set-default ci <endpoint> <attic-token>
#
# and three things about that line kept a cache credential in reach of code
# that should not have it:
#
#   * `attic login` stores the server and its token in
#     $XDG_CONFIG_HOME/attic/config.toml, which is $HOME/.config unless the
#     variable is set. On the persistent self-hosted runners $HOME outlives
#     the job, so every later job of the runner user could read the token,
#     including jobs of other repositories. The macOS branch kept the login on
#     purpose so a later step could push.
#   * The token was an argument of `nix shell` and of `attic`, readable in
#     the process table while they ran.
#   * `nixpkgs#attic-client` is looked up in the user's flake registry, which
#     an earlier job of the same runner user can point elsewhere, and
#     `--accept-flake-config` let whatever flake it resolved to configure nix.
#
# WHAT IT DOES NOW
# ----------------
#   * The binary is attic-client from the nixpkgs pins/nix.json locks for the
#     fleet (`fleet.nixpkgs`, `github:NixOS/nixpkgs/<rev>?narHash=...`),
#     built with accept-flake-config off. A direct, locked flake reference is
#     not looked up in any registry, and its narHash fixes the content.
#   * The configuration is written here rather than by `attic login`, which
#     accepts the token only as an argument. It goes into a fresh 0700
#     directory under RUNNER_TEMP that only attic sees, as XDG_CONFIG_HOME;
#     nix keeps reading the nix.conf setup-nix wrote under $HOME.
#   * Its server entry names a `token-file`, and that file is a FIFO: attic
#     reads its configuration and token once, at start-up, so the token goes
#     from this script's memory into attic's and is never written to a file.
#     The directory is deleted as soon as attic has read it, so nothing that
#     holds the token is left behind, not for later steps either. A step that
#     pushes later runs `attic.sh push` with the token in its own `env:`.
#   * The token arrives in the environment (ATTIC_TOKEN), is removed from it
#     before any command runs, and reaches the FIFO through the `printf`
#     builtin: it is in no command's arguments, and not in the environment of
#     attic, which runs to the end of the job.
#   * Earlier versions of this action left a server `ci` with the token in the
#     attic configuration under $HOME; `scrub-home` removes it.
#
# Modes:
#   scrub-home   Remove the server `ci` (and `default-server = "ci"`) from
#                ${XDG_CONFIG_HOME:-$HOME/.config}/attic/config.toml; delete
#                the file when nothing else is left in it. Never fails the
#                step: a file it cannot rewrite is a warning.
#   resolve      Print the path of the pinned attic binary.
#   watch        Start `attic watch-store` for ATTIC_CACHE in the background,
#                logging to RUNNER_TEMP/attic-watch-store.log (pid in
#                attic-watch-store.pid), and write MCL_ATTIC_SH,
#                MCL_ATTIC_CACHE and MCL_ATTIC_ENDPOINT to GITHUB_ENV for a
#                later `push`. Not on macOS, where it starts nothing; see
#                below.
#   push PATH... Push the store paths to ATTIC_CACHE and exit with attic's
#                status.
#
# Environment:
#   ATTIC_TOKEN        the push token (watch, push). Required.
#   ATTIC_CACHE        the cache (default MCL_ATTIC_CACHE).
#   ATTIC_ENDPOINT     the server URL (default MCL_ATTIC_ENDPOINT).
#   SETUP_NIX_NIX_PIN  the pin to read `fleet.nixpkgs` from (default
#                      ../pins/nix.json beside this script).
#   RUNNER_TEMP, RUNNER_OS, GITHUB_ENV as the runner sets them.
#
# Contract suite: tests/attic-test.sh
set -euo pipefail

# Out of the environment before any command runs: from here on the token is
# in this shell's memory only. The pull token is never needed here.
token="${ATTIC_TOKEN-}"
unset ATTIC_TOKEN ATTIC_PULL_TOKEN

ME="setup-nix: attic"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pin="${SETUP_NIX_NIX_PIN:-$here/../pins/nix.json}"

die() { # <message...>
  echo "::error::$ME: $*" >&2
  exit 1
}

# The configuration file is TOML; a value is written between double quotes,
# so it must not contain one, a backslash or a control character.
toml_safe() { # <what> <value>
  case "$2" in
  *[\"\\]* | *[[:cntrl:]]*) die "$1 contains a quote, a backslash or a control character, which the attic configuration cannot hold: '$2'" ;;
  esac
}

# --- the binary -------------------------------------------------------------

pinned_nixpkgs() {
  local pin_text="" re
  [ -f "$pin" ] && [ -r "$pin" ] || die "cannot read the Nix pin $pin"
  IFS= read -r -d '' pin_text <"$pin" || :
  # A locked reference only: a branch, or a revision without its narHash,
  # could resolve to different content from one job to the next.
  re='"nixpkgs"[[:space:]]*:[[:space:]]*"(github:NixOS/nixpkgs/[0-9a-f]{40}\?narHash=sha256-[A-Za-z0-9+/]{43}=)"'
  [[ $pin_text =~ $re ]] || die "$pin names no locked fleet nixpkgs (github:NixOS/nixpkgs/<40-hex rev>?narHash=sha256-...)"
  printf '%s\n' "${BASH_REMATCH[1]}"
}

resolve_attic() {
  local ref out path
  ref="$(pinned_nixpkgs)"
  out="$(nix --extra-experimental-features 'nix-command flakes' build --no-link --print-out-paths \
    --option accept-flake-config false "$ref#attic-client")" ||
    die "cannot build attic-client from the pinned nixpkgs $ref"
  for path in $out; do
    if [ -x "$path/bin/attic" ]; then
      printf '%s\n' "$path/bin/attic"
      return 0
    fi
  done
  die "attic-client from $ref has no bin/attic (built: $out)"
}

# --- running attic with the token -------------------------------------------

# run_attic <background|foreground> <log or ""> <attic arguments...>
# Writes the private configuration, starts attic on it, hands the token over
# through the FIFO and deletes the directory. foreground: waits for attic and
# returns its status. background: leaves it running and sets attic_pid.
run_attic() {
  local mode="$1" log="$2" root fifo writer waited=0 handed=1 rc=0
  shift 2
  [ -n "$token" ] || die "ATTIC_TOKEN is empty"
  [[ $endpoint =~ ^https?://[^[:space:]]+$ ]] || die "attic-endpoint must be an http(s) URL; got '$endpoint'"
  toml_safe attic-endpoint "$endpoint"

  root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
  attic_dir="$(mktemp -d "${root%/}/mcl-attic.XXXXXXXX")" || die "cannot create a directory under $root"
  # Removed on every exit from here on, whatever happens to attic.
  trap 'rm -rf "$attic_dir"' EXIT
  chmod 700 "$attic_dir"
  toml_safe "the directory under RUNNER_TEMP" "$attic_dir"
  mkdir "$attic_dir/attic"
  fifo="$attic_dir/token"
  mkfifo -m 600 "$fifo" || die "cannot create a FIFO in $attic_dir"
  (
    umask 077
    printf 'default-server = "ci"\n\n[servers.ci]\nendpoint = "%s"\ntoken-file = "%s"\n' \
      "$endpoint" "$fifo" >"$attic_dir/attic/config.toml"
  )

  if [ -n "$log" ]; then
    (
      export XDG_CONFIG_HOME="$attic_dir"
      exec nohup "$attic" "$@" >"$log" 2>&1 </dev/null
    ) &
  else
    (
      export XDG_CONFIG_HOME="$attic_dir"
      exec "$attic" "$@"
    ) &
  fi
  attic_pid=$!

  # Opening the FIFO for writing blocks until attic opens it to read its
  # token; the writer then finishes. Bounded, so an attic that exits (or
  # stalls) before it reads its configuration cannot hang the step.
  (printf '%s' "$token" >"$fifo") &
  writer=$!
  while kill -0 "$writer" 2>/dev/null; do
    if ! kill -0 "$attic_pid" 2>/dev/null || [ "$waited" -ge 600 ]; then
      kill "$writer" 2>/dev/null || :
      break
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
  wait "$writer" 2>/dev/null && handed=0 || handed=$?
  rm -rf "$attic_dir"
  trap - EXIT

  if [ "$mode" = foreground ]; then
    wait "$attic_pid" || rc=$?
    if [ "$handed" -ne 0 ] && [ "$rc" -eq 0 ]; then rc=1; fi
    return "$rc"
  fi
  if [ "$handed" -ne 0 ]; then
    kill "$attic_pid" 2>/dev/null || :
    die "attic did not read its token (see $log)"
  fi
}

# --- modes ------------------------------------------------------------------

scrub_home() {
  local cfg="${XDG_CONFIG_HOME:-$HOME/.config}/attic/config.toml"
  local line kept="" in_ci=false had_ci=false other=false tmp
  local re_table='^[[:space:]]*\['
  local re_ci='^[[:space:]]*\[[[:space:]]*servers[.]("ci"|ci)[[:space:]]*\][[:space:]]*(#.*)?$'
  local re_servers='^[[:space:]]*\[[[:space:]]*servers([.]|[[:space:]]*\])'
  local re_default='^[[:space:]]*default-server[[:space:]]*=[[:space:]]*"ci"[[:space:]]*(#.*)?$'
  [ -f "$cfg" ] && [ ! -L "$cfg" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ $line =~ $re_table ]]; then
      if [[ $line =~ $re_ci ]]; then
        in_ci=true
        had_ci=true
        continue
      fi
      in_ci=false
      if [[ $line =~ $re_servers ]]; then other=true; fi
    fi
    $in_ci && continue
    [[ $line =~ $re_default ]] && continue
    kept+="$line"$'\n'
  done <"$cfg"
  $had_ci || return 0
  if ! $other && [ -z "${kept//[[:space:]]/}" ]; then
    if ! rm -f "$cfg"; then
      echo "::warning::$ME: cannot remove $cfg, which holds an Attic server 'ci' an earlier setup-nix configured" >&2
      return 0
    fi
  else
    tmp="$cfg.tmp.$$"
    if ! (umask 077 && printf '%s' "$kept" >"$tmp") || ! mv -f "$tmp" "$cfg"; then
      rm -f "$tmp"
      echo "::warning::$ME: cannot rewrite $cfg, which holds an Attic server 'ci' an earlier setup-nix configured" >&2
      return 0
    fi
  fi
  echo "$ME: removed the Attic server 'ci' an earlier setup-nix left in $cfg"
}

env_line() { # <name> <value>: one GITHUB_ENV line, refusing a newline
  case "$2" in *$'\n'* | *$'\r'*) die "$1 contains a line break" ;; esac
  printf '%s=%s\n' "$1" "$2"
}

mode="${1:-}"
if [ "$#" -gt 0 ]; then shift; fi
cache="${ATTIC_CACHE:-${MCL_ATTIC_CACHE:-}}"
endpoint="${ATTIC_ENDPOINT:-${MCL_ATTIC_ENDPOINT:-}}"
attic_pid=""
attic_dir=""

case "$mode" in
scrub-home)
  scrub_home
  ;;
resolve)
  resolve_attic
  ;;
watch)
  [ -n "$cache" ] || die "ATTIC_CACHE is empty"
  [ -n "${GITHUB_ENV:-}" ] || die "GITHUB_ENV is not set"
  {
    env_line MCL_ATTIC_SH "$here/attic.sh"
    env_line MCL_ATTIC_CACHE "$cache"
    env_line MCL_ATTIC_ENDPOINT "$endpoint"
  } >>"$GITHUB_ENV"
  # Not on macOS. attic-client's watcher is notify's kqueue backend
  # (client/Cargo.toml: features = ["macos_kqueue"]), and kqueue holds an
  # open descriptor for every entry of the watched directory: watching
  # /nix/store NonRecursive opens one per store path. On m3 that was ~160k
  # descriptors per watcher, and each one filled the kernel's whole file
  # table (kern.maxfiles 524288), so every job on the host failed with ENFILE
  # while it ran. Linux uses inotify, one watch for the directory.
  if [ "${RUNNER_OS:-}" = macOS ]; then
    # Single-quoted on purpose: the notice shows the command to run.
    # shellcheck disable=SC2016
    echo '::notice::Attic watch-store is not started on macOS (kqueue holds one descriptor per /nix/store entry). Push built paths from a step with ATTIC_TOKEN in its env: bash "$MCL_ATTIC_SH" push <paths>'
    exit 0
  fi
  attic="$(resolve_attic)"
  log="${RUNNER_TEMP:-/tmp}/attic-watch-store.log"
  run_attic background "$log" watch-store --jobs 1 "$cache"
  echo "$attic_pid" >"${RUNNER_TEMP:-/tmp}/attic-watch-store.pid"
  echo "Attic watch-store started for $cache (log: $log)"
  ;;
push)
  [ "$#" -gt 0 ] || die "usage: attic.sh push <store path>..."
  [ -n "$cache" ] || die "ATTIC_CACHE is empty"
  attic="$(resolve_attic)"
  run_attic foreground "" push "$cache" "$@"
  ;;
*)
  echo "usage: attic.sh scrub-home|resolve|watch|push <path>..." >&2
  exit 2
  ;;
esac
