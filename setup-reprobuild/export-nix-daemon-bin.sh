# shellcheck shell=bash
# export-nix-daemon-bin.sh — sourced, not run. Defines
# export_nix_daemon_bin, which hands later job steps the Nix evaluation
# helper of an installed release-style tree.
#
# setup-reprobuild promises REPROBUILD_NIX_DAEMON_BIN on Linux and macOS
# whatever route installs repro: consumers assert it after setup, and tool
# resolution (`--tool-provisioning=nix`) starts the helper outside any build
# shell. bind-repro-package.sh exports the Nix package's
# libexec/reprobuild-nix-daemon and the source build its
# build/bin/reprobuild-nix-daemon. A release archive and a pin prerelease
# bundle keep it in bin/ beside the CLI; the two routes that install those
# (the release step in action.yml and install-pin-release.sh) both call this,
# after the tree is verified and before they write anything else, and each
# decides for itself on which runner OS to call it.
#
#   export_nix_daemon_bin <bin-dir> <what was installed, for the message>
#
# Returns 1 with an ::error:: on stdout when <bin-dir>/reprobuild-nix-daemon
# is not an executable regular file: that tree is not the one it claims to
# be, and the caller must fail rather than fall back to a source build.
# Otherwise appends `REPROBUILD_NIX_DAEMON_BIN=<path>` to GITHUB_ENV.
#
# Bash builtins only: the callers' PATH can be a profile without coreutils.

export_nix_daemon_bin() {
  local helper="${1}/reprobuild-nix-daemon"
  if [ ! -f "${helper}" ] || [ ! -x "${helper}" ]; then
    echo "::error::setup-reprobuild: ${2} has no executable bin/reprobuild-nix-daemon (${helper}). Not falling back to a source build."
    return 1
  fi
  if [ -z "${GITHUB_ENV:-}" ]; then
    echo "::error::setup-reprobuild: GITHUB_ENV is not set; cannot export REPROBUILD_NIX_DAEMON_BIN"
    return 1
  fi
  echo "REPROBUILD_NIX_DAEMON_BIN=${helper}" >> "${GITHUB_ENV}"
}
