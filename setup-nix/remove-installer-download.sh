#!/usr/bin/env bash
# Remove the nix-installer binary the installer action leaves in RUNNER_TEMP.
#
# DeterminateSystems/nix-installer-action (v22, the version both Install Nix
# steps use) names everything it creates in RUNNER_TEMP
# `nix-installer-<random UUID>`. Three kinds of entry carry that name:
#
#   - the installer it downloads: a FILE `nix-installer-<uuid>`;
#   - a directory holding a file `nix-installer`: the copy the Actions cache
#     served, or the copy it saved to the cache after a download (a cache
#     miss leaves such a directory empty);
#   - its daemon directory, created on every run and recorded in the action's
#     state. On a Linux runner without systemd the action starts nix-daemon
#     itself, writes `daemon.pid` and `daemon.log` there, and its post step
#     reads `daemon.pid` to stop the daemon. It is empty everywhere else.
#
# The action chmods the binary it runs to S_IXUSR|S_IXGRP, mode 0110:
# executable, and readable by nobody but root. Nothing removes it, and nothing
# in the action's post step uses it again: an uninstall uses the copy the
# installer places at /nix/nix-installer.
#
# A later step that copies RUNNER_TEMP as the runner user cannot read that
# file. cross-platform-actions/action rsyncs the whole runner work directory,
# `_temp` included, into its BSD/illumos/Solaris VMs, and every such job of
# codetracer-wasm-recorder PR #39 failed with
#
#   rsync: [sender] send_files failed to open
#   "/home/runner/work/_temp/nix-installer-f6a97d53-.../nix-installer":
#   Permission denied (13)
#   rsync error: some files/attrs were not transferred ... (code 23)
#
# (job 144658930975, 2026-12-03). The install is finished when this runs, so
# the binaries are removed: each file named as the action names its download,
# and each `nix-installer` file in a directory so named. A directory is then
# removed only when that left it empty, so the daemon directory and its
# `daemon.pid` stay for the post step. Only entries named exactly as the
# action names them are touched. The binary's own mode does not matter:
# removing a directory entry needs write access to the directory, which is
# RUNNER_TEMP or a directory the action created there, both the runner user's.
#
# Fails when a binary cannot be removed, naming it: the step after the one
# that would trip over it is the wrong place to find out.
#
# Environment: RUNNER_TEMP (set by the runner).
set -euo pipefail

: "${RUNNER_TEMP:?the runner did not set RUNNER_TEMP}"

# nix-installer-action names it `${name}-${randomUUID()}`, name `nix-installer`.
uuid_name='^nix-installer-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'

removed=0
failed=0

# remove_binary <path>: remove one installer binary, counting the outcome.
remove_binary() {
  local path="$1"
  if rm -f -- "$path" && [ ! -e "$path" ] && [ ! -L "$path" ]; then
    echo "setup-nix: removed the installer download ${path}"
    removed=$((removed + 1))
  else
    echo "::error::setup-nix: could not remove the installer download ${path}; a later step that copies RUNNER_TEMP cannot read it" >&2
    ls -la -- "$path" >&2 || true
    failed=$((failed + 1))
  fi
}

for entry in "$RUNNER_TEMP"/nix-installer-*; do
  # An unmatched glob stays literal; it names nothing to remove.
  [ -e "$entry" ] || [ -L "$entry" ] || continue
  name="${entry##*/}"
  [[ $name =~ $uuid_name ]] || continue
  if [ -d "$entry" ] && [ ! -L "$entry" ]; then
    if [ -e "$entry/nix-installer" ] || [ -L "$entry/nix-installer" ]; then
      remove_binary "$entry/nix-installer"
    fi
    # Empty now, or already: nothing of the action's is left in it. A
    # directory that still holds something (the daemon's pid and log) stays.
    rmdir -- "$entry" 2>/dev/null || true
  else
    remove_binary "$entry"
  fi
done

if [ "$failed" -ne 0 ]; then
  exit 1
fi
if [ "$removed" -eq 0 ]; then
  echo "setup-nix: no installer download in RUNNER_TEMP"
fi
