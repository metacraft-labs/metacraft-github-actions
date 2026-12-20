#!/usr/bin/env bash
# Hand nix-installer-action a verified nix-installer binary.
#
# Without `source-binary`, nix-installer-action downloads the newest stable
# nix-installer at run time and runs it as root, unverified: whatever the
# channel serves that minute installs Nix on the runner. This script
# downloads the release named in nix-installer.pin (beside it) instead,
# checks its SHA-256 against the pin and prints its path for the action's
# `source-binary` input. A binary that hashes otherwise is deleted and fails
# the step, so it never runs.
#
#   describe  Print `<version> <system> <sha256> <url>` for this runner (or
#             SETUP_NIX_INSTALLER_SYSTEM) and download nothing.
#   fetch     Download, verify, and write `path` to GITHUB_OUTPUT.
#
# The binary goes to RUNNER_TEMP/nix-installer-<uuid>/nix-installer: the
# layout of the copy nix-installer-action keeps, which it chmods to 0110 when
# it runs it. A step that removes the action's copy after the install
# (metacraft-github-actions' remove-installer-download.sh) removes this one,
# and its directory, the same way.
#
# Knobs: SETUP_NIX_INSTALLER_PIN (default nix-installer.pin beside this
# script), and for the contract suite SETUP_NIX_INSTALLER_BASE_URL (default
# https://github.com/DeterminateSystems/nix-installer/releases/download),
# SETUP_NIX_INSTALLER_ATTEMPTS (default 3) and SETUP_NIX_INSTALLER_DELAY
# (seconds before the second attempt, default 5, doubling).
# Contract suite: tests/pinned-installer-test.sh.
#
# This file is kept byte-identical in metacraft-labs/devops-modules
# (.github/setup-nix) and metacraft-labs/metacraft-github-actions (setup-nix);
# devops-modules' scripts/check-setup-nix-alignment.py fails when they differ.
set -uo pipefail

mode="${1:-}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pin="${SETUP_NIX_INSTALLER_PIN:-$here/nix-installer.pin}"
base_url="${SETUP_NIX_INSTALLER_BASE_URL:-https://github.com/DeterminateSystems/nix-installer/releases/download}"
attempts="${SETUP_NIX_INSTALLER_ATTEMPTS:-3}"
first_delay="${SETUP_NIX_INSTALLER_DELAY:-5}"
version="" system="" sha256="" url=""

say_error() { echo "::error::setup-nix: $*" >&2; }

# The system name nix-installer releases use, as pinned-nix.sh detects it.
detect_system() {
  local os arch
  os="$(uname -s)" arch="$(uname -m)"
  case "$arch" in
    x86_64 | amd64) arch=x86_64 ;;
    aarch64 | arm64) arch=aarch64 ;;
    *) return 1 ;;
  esac
  case "$os" in
    Linux) printf '%s-linux\n' "$arch" ;;
    Darwin) printf '%s-darwin\n' "$arch" ;;
    *) return 1 ;;
  esac
}

# Fills version, system, sha256 and url; returns 1, with the reason on
# stderr, when the pin has no well-formed entry for this system.
read_pin() {
  local key value rest seen_version=0
  if [ ! -f "$pin" ]; then
    echo "no nix-installer pin at $pin" >&2
    return 1
  fi
  system="${SETUP_NIX_INSTALLER_SYSTEM:-}"
  if [ -z "$system" ] && ! system="$(detect_system)"; then
    echo "no nix-installer is pinned for this runner ($(uname -s) $(uname -m))" >&2
    return 1
  fi
  while read -r key value rest || [ -n "$key" ]; do
    case "$key" in "" | "#"*) continue ;; esac
    if [ -n "$rest" ]; then
      echo "$pin: unexpected text after '$key $value'" >&2
      return 1
    fi
    if [ "$key" = version ]; then
      seen_version=$((seen_version + 1))
      version="$value"
    elif [ "$key" = "$system" ]; then
      if [ -n "$sha256" ]; then
        echo "$pin: $system is pinned twice" >&2
        return 1
      fi
      sha256="$value"
    fi
  done <"$pin"
  if [ "$seen_version" -ne 1 ] || ! [[ $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "$pin: needs exactly one 'version vX.Y.Z' line" >&2
    return 1
  fi
  if [ -z "$sha256" ]; then
    echo "$pin: no nix-installer $version is pinned for $system" >&2
    return 1
  fi
  if ! [[ $sha256 =~ ^[0-9a-f]{64}$ ]]; then
    echo "$pin: the SHA-256 for $system is not 64 lowercase hex digits" >&2
    return 1
  fi
  url="${base_url%/}/$version/nix-installer-$system"
}

sha256_of() {
  local out
  if command -v sha256sum >/dev/null 2>&1; then
    out="$(sha256sum "$1")" || return 1
  elif command -v shasum >/dev/null 2>&1; then
    out="$(shasum -a 256 "$1")" || return 1
  elif command -v openssl >/dev/null 2>&1; then
    out="$(openssl dgst -sha256 -r "$1")" || return 1
  else
    echo "no sha256sum, shasum or openssl on PATH" >&2
    return 1
  fi
  printf '%s\n' "${out%% *}"
}

download() { # <url> <file>
  local attempt delay=$first_delay rc
  for ((attempt = 1; ; attempt++)); do
    rc=0
    curl -fsSL --connect-timeout 20 --max-time 600 -o "$2" "$1" || rc=$?
    if [ "$rc" -eq 0 ]; then
      return 0
    fi
    echo "Attempt $attempt of $attempts to download $1 failed (curl exit $rc)."
    if [ "$attempt" -ge "$attempts" ]; then
      return 1
    fi
    echo "Retrying in ${delay}s."
    sleep "$delay"
    delay=$((delay * 2))
  done
}

# A name in the shape nix-installer-action gives its own entries,
# nix-installer-<uuid>, from /dev/urandom (no uuidgen on every runner).
uuid() {
  local hex
  hex="$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n')" || return 1
  [ "${#hex}" -eq 32 ] || return 1
  printf '%s-%s-%s-%s-%s\n' "${hex:0:8}" "${hex:8:4}" "${hex:12:4}" "${hex:16:4}" "${hex:20:12}"
}

case "$mode" in
  describe)
    read_pin || exit 1
    printf '%s %s %s %s\n' "$version" "$system" "$sha256" "$url"
    ;;

  fetch)
    : "${RUNNER_TEMP:?the runner did not set RUNNER_TEMP}"
    : "${GITHUB_OUTPUT:?the runner did not set GITHUB_OUTPUT}"
    if ! read_pin; then
      say_error "cannot select the pinned nix-installer (see above)"
      exit 1
    fi
    if ! id="$(uuid)" || ! dir="${RUNNER_TEMP%/}/nix-installer-$id" || ! mkdir "$dir"; then
      say_error "cannot create a download directory in $RUNNER_TEMP"
      exit 1
    fi
    file="$dir/nix-installer"
    echo "setup-nix: the pinned nix-installer is $version ($pin); downloading $url"
    if ! download "$url" "$file.part"; then
      rm -rf "$dir"
      say_error "cannot download nix-installer $version from $url"
      exit 1
    fi
    if ! got="$(sha256_of "$file.part")"; then
      rm -rf "$dir"
      say_error "cannot hash $file.part"
      exit 1
    fi
    if [ "$got" != "$sha256" ]; then
      rm -rf "$dir"
      say_error "$url hashes to $got, but the pin says $sha256 for $system; refusing to run it"
      exit 1
    fi
    if ! mv -f "$file.part" "$file" || ! chmod 0755 "$file"; then
      rm -rf "$dir"
      say_error "cannot move the verified nix-installer into place"
      exit 1
    fi
    echo "setup-nix: verified $file (sha256 $got)"
    printf 'path=%s\nversion=%s\n' "$file" "$version" >>"$GITHUB_OUTPUT"
    ;;

  *)
    echo "usage: pinned-installer.sh describe|fetch" >&2
    exit 2
    ;;
esac
