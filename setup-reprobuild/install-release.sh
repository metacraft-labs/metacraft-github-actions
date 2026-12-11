#!/usr/bin/env bash
# install-release.sh — install the prebuilt `repro` CLI from a GitHub Release.
#
# This is the fast path of the `setup-reprobuild` action: shipping prebuilt
# portable binaries is the whole point of publishing release archives, and
# before this script existed the action ignored them entirely and rebuilt the
# CLI from source on every consumer, on every run.
#
# Contract (deliberately narrow so the caller can branch on it):
#
#   exit 0  — installed. The absolute path of the directory holding `repro`
#             is written to stdout on the last line, prefixed `REPRO_BIN_DIR=`.
#   exit 3  — this platform/release cannot be served from a release archive
#             (no asset for the platform, or no publishable checksum to verify
#             it against). The caller MUST fall back to the source build, and
#             MUST announce it. A diagnostic explaining which of the two it was
#             is written to stderr.
#   exit 1  — a real error (download broke, checksum MISMATCHED, archive
#             corrupt, an archive that is not the reviewed one). Never fall
#             back on this: a mismatching checksum is an integrity failure,
#             not a missing feature.
#
# The 3-vs-1 split matters. "No Windows asset in this release" is a routine,
# expected state that source-build covers. "The Windows asset does not match
# the checksum the release publishes" is not, and silently source-building past
# it would hide exactly the thing the verification exists to catch.
#
# That split is only sound if 3 is UNREACHABLE by accident, which it was not
# when this script was first written. Exit 3 was reachable from any tool that
# happened to exit 3 under `set -e` -- and `unzip` exits 3 on "a severe error in
# the zipfile format", i.e. exactly a corrupt Windows archive. A corrupt zip
# therefore reported "no asset for this platform" and silently source-built,
# which is the precise outcome the paragraph above forbids. So: exit 3 is now
# raised ONLY by skip(), and an ERR trap converts every other unexpected
# non-zero status into exit 1. Never `exit 3` from anywhere but skip().
#
# Dependencies are deliberately minimal — curl, tar/unzip, and a SHA-256 tool —
# because this runs on GARM-provisioned Windows and macOS images that cannot be
# assumed to carry jq, python3, or the `gh` CLI. Nothing here parses JSON beyond
# a single scalar (`tag_name`), and asset *existence* is determined by the HTTP
# status of the download rather than by parsing the asset array.

# -E so the ERR trap below is inherited by functions and subshells; without it
# a failure inside a function would bypass the trap and leak its own status.
set -Eeuo pipefail

# STANDARD TOOLS MUST BE REACHABLE EVEN WHEN PATH HAS BEEN REPLACED.
#
# This script uses sed, awk, head, tr, find and mktemp. It runs as a step in a
# job that has usually already run `setup-nix`, which puts a Nix profile at the
# FRONT of PATH — and on the self-hosted runners that profile does not carry
# coreutils/gnused. GitHub then resolves `shell: bash` to the Nix bash and runs
# it `--noprofile --norc`, so nothing restores the system paths.
#
# The failure is a bare `sed: command not found` (exit 127) from inside the
# release-tag parse, which this script's own error handling correctly refuses to
# treat as "no prebuilt for this platform" — so every consumer's CI goes red at
# `Setup reprobuild environment`, on every runner class, with a message that
# points at the installer rather than at PATH. metacraft-labs/gosti was red this
# way from 2026-09-16.
#
# APPEND rather than prepend: anything a caller deliberately put in front —
# a pinned Nix toolchain, a newer coreutils — still wins. This only guarantees
# that the POSIX basics resolve to something rather than to nothing.
case ":${PATH}:" in
  *:/usr/bin:*) ;;
  *) PATH="${PATH}:/usr/bin:/bin:/usr/sbin:/sbin" ;;
esac
export PATH

REPO="${REPRO_REPO:-metacraft-labs/reprobuild}"
# The caller names the release; there is no `latest` default. setup-reprobuild
# installs the pin (pins/reprobuild.json) unless its caller overrides it.
VERSION="${REPRO_VERSION:-}"
# A release whose tag is not `v<version>`: the per-pin prerelease
# `pin-<commit>` that this repository's `pins` workflow publishes for a pinned
# Reprobuild commit (install-pin-release.sh). Its archives are still named by
# the version that commit's reprobuild.nimble declares, so the tag no longer
# says which version to look for. REPRO_VERSION then names it when the caller
# knows it; when it is empty, the version is read from the release's own
# SHA256SUMS, which must list exactly one archive for this platform, and the
# installed CLI must still report that version.
RELEASE_TAG="${REPRO_RELEASE_TAG:-}"
INSTALL_DIR="${REPRO_INSTALL_DIR:?REPRO_INSTALL_DIR must be set}"
CHECKSUM_FILE_NAME="SHA256SUMS"

# ── Reviewed digests: what decides that an archive may run ───────────────────
#
# SHA256SUMS is published by the same release as the archive, so a match only
# shows that the download is the file the release serves now. Whoever can
# replace an asset of the release can replace SHA256SUMS with it. What this
# repository reviewed is recorded out of band: `archives` in
# pins/reprobuild.json, written by the `pins` workflow from the build it
# published and changed only through a reviewed pull request
# (resolve-reprobuild-pin.sh reads it). The caller passes it as
#
#   REPRO_REVIEWED_TAG      the release those digests belong to: `pin-<commit>`
#                           for a commit pin, `v<version>` for a release pin
#   REPRO_REVIEWED_DIGESTS  `<archive>=<sha256>` words, one per archive
#
# When REPRO_REVIEWED_TAG is the release being installed, the archive must
# hash to its reviewed digest before it is unpacked, whatever
# require-checksum says; SHA256SUMS is then only a consistency check, and
# must agree. When it is another release (an override), require-checksum
# decides: on (the default) nothing is installed (exit 3), off accepts the
# release's own SHA256SUMS as before.
REVIEWED_TAG="${REPRO_REVIEWED_TAG:-}"
REVIEWED_DIGESTS="${REPRO_REVIEWED_DIGESTS:-}"

# Verification is opt-OUT, and the opt-out must be spelled exactly. Anything
# that is not the literal string `false` means "verify" -- including `True`,
# `1`, `yes` and typos. This used to be inverted (`= "true"` enabled it), so
# `require-checksum: True` silently installed an archive with no integrity
# check at all: a security control that fails OPEN on a typo is not a control.
case "${REPRO_REQUIRE_CHECKSUM:-true}" in
  false|False|FALSE) REQUIRE_CHECKSUM=false ;;
  *)                 REQUIRE_CHECKSUM=true ;;
esac

# Origin overrides. Default to github.com / api.github.com; they exist so this
# script can be pointed at an internal mirror, and so its download + verify +
# unpack path can be exercised end-to-end in a test against a local server
# instead of being reachable only by cutting a real release. Same pattern as
# RUSTUP_DIST_SERVER / NVM_NODEJS_ORG_MIRROR. Anyone able to set these already
# controls the job environment, so they widen no meaningful attack surface —
# but point them only at an origin you trust.
DOWNLOAD_ORIGIN="${REPRO_RELEASE_DOWNLOAD_ORIGIN:-https://github.com}"
API_ORIGIN="${REPRO_RELEASE_API_ORIGIN:-https://api.github.com}"

log()  { printf '%s\n' "setup-reprobuild: $*" >&2; }
die()  { printf '%s\n' "setup-reprobuild: ERROR: $*" >&2; exit 1; }
# Exit 3 == "not servable from a release"; the caller turns this into an
# announced source-build fallback. SKIPPING is the ONLY producer of 3.
SKIPPING=0
skip() { printf '%s\n' "setup-reprobuild: $*" >&2; SKIPPING=1; exit 3; }

# Any command that dies under `set -e` would otherwise propagate its own exit
# status, and several of the tools used below exit 3 on corruption (unzip does
# so for "a severe error in the zipfile format"). Exit 3 is the caller's signal
# to source-build SILENTLY, so an unguarded tool failure could downgrade a
# corrupt archive into an unannounced fallback. Collapse every unexpected
# status to 1; only a deliberate skip() keeps 3.
on_err() {
  local rc=$?
  [ "${SKIPPING}" = "1" ] && exit "${rc}"
  printf '%s\n' "setup-reprobuild: ERROR: unexpected failure (status ${rc}) at line ${BASH_LINENO[0]:-?}; treating as a hard error, NOT as 'no prebuilt available'." >&2
  exit 1
}
trap on_err ERR

# ── Platform identity ────────────────────────────────────────────────────────
#
# These strings must match the `platform`/`arch` fields the release workflow
# uses to name its archives (.github/release-platforms.json). Keep them in sync;
# a mismatch here degrades silently into "no asset for this platform" and every
# consumer quietly source-builds forever.
detect_platform() {
  local uname_s uname_m
  uname_s="$(uname -s)"
  uname_m="$(uname -m)"

  case "${uname_s}" in
    Linux)                        PLATFORM=linux;   ARCHIVE_EXT=tar.gz ;;
    Darwin)                       PLATFORM=darwin;  ARCHIVE_EXT=tar.gz ;;
    MINGW*|MSYS*|CYGWIN*|Windows_NT) PLATFORM=windows; ARCHIVE_EXT=zip ;;
    *) skip "unrecognised OS '${uname_s}'; no release archive can be selected" ;;
  esac

  case "${uname_m}" in
    x86_64|amd64)   ARCH=x86_64 ;;
    arm64|aarch64)  ARCH=aarch64 ;;
    *) skip "unrecognised CPU '${uname_m}'; no release archive can be selected" ;;
  esac

  # On Windows, `uname -m` describes Git Bash, not the machine. Git for
  # Windows' MSYS2 runtime has no native ARM64 build, so on Windows on ARM
  # Bash runs under x64 emulation and answers x86_64, and the x64 archive
  # would be installed and emulated too. The runner itself is native, and
  # says what the machine is in RUNNER_ARCH.
  if [ "${PLATFORM}" = windows ] && [ -n "${RUNNER_ARCH:-}" ]; then
    case "${RUNNER_ARCH}" in
      X64)   ARCH=x86_64 ;;
      ARM64) ARCH=aarch64 ;;
      *) skip "unrecognised RUNNER_ARCH '${RUNNER_ARCH}'; no release archive can be selected" ;;
    esac
  fi
}

# ── SHA-256, portably ────────────────────────────────────────────────────────
# coreutils `sha256sum` on Linux and Git-for-Windows; BSD `shasum` on macOS.
sha256_of() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file}" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${file}" | awk '{print $1}'
  else
    die "no sha256sum or shasum on PATH; cannot verify the release archive"
  fi
}

# ── A zip-capable tar ────────────────────────────────────────────────────────
#
# zip_tar: print the path of a `tar` that can read a zip, or return 1.
#
# Only libarchive's bsdtar reads zips; GNU tar answers "This does not look like
# a tar archive". Windows ships bsdtar as %SYSTEMROOT%\System32\tar.exe, but
# under Git Bash a bare `tar` is Git for Windows' own GNU /usr/bin/tar, which
# comes first on PATH. So the system one is looked up where Windows puts it,
# and any other candidate must identify itself as bsdtar/libarchive. On the
# windows-2025 image 20261207 Git Bash had no `unzip`, and the bare-`tar`
# fallback this replaces failed every Windows install with GNU tar's error.
is_bsdtar() {
  local banner
  [ -f "$1" ] && [ -x "$1" ] || return 1
  banner="$("$1" --version 2>/dev/null </dev/null || true)"
  case "${banner}" in
    *bsdtar*|*libarchive*) return 0 ;;
  esac
  return 1
}

zip_tar() {
  local root candidate
  for root in "${SYSTEMROOT:-}" "${WINDIR:-}"; do
    [ -n "${root}" ] || continue
    # Git Bash keeps these variables in Windows form (C:\Windows).
    if command -v cygpath >/dev/null 2>&1; then
      root="$(cygpath -u "${root}" 2>/dev/null)" || continue
    fi
    candidate="${root}/System32/tar.exe"
    if is_bsdtar "${candidate}"; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done
  for candidate in bsdtar tar; do
    candidate="$(command -v "${candidate}" 2>/dev/null)" || continue
    if is_bsdtar "${candidate}"; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done
  return 1
}

# Download ${2} to ${1}. Echoes the HTTP status; never fails the script itself
# so the caller can distinguish 404 (routine) from 500 (an error).
#
# `--location` is required (release asset URLs redirect to object storage), and
# following redirects is exactly why the protocol has to be pinned: without
# --proto-redir a redirect may downgrade an https download to plaintext http,
# and TLS is the ONLY thing standing between this script and a swapped binary
# when SHA256SUMS comes from the same origin. Pinned only when the configured
# origin is already https, so the local-server test path still works.
http_get() {
  local dest="$1" url="$2" code
  local -a proto=()
  case "${url}" in
    https://*) proto=(--proto '=https' --proto-redir '=https') ;;
  esac
  local -a auth=()
  # Authenticate the API call when a token is available. Unauthenticated
  # api.github.com is 60 requests/hour PER IP, and the whole ephemeral runner
  # fleet shares one egress IP -- so without this, `repro-version: latest`
  # resolution starts returning 403 under normal load, which this script reads
  # as "cannot resolve latest" and turns into a silent, slow source build.
  if [ -n "${REPRO_GITHUB_TOKEN:-}" ]; then
    case "${url}" in
      "${API_ORIGIN}"/*) auth=(--header "Authorization: Bearer ${REPRO_GITHUB_TOKEN}") ;;
    esac
  fi
  code="$(curl --silent --show-error --location \
                "${proto[@]+"${proto[@]}"}" "${auth[@]+"${auth[@]}"}" \
                --retry 3 --retry-delay 2 --retry-connrefused \
                --write-out '%{http_code}' \
                --output "${dest}" "${url}" || true)"
  printf '%s' "${code}"
}

resolve_tag() {
  # A named non-version tag (REPRO_RELEASE_TAG) is used verbatim. It reaches a
  # URL and a file name exactly as a version does, so it gets the same
  # character and `..` checks (see the next block for why they matter).
  if [ -n "${RELEASE_TAG}" ]; then
    case "${RELEASE_TAG}" in
      *[!A-Za-z0-9._-]*|*..*|.*|-*)
        die "invalid release tag '${RELEASE_TAG}': only letters, digits and . _ - are allowed, without '..'." ;;
    esac
    TAG="${RELEASE_TAG}"
    if [ -n "${VERSION}" ]; then
      case "${VERSION}" in
        *[!A-Za-z0-9.+_-]*|*..*)
          die "invalid repro-version '${VERSION}' for release ${TAG}: only letters, digits and . + _ - are allowed." ;;
      esac
    fi
    return
  fi

  # An explicit pin is used verbatim (accepting both `v0.1.3` and `0.1.3`).
  if [ -n "${VERSION}" ] && [ "${VERSION}" != "latest" ]; then
    # ── Validate before it reaches a URL or a filesystem path ────────────────
    #
    # This value is interpolated into BOTH the download URL and a local file
    # name, so it is not a cosmetic check. Unvalidated, `repro-version` was a
    # path-traversal primitive: curl strips `/../` segments from a URL path
    # before sending it (that is default behaviour -- `--path-as-is` disables
    # it), so a value like
    #     0.1.3/../../../../attacker/evil/releases/download/v1
    # made the SHA256SUMS request resolve to an ATTACKER-CHOSEN path on the
    # download origin. Verified: the request observed on the wire was
    #     GET /attacker/evil/releases/download/v9.9.9/SHA256SUMS
    # instead of /metacraft-labs/reprobuild/... . Since github.com serves every
    # user's release assets, that is "download and execute a binary from a repo
    # of the attacker's choosing", with the same-origin SHA256SUMS obligingly
    # coming from the attacker's path too, so verification passes.
    #
    # A tag is a version, not a path. Allow only what a tag can be.
    case "${VERSION}" in
      *[!A-Za-z0-9.+_-]*)
        die "invalid repro-version '${VERSION}': only letters, digits and . + _ - are allowed.
        A version is a release tag (e.g. 0.2.0, v0.2.0, 0.2.0-rc1), not a path or an expression." ;;
    esac
    case "${VERSION}" in
      *..*) die "invalid repro-version '${VERSION}': '..' is not permitted in a tag." ;;
    esac
    case "${VERSION}" in
      v*) TAG="${VERSION}" ;;
      *)  TAG="v${VERSION}" ;;
    esac
    return
  fi

  # `latest` needs one API call. Only a single top-level scalar is read, so no
  # JSON parser is required.
  local tmp code
  tmp="$(mktemp)"
  code="$(http_get "${tmp}" "${API_ORIGIN}/repos/${REPO}/releases/latest")"
  if [ "${code}" != "200" ]; then
    rm -f "${tmp}"
    skip "could not resolve the latest release of ${REPO} (HTTP ${code})"
  fi
  TAG="$(sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "${tmp}" | head -n 1)"
  rm -f "${tmp}"
  [ -n "${TAG}" ] || skip "the latest release of ${REPO} has no tag_name"

  # The tag from the API lands in a URL and a filename exactly as a pinned one
  # does, so it gets the same treatment. A response body is attacker-shaped
  # input the moment the API origin is not the one you think it is.
  case "${TAG}" in
    *[!A-Za-z0-9.+_-]*|*..*)
      die "refusing tag_name '${TAG}' from ${API_ORIGIN}: not a plausible release tag." ;;
  esac
}

# ── The version a named release's SHA256SUMS lists for this platform ─────────
#
# version_from_sums <sums-file>  sets SUMS_VERSION.
#
# For a release whose tag is not `v<version>` and whose caller named no
# version. Each manifest line is `<digest>  <name>` (or `<digest> *<name>`);
# the names of this platform's archives are
# `reprobuild-<version>-<platform>-<arch>.<ext>`. Exactly one must be listed:
# none means the release has no archive for this platform (exit 3, the
# routine fallback), and more than one means the release is not the one-commit
# bundle a pin prerelease is, so nothing is guessed (exit 1). The version is
# then held to the same character rules as a requested one, because it lands
# in a URL and a file name the same way.
version_from_sums() {
  local sums="$1" what="${2:-its ${CHECKSUM_FILE_NAME}}" prefix suffix found
  prefix="reprobuild-"
  suffix="-${PLATFORM}-${ARCH}.${ARCHIVE_EXT}"
  found="$(awk -v p="${prefix}" -v s="${suffix}" '
    { n=$2; sub(/^\*/,"",n)
      if (length(n) > length(p) + length(s) &&
          substr(n, 1, length(p)) == p &&
          substr(n, length(n) - length(s) + 1) == s)
        print substr(n, length(p) + 1, length(n) - length(p) - length(s)) }' "${sums}")"
  if [ -z "${found}" ]; then
    skip "release ${TAG} lists no ${prefix}<version>${suffix} in ${what} (no prebuilt binary for ${PLATFORM}-${ARCH})"
  fi
  case "${found}" in
    *$'\n'*) die "${what} of ${TAG} lists more than one ${prefix}<version>${suffix}; refusing to choose" ;;
  esac
  case "${found}" in
    *[!A-Za-z0-9.+_-]*|*..*)
      die "${what} of ${TAG} names an archive with an implausible version '${found}'" ;;
  esac
  SUMS_VERSION="${found}"
}

# ── Manifests ────────────────────────────────────────────────────────────────
#
# digest_in <sums-file> <name>  prints the digest a `<digest>  <name>` (or
# `<digest> *<name>`) manifest lists for exactly <name>, or nothing.
digest_in() {
  awk -v want="$2" '{ n=$2; sub(/^\*/,"",n); if (n==want) { print $1; exit } }' "$1"
}

# write_reviewed_sums <file>  writes REPRO_REVIEWED_DIGESTS as manifest lines,
# so the reviewed digests are read exactly as SHA256SUMS is. Each word comes
# from the pin and is checked again here, because it lands in a file name and
# a URL: a malformed or repeated word is a hard error, never skipped.
write_reviewed_sums() {
  local out="$1" word name digest
  local -a words=()
  # `read -a`, not an unquoted expansion: a word must not be globbed.
  read -r -a words <<< "${REVIEWED_DIGESTS}" || true
  : > "${out}"
  for word in ${words[@]+"${words[@]}"}; do
    name="${word%%=*}"
    digest="${word#*=}"
    case "${name}" in
      reprobuild-*) ;;
      *) die "reviewed digest '${word}' does not name a reprobuild archive" ;;
    esac
    case "${name}" in
      *[!A-Za-z0-9.+_-]*|*..*) die "reviewed digest '${word}' names an implausible archive" ;;
    esac
    case "${digest}" in
      *[!0-9a-f]*|'') die "reviewed digest '${word}' is not a lowercase hex SHA-256" ;;
    esac
    [ "${#digest}" -eq 64 ] || die "reviewed digest '${word}' is not a lowercase hex SHA-256"
    [ -z "$(digest_in "${out}" "${name}")" ] || die "the reviewed digests name ${name} twice"
    printf '%s  %s\n' "${digest}" "${name}" >> "${out}"
  done
}

# ── Symlink containment ──────────────────────────────────────────────────────
#
# links_leaving_package <pkg_dir> <pkg_phys>
#
# Print `<link> -> <target>` for every symlink under <pkg_dir> whose target
# leaves the package, whose physical path is <pkg_phys>. GNU tar, bsdtar and unzip
# all already block `..`/absolute-path MEMBERS (verified: the escape attempts land
# inside the extract dir or are rejected outright), but none stops a plain
# symlink whose TARGET is absolute -- an archive shipping
# `bin/repro -> /some/host/binary` would otherwise be installed and executed.
#
# A RELATIVE target is judged by where it resolves, not by its spelling: the
# darwin archive ships `libexec/stackable-hooks-macos-tools/usr/bin/tee ->
# ../../bin/tee`, which climbs with `..` yet never leaves the package. The
# target's parent directory is resolved physically (`cd -P`, then `pwd -P`)
# from the link's own directory and must lie inside the package's physical
# path. `find` does not descend through symlinked directories, so each
# link's own directory is a real path, and a final component that is itself
# a link is listed and judged on its own. A target whose directory cannot be
# resolved is refused rather than guessed at. `cd -P`/`pwd -P` are POSIX and
# work under macOS's Bash 3.2 without GNU `realpath`.
#
# This loop is a function, not an inline `$(find ... | while ...)`, because
# Bash 3.2 (the /bin/bash macOS ships) cannot parse this body inside `$(...)`:
# it failed with "unexpected EOF while looking for matching `)'". A function
# body is parsed by the ordinary parser.
links_leaving_package() {
  local pkg_dir="$1" pkg_phys="$2" l target target_dir resolved
  find "${pkg_dir}" -type l -print 2>/dev/null | while IFS= read -r l; do
    # A link `readlink` cannot read (for instance a name `read` split at a
    # newline) is refused, not treated as an empty, harmless target.
    if ! target="$(readlink "${l}")" || [ -z "${target}" ]; then
      printf '%s -> (unreadable)\n' "${l}"; continue
    fi
    case "${target}" in
      /*) printf '%s -> %s\n' "${l}" "${target}"; continue ;;
    esac
    # A target ending in `/`, `.` or `..` names a directory itself, so the
    # whole target must resolve inside; otherwise only its parent has to
    # (the last component may be a file). Trailing slashes are stripped first:
    # `dirname "../"` is `.`, which would judge the link's own directory and
    # let `up -> ../` through.
    target_dir=""
    while [ "${target%/}" != "${target}" ]; do
      target="${target%/}"; target_dir="${target}"
    done
    if [ -z "${target_dir}" ]; then
      case "${target##*/}" in
        .|..) target_dir="${target}" ;;
        *) target_dir="$(dirname "${target}")" ;;
      esac
    fi
    # CDPATH would make a relative `cd` search elsewhere and print its pick.
    resolved="$(CDPATH= && cd "$(dirname "${l}")" 2>/dev/null && cd -P "${target_dir}" 2>/dev/null && pwd -P)" || resolved=""
    case "${resolved}/" in
      "${pkg_phys}"/*) ;;
      *) printf '%s -> %s\n' "${l}" "${target}" ;;
    esac
  done
}

main() {
  [ -n "${VERSION}" ] || [ -n "${RELEASE_TAG}" ] \
    || die "REPRO_VERSION names no release; pass a release tag"
  detect_platform
  resolve_tag

  # Archive names embed the *nimble* version, which is the tag without its
  # leading `v` (release.yml derives both from reprobuild.nimble). A named
  # non-version tag carries no version: REPRO_VERSION gives it, or the
  # release's SHA256SUMS does, below.
  local version asset_name base_url
  if [ -n "${RELEASE_TAG}" ]; then
    version="${VERSION#v}"
  else
    version="${TAG#v}"
  fi
  base_url="${DOWNLOAD_ORIGIN}/${REPO}/releases/download/${TAG}"

  log "resolved release ${TAG} of ${REPO}"
  # The resolved tag goes to stdout even when this platform has no asset (the
  # exit-3 skip below), so the action's source fallback can build that same
  # release instead of a moving branch. REPRO_BIN_DIR stays the last line.
  printf 'REPRO_RESOLVED_TAG=%s\n' "${TAG}"

  local work
  work="$(mktemp -d)"
  # shellcheck disable=SC2064  # expand $work now, not at trap time
  trap "rm -rf '${work}'" EXIT

  # ── The reviewed digests for this release, if the pin has any ─────────────
  #
  # Decided before any request: a release the pin does not review is not
  # downloaded at all while require-checksum is on.
  local reviewed_sums=""
  if [ -n "${REVIEWED_TAG}" ] && [ "${REVIEWED_TAG}" = "${TAG}" ]; then
    reviewed_sums="${work}/reviewed-${CHECKSUM_FILE_NAME}"
    write_reviewed_sums "${reviewed_sums}"
  elif [ "${REQUIRE_CHECKSUM}" = "true" ]; then
    skip "no reviewed SHA-256 for the archives of release ${TAG} of ${REPO} \
(the pin reviews ${REVIEWED_TAG:-no release}); refusing to install one unreviewed. Pin that \
release in pins/reprobuild.json, or set require-checksum: false to accept the release's own \
${CHECKSUM_FILE_NAME} (an integrity check, not a reviewed digest)."
  else
    log "WARNING: release ${TAG} has no reviewed SHA-256 and require-checksum is false; \
checking its archive against the release's own ${CHECKSUM_FILE_NAME} only."
  fi

  # ── Fetch the checksum manifest FIRST ──────────────────────────────────────
  #
  # Fetching it before the archive means an unverifiable release costs one small
  # request instead of a ~16 MB download we would then have to throw away.
  #
  # What it buys: SHA256SUMS is served from the same origin as the archive, so
  # it is an integrity check against truncation, a corrupted mirror, or a
  # partially-uploaded asset, not a reviewed record: whoever can replace the
  # archive can replace it too. The reviewed digest above is that record; this
  # manifest must still agree with it.
  local sums_path sums_code
  sums_path="${work}/${CHECKSUM_FILE_NAME}"
  sums_code="$(http_get "${sums_path}" "${base_url}/${CHECKSUM_FILE_NAME}")"

  if [ "${sums_code}" = "404" ]; then
    if [ -z "${version}" ]; then
      # Nothing else can say which archive to look for. This is also what a
      # release that does not exist (yet) answers, which is the routine case
      # for a pin whose prerelease has not been published.
      skip "release ${TAG} of ${REPO} publishes no ${CHECKSUM_FILE_NAME} (or does not exist), so no archive can be selected"
    fi
    if [ "${REQUIRE_CHECKSUM}" = "true" ]; then
      # Releases v0.1.0 .. v0.1.3 predate checksum publication, so this is the
      # expected outcome for them. Refusing to install unverified is the safe
      # default; `require-checksum: false` is the documented opt-out.
      skip "release ${TAG} publishes no ${CHECKSUM_FILE_NAME}, so its archives cannot be verified. \
Set require-checksum: false to install anyway (NOT recommended), or use a release cut by the \
current release workflow."
    fi
    log "WARNING: release ${TAG} publishes no ${CHECKSUM_FILE_NAME} and require-checksum is false; \
installing WITHOUT integrity verification."
    sums_path=""
  elif [ "${sums_code}" != "200" ]; then
    die "fetching ${CHECKSUM_FILE_NAME} from ${TAG} failed with HTTP ${sums_code}"
  fi

  if [ -n "${reviewed_sums}" ] && [ ! -s "${reviewed_sums}" ]; then
    die "the pin reviews release ${TAG} but records no SHA-256 for any of its archives \
(archives in pins/reprobuild.json); refusing to install from it. Record the digests the pins \
workflow published for it."
  fi

  if [ -z "${version}" ]; then
    # Called directly, not in `$(...)`: a skip() inside a command substitution
    # would exit only the subshell, and the ERR trap here would then turn the
    # routine "no archive for this platform" into a hard error. The reviewed
    # digests name the archive when there are any; SHA256SUMS is not asked.
    if [ -n "${reviewed_sums}" ]; then
      version_from_sums "${reviewed_sums}" "the pin's reviewed digests"
    else
      version_from_sums "${sums_path}"
    fi
    version="${SUMS_VERSION}"
  fi
  asset_name="reprobuild-${version}-${PLATFORM}-${ARCH}.${ARCHIVE_EXT}"
  log "want ${asset_name} from ${TAG}"

  local reviewed_digest=""
  if [ -n "${reviewed_sums}" ]; then
    reviewed_digest="$(digest_in "${reviewed_sums}" "${asset_name}")"
    if [ -z "${reviewed_digest}" ]; then
      # The pin reviews other platforms' archives of this release, not this
      # one: there is no reviewed prebuilt here, the routine fallback.
      skip "the pin records no reviewed SHA-256 for ${asset_name} of ${TAG} (no reviewed prebuilt binary for ${PLATFORM}-${ARCH})"
    fi
  fi

  # ── Fetch the archive ──────────────────────────────────────────────────────
  local archive_path archive_code
  archive_path="${work}/${asset_name}"
  archive_code="$(http_get "${archive_path}" "${base_url}/${asset_name}")"

  if [ "${archive_code}" = "404" ]; then
    skip "release ${TAG} has no asset ${asset_name} (no prebuilt binary for ${PLATFORM}-${ARCH})"
  elif [ "${archive_code}" != "200" ]; then
    die "downloading ${asset_name} failed with HTTP ${archive_code}"
  fi

  # ── Verify ─────────────────────────────────────────────────────────────────
  local actual=""
  if [ -n "${reviewed_digest}" ] || [ -n "${sums_path}" ]; then
    actual="$(sha256_of "${archive_path}")"
  fi
  # The reviewed digest decides, before anything is unpacked or run.
  if [ -n "${reviewed_digest}" ]; then
    if [ "${actual}" != "${reviewed_digest}" ]; then
      die "checksum MISMATCH for ${asset_name}: it is not the reviewed archive
        reviewed ${reviewed_digest}  (archives in pins/reprobuild.json)
        actual   ${actual}
        Refusing to install. Do NOT fall back to a source build for this -- the release no longer serves the archive the pin reviewed."
    fi
    log "sha256 matches the reviewed digest: ${actual}"
  fi
  if [ -n "${sums_path}" ]; then
    local expected
    # Match the exact asset name in column 2; `*name` and `name` forms both
    # appear depending on whether the producer used binary mode.
    expected="$(digest_in "${sums_path}" "${asset_name}")"
    if [ -z "${expected}" ]; then
      # The manifest exists but omits our archive. That means the release is
      # internally inconsistent — publish gating should make it impossible —
      # so treat it as an error rather than installing something unattested.
      die "${CHECKSUM_FILE_NAME} of ${TAG} contains no entry for ${asset_name}; refusing to install unverified"
    fi
    if [ "${actual}" != "${expected}" ]; then
      die "checksum MISMATCH for ${asset_name}
        expected ${expected}
        actual   ${actual}
        Refusing to install. Do NOT fall back to a source build for this — investigate the release."
    fi
    log "sha256 verified against ${CHECKSUM_FILE_NAME}: ${actual}"
  fi

  # ── Unpack ─────────────────────────────────────────────────────────────────
  #
  # Archives contain exactly one top-level directory `reprobuild-<v>-<p>-<a>/`
  # with sibling `bin/` and `lib/`. That adjacency is load-bearing: the CLI
  # dlopens its shim/runtime libraries relative to itself, so the tree is copied
  # wholesale rather than having `bin/*` scraped out of it.
  # Every unpack failure is routed through die() (exit 1). It must NOT be
  # allowed to surface the extractor's own status: `unzip` exits 3 on a corrupt
  # zip and 3 is the caller's "no prebuilt here, source-build quietly" signal,
  # so a corrupt Windows archive used to vanish into an unannounced fallback.
  local extract_dir pkg_dir
  extract_dir="${work}/x"
  mkdir -p "${extract_dir}"
  case "${ARCHIVE_EXT}" in
    tar.gz)
      tar -xzf "${archive_path}" -C "${extract_dir}" \
        || die "archive ${asset_name} could not be extracted (corrupt or truncated tar.gz)"
      ;;
    zip)
      if command -v unzip >/dev/null 2>&1; then
        # -o so a zip carrying duplicate entry names cannot block on unzip's
        # interactive "replace?" prompt; </dev/null for the same reason.
        unzip -q -o "${archive_path}" -d "${extract_dir}" </dev/null \
          || die "archive ${asset_name} could not be extracted (corrupt or truncated zip)"
      else
        # Not a bare `tar`: under Git Bash that is GNU tar; see zip_tar.
        local tar_bin tar_archive tar_dest
        tar_bin="$(zip_tar)" \
          || die "archive ${asset_name} cannot be extracted: no zip extractor found. Looked for unzip on PATH, \
a bsdtar at %SYSTEMROOT%\\System32\\tar.exe (SYSTEMROOT='${SYSTEMROOT:-}', WINDIR='${WINDIR:-}'), and a bsdtar/libarchive \
'bsdtar' or 'tar' on PATH; GNU tar cannot read zip archives."
        tar_archive="${archive_path}"
        tar_dest="${extract_dir}"
        # A native Windows tar.exe takes Windows paths; do not rely on MSYS's
        # argument conversion, which MSYS_NO_PATHCONV turns off.
        if command -v cygpath >/dev/null 2>&1; then
          tar_archive="$(cygpath -w "${archive_path}")" || die "cannot convert ${archive_path} to a Windows path"
          tar_dest="$(cygpath -w "${extract_dir}")" || die "cannot convert ${extract_dir} to a Windows path"
        fi
        "${tar_bin}" -xf "${tar_archive}" -C "${tar_dest}" </dev/null \
          || die "archive ${asset_name} could not be extracted (corrupt or truncated zip)"
      fi
      ;;
  esac

  # Select the package directory BY NAME rather than taking whatever `find`
  # happens to return first. An archive may legitimately unpack to more than
  # one top-level entry -- unzip, for instance, sanitises a `../../tmp/x` entry
  # into a local `tmp/` directory rather than rejecting it (verified) -- and
  # "first directory in filesystem order, must contain bin/" would then be
  # satisfiable by a directory the archive author chose.
  pkg_dir="${extract_dir}/reprobuild-${version}-${PLATFORM}-${ARCH}"
  if [ ! -d "${pkg_dir}" ]; then
    die "archive ${asset_name} does not contain the expected top-level directory \
reprobuild-${version}-${PLATFORM}-${ARCH}/ (found: $(find "${extract_dir}" -mindepth 1 -maxdepth 1 -exec basename {} \; 2>/dev/null | tr '\n' ' '))"
  fi
  [ -d "${pkg_dir}/bin" ] || die "archive ${asset_name} has no bin/ directory"

  # Refuse a tree containing a symlink that points outside itself; see
  # links_leaving_package above for how each link is judged.
  local pkg_phys bad_link
  pkg_phys="$(cd "${pkg_dir}" && pwd -P)" || die "cannot resolve ${pkg_dir}"
  bad_link="$(links_leaving_package "${pkg_dir}" "${pkg_phys}" | head -n 5 || true)"
  if [ -n "${bad_link}" ]; then
    die "archive ${asset_name} contains symlink(s) pointing outside the package; refusing to install:
${bad_link}"
  fi

  rm -rf "${INSTALL_DIR}"
  mkdir -p "$(dirname "${INSTALL_DIR}")"
  mv "${pkg_dir}" "${INSTALL_DIR}"

  local repro_bin="${INSTALL_DIR}/bin/repro"
  [ "${PLATFORM}" = "windows" ] && repro_bin="${repro_bin}.exe"
  [ -f "${repro_bin}" ] || die "installed tree has no ${repro_bin}"
  chmod +x "${INSTALL_DIR}/bin/"* 2>/dev/null || true

  # Prove the thing actually runs before declaring success. A downloaded archive
  # that cannot exec (missing loader, wrong arch, absent runtime library) should
  # fail here, loudly, rather than three steps later inside somebody's build.
  local actual_version
  if ! actual_version="$("${repro_bin}" --version)"; then
    die "installed ${repro_bin} does not execute (missing runtime dependency, or wrong architecture)"
  fi
  # Native Windows writes CRLF; remove only that terminal record delimiter.
  actual_version="${actual_version%$'\r'}"
  # Archive integrity and executable version are separate checks. A mislabeled
  # but checksum-valid archive must not silently satisfy a different SDK pin.
  if [ "${actual_version}" != "repro ${version}" ]; then
    die "requested release ${TAG}, but its CLI reports '${actual_version}'; refusing a different SDK"
  fi
  log "installed ${actual_version} from release ${TAG}"

  printf 'REPRO_BIN_DIR=%s\n' "${INSTALL_DIR}/bin"
}

main "$@"
