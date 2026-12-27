#!/usr/bin/env bash
#
# runquota-pin-client.sh PIN_FILE — print the path of the `runquota` client of
# this repository's Reprobuild pin, realising it with nix.
#
# dev-exec-lease.sh runs it (installed beside dev-exec as
# `dev-exec-runquota-client`) at the first step of a job that is leased when
# no client is at hand, and keeps the answer for the rest of the job. Nothing
# runs it when leasing is off, so a job that leases nothing never pays for it.
#
#   nix build <PIN_FILE's reprobuild.derived."runquota-src">#default
#
# The pin records the RunQuota revision the pinned Reprobuild locks as
# `derived."runquota-src"` (a locked reference, with its narHash; see
# pins/README.md), so only RunQuota is fetched: the store path is the one the
# pinned repro package was built with and the binary cache already holds. A
# pin without it falls back to
#
#   nix build --inputs-from <PIN_FILE's reprobuild flake> runquota-src#default
#
# which resolves the same input through the Reprobuild flake's lock, at the
# cost of unpacking that flake.
#
# THE BOUND. The whole realisation is bounded by MCL_RUNQUOTA_PIN_TIMEOUT
# seconds, default 300: SIGTERM to nix itself, then SIGKILL after 5 seconds
# (polled, because macOS has no `timeout`). Measured 2026-12-01 on an x86_64
# NixOS host: 10.7 s with a warm Nix fetch cache, 4 min 0.5 s with an empty
# one, nearly all of it unpacking the Reprobuild flake into Nix's Git cache,
# which `--inputs-from` needs to read the flake's lock. 300 s covers the cold
# case; a runner whose cache is warm pays seconds. The bound is tightened once
# the Reprobuild pin carries the RunQuota revision it locks, so that only
# RunQuota is fetched, but not below 180 s: on a cold GitHub-hosted runner,
# which cannot reach the organisation's binary cache and so compiles RunQuota,
# that route was measured at 127.1 s, against 194.8 s for `--inputs-from`.
#
# A GC root for the job (`--out-link $RUNNER_TEMP/mcl-runquota-client`): a
# shared host's collector must not take the client while later steps run it.
# The runner empties RUNNER_TEMP at the job's end, which releases the root.
#
# Exit status 0 with the path on stdout; 1 with one line on stderr naming the
# cause (no nix, no pin file, the bound, nix's own error).
set -euo pipefail

PIN_FILE="${1:-}"
PIN_TIMEOUT="${MCL_RUNQUOTA_PIN_TIMEOUT:-300}"
case "$PIN_TIMEOUT" in "" | *[!0123456789]*) PIN_TIMEOUT=300 ;; esac

say() { echo "dev-exec: $*" >&2; }

[ -n "$PIN_FILE" ] && [ -f "$PIN_FILE" ] || {
  say "no pin file at '${PIN_FILE}' to realise the RunQuota client from"
  exit 1
}
command -v nix >/dev/null 2>&1 || {
  say "nix is not on PATH, so the pinned RunQuota client cannot be realised"
  exit 1
}

# end_nix PID: TERM first, so nix can tidy up; KILL it if it is still there
# after 5 seconds.
end_nix() {
  local grace
  kill "$1" 2>/dev/null || true
  grace=$((SECONDS + 5))
  while kill -0 "$1" 2>/dev/null && [ "$SECONDS" -lt "$grace" ]; do
    sleep 0.2
  done
  kill -KILL "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}

# A signal to this script (the step was cancelled) ends nix with it, then this
# script dies by the same signal: no `nix build` outlives the step.
nix_pid=""
err=""
out=""
on_signal() {
  [ -z "$nix_pid" ] || end_nix "$nix_pid"
  [ -z "$err" ] || rm -f "$err" "$out"
  trap - "$1"
  kill -"$1" "$$"
  exit $((128 + $(kill -l "$1")))
}
trap 'on_signal TERM' TERM
trap 'on_signal INT' INT
trap 'on_signal HUP' HUP
trap 'on_signal QUIT' QUIT

# bounded DEADLINE OUT ERR CMD...: run CMD with stdout to OUT and stderr to
# ERR, ended when SECONDS reaches DEADLINE (end_nix). Status: CMD's, or 124 on
# timeout.
bounded() {
  local deadline="$1" out="$2" err="$3" pid
  shift 3
  # The subshell undoes the SIGINT and SIGQUIT that bash ignores for a
  # background job: nix then ends on a ^C as it would in the foreground.
  (
    trap - INT QUIT
    exec "$@"
  ) >"$out" 2>"$err" &
  pid=$!
  nix_pid=$pid
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      end_nix "$pid"
      nix_pid=""
      return 124
    fi
    # A fifth of a second: fractional `sleep` is accepted by GNU coreutils
    # and by macOS's BSD sleep alike.
    sleep 0.2
  done
  nix_pid=""
  wait "$pid"
}

features="nix-command flakes"
err="$(mktemp "${TMPDIR:-/tmp}/mcl-runquota-pin.XXXXXX")"
out="${err}.out"
if [ -n "${RUNNER_TEMP:-}" ]; then
  link_args=(--out-link "${RUNNER_TEMP}/mcl-runquota-client")
else
  link_args=(--no-link)
fi
deadline=$((SECONDS + PIN_TIMEOUT))
rc=0
derived=""
if bounded "$deadline" "$out" "$err" nix --extra-experimental-features "$features" \
  eval --raw --file "$PIN_FILE" --apply 'p: p.reprobuild.derived."runquota-src" or ""'; then
  IFS= read -r derived <"$out" || true
else
  rc=$?
fi
if [ "$rc" = 0 ] && [ -n "$derived" ]; then
  bounded "$deadline" "$out" "$err" nix --extra-experimental-features "$features" \
    build "${link_args[@]}" --print-out-paths "${derived}#default" || rc=$?
elif [ "$rc" = 0 ]; then
  if bounded "$deadline" "$out" "$err" nix --extra-experimental-features "$features" \
    eval --raw --file "$PIN_FILE" reprobuild.flakeRef; then
    ref=""
    IFS= read -r ref <"$out" || true
    bounded "$deadline" "$out" "$err" nix --extra-experimental-features "$features" \
      build "${link_args[@]}" --print-out-paths --inputs-from "$ref" 'runquota-src#default' || rc=$?
  else
    rc=$?
  fi
fi
path=""
last=""
if [ "$rc" = 0 ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$path" ] || path="$line"
  done <"$out"
fi
while IFS= read -r line || [ -n "$line" ]; do
  [ -n "$line" ] && last="$line"
done <"$err"
rm -f "$err" "$out"
if [ "$rc" = 0 ]; then
  if [ -n "$path" ] && [ -x "$path/bin/runquota" ]; then
    printf '%s\n' "$path/bin/runquota"
    exit 0
  fi
  say "the pinned RunQuota package at ${path} has no bin/runquota"
  exit 1
fi
if [ "$rc" = 124 ]; then
  say "realising the pinned RunQuota client did not finish within ${PIN_TIMEOUT}s"
  exit 1
fi
say "could not realise the pinned RunQuota client: ${last}"
exit 1
