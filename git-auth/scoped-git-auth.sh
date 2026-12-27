#!/usr/bin/env bash
#
# scoped-git-auth.sh -- the one place in this repo that decides how a CI GitHub
# token is handed to git. SOURCE it; it defines functions and sets nothing on
# its own but SCOPED_GIT_AUTH_HELPER, the path of the helper it configures.
#
# WHY THIS IS SHARED
# ------------------
# `setup-nix` used to authenticate git with a global, URL-embedded, catch-all
# rewrite. That was replaced by an owner-scoped `http.<url>.extraHeader` carried
# in process-scoped git configuration (see setup-nix/configure-git-auth.sh for
# the full argument). The identical shape survived in `clone-siblings` and
# `clone-repo`, which build their clone URLs as
#
#     https://x-access-token:<token>@github.com/<owner>/<repo>.git
#
# and, for submodules, wrote that same rewrite into each clone's `.git/config`.
# That is the same three defects at a different scope:
#
#   1. THE TOKEN ENDS UP IN URLs. It reaches `git-remote-https`'s argv (readable
#      in /proc on a shared runner), is written verbatim into the `.git/config`
#      of every clone and of every submodule the rewrite touched, and is echoed
#      by git's own "unable to access 'https://x-access-token:...@github.com/...'"
#      failure text.
#   2. PERSISTENCE. Those `.git/config` copies outlive the step. Sibling clones
#      sit next to the workspace, get archived as artifacts, and on the
#      self-hosted runners in this org survive into the next job.
#   3. BREADTH. `insteadOf "https://github.com/"` in a clone's `.git/config`
#      catches every github.com URL that clone ever fetches -- including its
#      third-party submodules and anything a build tool resolves from inside it.
#
# Keeping the two copies in sync by hand is how the `setup-nix` fix came to be
# only two-thirds of a fix. So the scope lives here, once, and every caller --
# `setup-nix`, `clone-siblings`, `clone-repo` -- derives it from this file.
#
# WHAT A CALLER GETS
# ------------------
#   scoped_git_auth_build   Derive the scope + credential. Sets the array
#                           SCOPED_GIT_AUTH_PAIRS (KEY VALUE KEY VALUE ...) and
#                           SCOPED_GIT_AUTH_SCOPES (the URL prefixes covered).
#                           First evicts stale credential headers from the
#                           runner's persistent global git config files (see
#                           scoped_git_auth_evict_stale_home_headers): that is
#                           its only effect outside this shell.
#   scoped_git_auth_export  Export SCOPED_GIT_AUTH_PAIRS into THIS process as
#                           GIT_CONFIG_COUNT/KEY_n/VALUE_n, on top of whatever
#                           was already there: unrelated entries are kept, an
#                           inherited header for a covered URL is REPLACED (two
#                           would be a 400). Nothing touches disk; child
#                           processes (including `git submodule update
#                           --recursive`) inherit it, and nothing else does.
#   scoped_git_auth_emit    Removed; it refuses. It installed a credential
#                           for every later step of the job (a token file and
#                           GIT_CONFIG_* in `$GITHUB_ENV`). See "NO JOB-SCOPED
#                           CREDENTIAL" below.
#   scoped_git_auth_with_global  Run a command through a private temporary
#                           GIT_CONFIG_GLOBAL file, then remove it. This is for
#                           tools such as Repro that scrub numbered config. It
#                           carries the helper, pointed at a token file in the
#                           same private directory.
#
# THE HELPER SHAPE (scoped_git_auth_with_global)
# -----------------------------------------------
# For each covered URL prefix the configuration carries
#
#     http.<scope>.extraHeader =                    (reset: no preemptive header)
#     credential.<scope>.helper =                   (reset: no inherited helper)
#     credential.<scope>.helper = !/bin/sh '<this dir>/git-credential-job-token.sh' '<credential dir>'
#
# Git sends the request without credentials, GitHub answers a private
# repository with a 401 challenge, Git runs the helper and retries; a public
# repository is fetched anonymously. Both resets are load-bearing. An empty
# `credential.<url>.helper` clears every helper configured before it, so a
# runner's own helper (Git Credential Manager, `gh auth setup-git`, a
# `~/.git-credentials` store) cannot answer for the scope; an empty
# `http.<url>.extraHeader` clears the headers Git would otherwise send
# preemptively for it, such as the `http.https://github.com/.extraheader`
# `actions/checkout` persists into a checkout. Both forms are documented: an
# empty helper value in
# https://git-scm.com/docs/gitcredentials#_configuration_options and an empty
# extraHeader in https://git-scm.com/docs/git-config#Documentation/git-config.txt-httpextraHeader.
#
# HOW GIT SCOPES IT. Git selects `credential.<url>.*` entries with the same
# URL matcher as `http.<url>.*`: scheme, host and port exactly, and the path as
# a prefix that breaks on `/`, so `credential.https://github.com/<owner>/.helper`
# answers for that owner's repositories and for no other owner's, without
# `useHttpPath`. Measured against git 2.54 by the contract suites.
#
# The token file is mode 600 in a mode-700 directory that lives no longer than
# the command (scoped_git_auth_with_global removes it).
#
# NO JOB-SCOPED CREDENTIAL. This configuration used to be installed for every
# later step of the job (scoped_git_auth_emit, from setup-nix and the
# setup-dev-env credential broker), with the token in
# `$MCL_JOB_CREDENTIALS_DIR/git-token`. Every later step -- the repository's
# own build code -- could read it. Nothing installs it now.
#
# Environment read by scoped_git_auth_build:
#   GH_TOKEN                  The token. Empty/unset => no credential is derived
#                             at all (public clones still work); this is not an
#                             error, because several callers accept an empty
#                             token and clone only public repositories.
#   TOKEN_OWNERS              Whitespace/newline-separated GitHub owners the
#                             token is scoped to. Default: metacraft-labs.
#   EXTRA_TOKEN_URL_PREFIXES  Whitespace/newline-separated extra https URL
#                             prefixes to cover (e.g. one private repo in
#                             another org, authenticated by a per-repo secret).
#   SCOPED_GIT_AUTH_REWRITES  "1" to also emit the credential-FREE ssh->https
#                             `url.*.insteadOf` rewrites as process
#                             configuration. Callers that clone submodules want
#                             this; `setup-nix` does not, because it writes the
#                             same rewrites to `--global` for its own reasons.
#   GIT_AUTH_URL_BASE         The https base the scope is built on. Defaults to
#                             https://github.com/ and is overridden ONLY by the
#                             contract suite, which points it at a local
#                             authenticating git server so the assertions can
#                             observe the credential on the wire instead of
#                             asking git's matchers what they believe.
#
# THIS FILE NEVER PRINTS A CREDENTIAL, in any form: not the token, not the
# base64 blob, not a redacted prefix of either. The only place the derived blob
# is emitted is as the payload of a `::add-mask::` workflow command, which the
# runner consumes and replaces with `***`, and only when a caller asks for it.
#
# Contract suites: ./authenticated-clone-test.sh
# and ./test-private-global-config.py, and ../setup-nix/configure-git-auth-test.sh.

# The helper this file configures, as an absolute path Git can run. Computed
# once, when the file is sourced, from where the file itself lives: the action
# checkout that sourced it stays in place for the rest of the job. On Windows
# the step's bash is MSYS; `pwd -W` gives the `D:/a/...` form that both that
# shell and the MSYS sh Git for Windows runs helpers with accept. Elsewhere
# `pwd -W` is not an option and plain `pwd` answers.
_scoped_git_auth_source="${BASH_SOURCE[0]:-}"
case "$_scoped_git_auth_source" in
*/*) _scoped_git_auth_source="${_scoped_git_auth_source%/*}" ;;
*) _scoped_git_auth_source=. ;;
esac
SCOPED_GIT_AUTH_HELPER="$(CDPATH='' cd -- "$_scoped_git_auth_source" && { pwd -W 2>/dev/null || pwd; })/git-credential-job-token.sh"
unset _scoped_git_auth_source

# `scoped_git_auth_b64 <ascii>` -- base64, via coreutils when it is there and in
# pure bash when it is not.
#
# The fallback is not defensive programming for its own sake: `clone-siblings`
# runs on hosts where the step's PATH is whatever the self-hosted runner's
# service environment provides, and this repo's own code already avoids
# awk/sed/grep/cat for that reason. A credential helper that silently produces
# an empty string because `base64` was missing would unauthenticate every
# private clone in the job while reporting success, so there is no acceptable
# failure mode here other than "always works".
#
# Input is ASCII (`x-access-token:<token>`); no binary handling is needed.
scoped_git_auth_b64() {
  local input="$1" out
  if command -v base64 >/dev/null 2>&1; then
    out="$(printf '%s' "$input" | base64)"
    # `base64` line-wraps at 76 columns; the encoding of a typical
    # `x-access-token:ghs_...` is right at that boundary, so this is load
    # bearing and not hygiene. Pure-bash strip: no `tr` either.
    out="${out//$'\n'/}"
    out="${out//$'\r'/}"
    printf '%s' "$out"
    return 0
  fi

  local alphabet="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  local i n c1 c2 c3 trip
  out=""
  for ((i = 0; i < ${#input}; i += 3)); do
    printf -v c1 '%d' "'${input:i:1}"
    c2=0
    c3=0
    n=1
    if [[ $((i + 1)) -lt ${#input} ]]; then
      printf -v c2 '%d' "'${input:i+1:1}"
      n=2
    fi
    if [[ $((i + 2)) -lt ${#input} ]]; then
      printf -v c3 '%d' "'${input:i+2:1}"
      n=3
    fi
    trip=$(((c1 << 16) | (c2 << 8) | c3))
    out+="${alphabet:$(((trip >> 18) & 63)):1}"
    out+="${alphabet:$(((trip >> 12) & 63)):1}"
    if [[ $n -ge 2 ]]; then out+="${alphabet:$(((trip >> 6) & 63)):1}"; else out+="="; fi
    if [[ $n -ge 3 ]]; then out+="${alphabet:$((trip & 63)):1}"; else out+="="; fi
  done
  printf '%s' "$out"
}

# `scoped_git_auth_evict_stale_home_headers <url-base>` -- remove every
# `http.<url>.extraHeader` whose <url> lies under <url-base> from the runner's
# PERSISTENT global git config files.
#
# WHY. Self-hosted runners in this org reuse their home directories across
# jobs, and some carry a `http.https://github.com/<owner>/.extraheader` in
# `~/.gitconfig` that an earlier job left there, holding that job's long-expired
# token. (This file never writes one there -- it hands the credential to git
# through process-scoped config -- but something on those runners does, and
# until that is found every entry point has to assume the poison can come
# back.) Git combines `http.<url>.*`
# from every config source, so that stale key is in effect for every job that
# runs on the host afterwards, in one of two ways:
#
#   * SAME URL as the scope built below: `extraHeader` is multi-valued, so git
#     sends BOTH headers and GitHub refuses the request with
#     `remote: Duplicate header: "Authorization"` / HTTP 400. Measured on
#     m3-mcl-006 (codetracer-snapshot-codecs job 131621245984,
#     codetracer-image-diff job 131623808481).
#   * A NARROWER URL: git uses the longest matching prefix only, so the stale
#     header REPLACES the fresh one, GitHub answers 401, and git reports
#     `could not read Username` (m3-mcl-005, job 131544370486).
#
# An extraheader in a home directory reused across jobs is never legitimate --
# it is a minted token outliving the job that minted it -- so it is removed
# whether or not this run installs a credential.
#
# WHICH FILES, AND WHY BY PATH. Git reads two global files, `~/.gitconfig` and
# `${XDG_CONFIG_HOME:-~/.config}/git/config`, and both are edited by path.
# `git config --global` writes to only ONE of them (and to `$GIT_CONFIG_GLOBAL`
# when that is set), so an `--unset --global` can report success while the
# offending file is left untouched. `$GIT_CONFIG_GLOBAL` itself is not edited:
# a file a caller named for this process is not the runner's persistent home.
#
# WHAT IS LEFT ALONE. Any key that is not an extraheader; any extraheader
# outside <url-base> (another host, or a bare `http.extraHeader`); and the
# section itself while anything else is still in it -- removing the whole
# `[http "<url>"]` section would also drop, say, its `sslVerify`.
#
# Key NAMES and counts are logged to stderr, and only when something was found.
# Values are never read into a variable, let alone printed: they hold tokens.
#
# Pure bash plus git. `grep`/`sed` are not on PATH in a raw `run:` step on the
# nix-darwin runners, and bash may be 3.2 there, hence `nocasematch` (3.1+)
# rather than `${var,,}` (4.0+).
scoped_git_auth_evict_stale_home_headers() {
  local base="${1%/}" home="${HOME:-}" cfg key k2 url sub other removed left seen
  local nocase_was_set=0
  [[ -n $home ]] || return 0
  shopt -q nocasematch && nocase_was_set=1
  shopt -s nocasematch
  for cfg in "$home/.gitconfig" "${XDG_CONFIG_HOME:-$home/.config}/git/config"; do
    [[ -f $cfg ]] || continue
    removed=0
    left=0
    seen=$'\n'
    # `--name-only` lists section and variable names lower-cased and the
    # subsection (the URL) as written; `--null` keeps a URL containing a
    # newline from splitting into two bogus names.
    while IFS= read -r -d '' key; do
      case "$key" in
      http.*.extraheader) ;;
      *) continue ;;
      esac
      url="${key#http.}"
      url="${url%.*}"
      # Host and scheme compare case-insensitively, as git's URL normaliser
      # does. `<base>` alone (no trailing slash) also matches every repo.
      case "$url" in
      "$base" | "$base"/*) ;;
      *) continue ;;
      esac
      # A multi-valued key is listed once per value; `--unset-all` took them all.
      case "$seen" in *$'\n'"$key"$'\n'*) continue ;; esac
      seen+="$key"$'\n'
      if git config --file "$cfg" --unset-all "$key" 2>/dev/null; then
        removed=$((removed + 1))
        echo "scoped-git-auth: removed stale '$key' from $cfg (value withheld)" >&2
      else
        echo "scoped-git-auth: WARNING could not remove stale '$key' from $cfg" >&2
      fi
      # Drop the now-empty `[http "<url>"]` section, and only if it is empty.
      sub="http.${url}."
      other=0
      while IFS= read -r -d '' k2; do
        [[ ${k2:0:${#sub}} == "$sub" ]] && other=1 && break
      done < <(git config --file "$cfg" --list --name-only --null 2>/dev/null || true)
      [[ $other == 0 ]] &&
        { git config --file "$cfg" --remove-section "http.${url}" 2>/dev/null || true; }
    done < <(git config --file "$cfg" --list --name-only --null 2>/dev/null || true)
    [[ $removed == 0 ]] && continue
    # Recount from the file. An `--unset` that silently did nothing reads
    # exactly like one that worked, so the result is checked, not assumed.
    while IFS= read -r -d '' key; do
      case "$key" in
      http.*.extraheader) ;;
      *) continue ;;
      esac
      url="${key#http.}"
      url="${url%.*}"
      case "$url" in "$base" | "$base"/*) left=$((left + 1)) ;; esac
    done < <(git config --file "$cfg" --list --name-only --null 2>/dev/null || true)
    echo "scoped-git-auth: evicted ${removed} stale credential header(s) from $cfg; ${left} left" >&2
    [[ $left == 0 ]] ||
      echo "scoped-git-auth: WARNING ${left} stale credential header(s) survived in $cfg" >&2
  done
  [[ $nocase_was_set == 1 ]] || shopt -u nocasematch
  return 0
}

# `scoped_git_auth_build` -- derive the scope and the credential pairs.
scoped_git_auth_build() {
  local url_base="${GIT_AUTH_URL_BASE:-https://github.com/}"
  # The base is a TEST knob and is constrained to be one. Left unconstrained it
  # would be a way to point every clone -- and the credential scoped to it --
  # at an arbitrary host by setting one environment variable, which is a
  # strictly worse hole than the one this file exists to close. Anything that
  # is not github.com must be loopback.
  case "$url_base" in
  https://github.com/) ;;
  http://127.0.0.1:*/ | http://localhost:*/) ;;
  *)
    echo "scoped-git-auth: GIT_AUTH_URL_BASE must be https://github.com/ or a loopback address (got '$url_base')" >&2
    return 2
    ;;
  esac
  # Before anything that could hand git a credential -- and before the no-token
  # early return too, because a stale header breaks a public clone as surely as
  # a private one (GitHub answers a bad credential with 401 even on a public
  # repository). Every entry point in this repo that runs git with the job's
  # credential calls this function first, so this is the one place that covers
  # all of them; scoped_git_auth_with_global's private GIT_CONFIG_GLOBAL already
  # hides these files from its own command, and the eviction then simply
  # cleans the host for the next job.
  scoped_git_auth_evict_stale_home_headers "$url_base"
  local owners="${TOKEN_OWNERS:-metacraft-labs}"
  local extra="${EXTRA_TOKEN_URL_PREFIXES:-}"
  local _owner _prefix

  SCOPED_GIT_AUTH_SCOPES=()
  SCOPED_GIT_AUTH_PAIRS=()

  # The credential-free scheme rewrites. `.gitmodules` in this org's repos
  # spells submodule URLs in all three styles, and a rewrite is the only thing
  # that turns the ssh spellings into something an https credential can
  # authenticate. They carry no credential, so a caller that persists them
  # persists nothing sensitive.
  #
  # These apply to submodule URLs even after `git submodule init` has copied
  # them from `.gitmodules` into `.git/config`: git applies `insteadOf` when it
  # USES a URL, not when it records one. Both actions previously claimed the
  # opposite in a comment and carried a per-submodule token rewrite to work
  # around it; the contract suite pins the real behaviour.
  if [[ ${SCOPED_GIT_AUTH_REWRITES:-0} == 1 ]]; then
    SCOPED_GIT_AUTH_PAIRS+=("url.${url_base}.insteadOf" "git@github.com:")
    SCOPED_GIT_AUTH_PAIRS+=("url.${url_base}.insteadOf" "ssh://git@github.com/")
  fi

  for _owner in $owners; do
    [[ -z $_owner ]] && continue
    # The trailing slash is for readability only, and it is worth being exact
    # about why: git breaks its `http.<url>.*` path match on `/`, so
    # `<base><owner>` already fails to match `<base><owner>-evil/x`. The
    # boundary is git's, not ours -- do not "harden" it here with a manual
    # check, and do not assume dropping the slash would open it.
    SCOPED_GIT_AUTH_SCOPES+=("${url_base}${_owner}/")
  done
  for _prefix in $extra; do
    [[ -z $_prefix ]] && continue
    case "$_prefix" in
    https://*) ;;
    # Plaintext http is accepted for LOOPBACK only, and exists so the
    # contract suite can point a scope at its own local git server and watch
    # the credential arrive on the wire. Any other http:// prefix would put
    # a live App token on an unencrypted connection, so it is refused with
    # everything else that is not https.
    http://127.0.0.1:* | http://localhost:*) ;;
    *)
      echo "scoped-git-auth: extra-token-url-prefixes entry '$_prefix' is not an https:// URL" >&2
      return 2
      ;;
    esac
    SCOPED_GIT_AUTH_SCOPES+=("$_prefix")
  done

  # No token: the caller clones public repositories only. The rewrites (if
  # requested) still stand; there is simply no credential to scope.
  if [[ -z ${GH_TOKEN:-} ]]; then
    SCOPED_GIT_AUTH_SCOPES=()
    return 0
  fi

  if [[ ${#SCOPED_GIT_AUTH_SCOPES[@]} -eq 0 ]]; then
    echo "scoped-git-auth: a token was supplied but no scope (token-owner and extra-token-url-prefixes are both empty)" >&2
    return 2
  fi

  # Basic auth with the App token as the password -- exactly what
  # `x-access-token:<token>@` encoded positionally in the URL. Same credential,
  # carried in a header instead of a URL.
  local blob
  blob="$(scoped_git_auth_b64 "$(printf 'x-access-token:%s' "$GH_TOKEN")")"
  if [[ ${SCOPED_GIT_AUTH_MASK:-0} == 1 ]]; then
    printf '::add-mask::%s\n' "$blob"
  fi
  local _scope
  for _scope in "${SCOPED_GIT_AUTH_SCOPES[@]}"; do
    SCOPED_GIT_AUTH_PAIRS+=("http.${_scope}.extraHeader" "AUTHORIZATION: basic ${blob}")
  done
  return 0
}

# `_scoped_git_auth_is_credential_key <key>` -- true when <key> names an
# `http.<url>.extraHeader`, compared the way git compares it: the section and
# variable names case-insensitively. (The URL is compared case-insensitively
# too; its scheme and host are, to git, and a path spelled in two cases is not
# a distinction anything in this org relies on.) Pure bash 3.2: `nocasematch`,
# restored afterwards, rather than `${var,,}`.
_scoped_git_auth_is_credential_key() {
  local rc=1 nocase_was_set=0
  shopt -q nocasematch && nocase_was_set=1
  shopt -s nocasematch
  [[ $1 == http.*.extraheader ]] && rc=0
  [[ $nocase_was_set == 1 ]] || shopt -u nocasematch
  return "$rc"
}

# `_scoped_git_auth_same_key <a> <b>` -- the two keys are the same git key,
# compared case-insensitively (see above).
_scoped_git_auth_same_key() {
  local rc=1 nocase_was_set=0
  shopt -q nocasematch && nocase_was_set=1
  shopt -s nocasematch
  [[ $1 == "$2" ]] && rc=0
  [[ $nocase_was_set == 1 ]] || shopt -u nocasematch
  return "$rc"
}

# `_scoped_git_auth_is_helper_key <key>` -- true when <key> names a
# `credential.<url>.helper`, compared as git compares it (see above).
_scoped_git_auth_is_helper_key() {
  local rc=1 nocase_was_set=0
  shopt -q nocasematch && nocase_was_set=1
  shopt -s nocasematch
  [[ $1 == credential.*.helper ]] && rc=0
  [[ $nocase_was_set == 1 ]] || shopt -u nocasematch
  return "$rc"
}

# `_scoped_git_auth_for_git <path>` -- <path> spelled for a helper command
# line: backslashes become forward slashes. A Windows runner hands out
# `D:\a\_temp`; the MSYS sh Git for Windows runs helpers with, Node and Git all
# accept `D:/a/_temp`, and a backslash is one less thing to quote.
_scoped_git_auth_for_git() {
  printf '%s' "${1//\\//}"
}

# `scoped_git_auth_write_git_token <dir> <token>` -- replace `<dir>/git-token`
# atomically: the token goes into a new mode-600 file in the same directory,
# which is then renamed over the old one, so the helper reads the old token or
# the new one and never part of either. `set -C` makes the temporary file's
# creation exclusive without mktemp.
scoped_git_auth_write_git_token() {
  local dir="$1" token="$2" tmp
  case "$token" in
  '' | *[[:space:]]*)
    echo "scoped-git-auth: refusing an empty or malformed token" >&2
    return 2
    ;;
  esac
  tmp="$dir/.git-token.$$.${RANDOM}${RANDOM}"
  (umask 077 && set -C && printf '%s\n' "$token" >"$tmp") || {
    echo "scoped-git-auth: cannot write the job's Git token file in '$dir'" >&2
    return 2
  }
  mv -f -- "$tmp" "$dir/git-token" || {
    rm -f -- "$tmp"
    echo "scoped-git-auth: cannot install the job's Git token file in '$dir'" >&2
    return 2
  }
}

# `_scoped_git_auth_helper_pairs <dir>` -- set _SGA_HELPER_PAIRS to the
# credential-free pairs that route every covered scope to the helper reading
# `<dir>/git-token`: SCOPED_GIT_AUTH_PAIRS without its headers (that is, the
# scheme rewrites when they were asked for), then per scope a header reset, a
# helper reset and the helper. See "THE HELPER SHAPE" above.
_scoped_git_auth_helper_pairs() {
  local dir="$1" i command _scope
  command="!/bin/sh '${SCOPED_GIT_AUTH_HELPER}' '${dir}'"
  case "$SCOPED_GIT_AUTH_HELPER" in
  *"'"* | *$'\n'*)
    echo "scoped-git-auth: the helper path '$SCOPED_GIT_AUTH_HELPER' contains a quote or a newline" >&2
    return 2
    ;;
  esac
  _SGA_HELPER_PAIRS=()
  [[ -n ${SCOPED_GIT_AUTH_PAIRS[*]+set} ]] || SCOPED_GIT_AUTH_PAIRS=()
  for ((i = 0; i < ${#SCOPED_GIT_AUTH_PAIRS[@]}; i += 2)); do
    _scoped_git_auth_is_credential_key "${SCOPED_GIT_AUTH_PAIRS[i]}" && continue
    _SGA_HELPER_PAIRS+=("${SCOPED_GIT_AUTH_PAIRS[i]}" "${SCOPED_GIT_AUTH_PAIRS[i + 1]}")
  done
  for _scope in ${SCOPED_GIT_AUTH_SCOPES[@]+"${SCOPED_GIT_AUTH_SCOPES[@]}"}; do
    _SGA_HELPER_PAIRS+=("http.${_scope}.extraHeader" "")
    _SGA_HELPER_PAIRS+=("credential.${_scope}.helper" "")
    _SGA_HELPER_PAIRS+=("credential.${_scope}.helper" "$command")
  done
}

# `_scoped_git_auth_merge` -- the numbered configuration this process should
# carry once SCOPED_GIT_AUTH_PAIRS is installed over what it already carries.
# Sets _SGA_KEYS/_SGA_VALUES (dense, index = position) and _SGA_N. Reads the
# environment; changes nothing in it.
#
# THE RULE FOR A CREDENTIAL HEADER IS REPLACE, NOT APPEND. `extraHeader` is
# multi-valued: two entries for the same URL make git send two `Authorization`
# headers, and GitHub refuses the request (`remote: Duplicate header:
# "Authorization"`, HTTP 400). An earlier step routinely leaves such an entry
# in the job environment -- a caller's own `$GITHUB_ENV`, or older revisions of
# setup-nix -- and a later step routinely holds a DIFFERENT token for the same
# scope. Skipping only exact duplicates, as this used to, is therefore not
# enough: the values differ, both were kept, and every clone in the step was
# refused. So an inherited header at a URL this call covers is overwritten in
# place with the caller's value -- the caller's credential is the one it chose
# for this work -- and any further copies of that key are dropped.
#
# EVERYTHING ELSE IS KEPT, in order. Unrelated entries (an extraHeader for a
# URL this call does not cover, `core.longpaths`, `url.*.insteadOf`) keep their
# values and their relative order; indices shift down only when a duplicate
# header is dropped. Non-credential pairs keep the previous rule: an exact
# duplicate is skipped, anything else is appended (a later single-valued entry
# wins in git, and `insteadOf` is legitimately multi-valued).
#
# A `credential.<url>.helper` IS REPLACED AS A GROUP. The key is multi-valued
# and its values are an ordered list (an empty value, then the helper), so the
# first time the incoming pairs name such a key every inherited entry for it
# is dropped and the incoming values are appended in order. A second emit in
# the same job (setup-nix run twice) therefore leaves one
# reset and one helper per scope, not two of each.
#
# A numbered entry whose key is unset or empty is dropped: git refuses the
# whole environment over one (`missing config key GIT_CONFIG_KEY_n`), so
# carrying it forward would break every later git invocation.
#
# Values are only ever copied between variables; nothing here prints one.
_scoped_git_auth_merge() {
  local n="${GIT_CONFIG_COUNT:-0}" i j k key value kn vn found have purged=$'\n'
  local -a keys=() values=()
  _SGA_KEYS=()
  _SGA_VALUES=()
  _SGA_N=0
  [[ $n =~ ^[0-9]+$ ]] || n=0
  for ((j = 0; j < n; j++)); do
    kn="GIT_CONFIG_KEY_${j}"
    vn="GIT_CONFIG_VALUE_${j}"
    [[ -n ${!kn-} ]] || continue
    _SGA_KEYS[_SGA_N]="${!kn}"
    _SGA_VALUES[_SGA_N]="${!vn-}"
    _SGA_N=$((_SGA_N + 1))
  done

  for ((i = 0; i < ${#SCOPED_GIT_AUTH_PAIRS[@]}; i += 2)); do
    key="${SCOPED_GIT_AUTH_PAIRS[i]}"
    value="${SCOPED_GIT_AUTH_PAIRS[i + 1]}"
    if _scoped_git_auth_is_credential_key "$key"; then
      # Rebuild: the first entry for this key takes the new value where it
      # stands, later ones are dropped, the rest is copied through.
      keys=()
      values=()
      k=0
      found=0
      for ((j = 0; j < _SGA_N; j++)); do
        if _scoped_git_auth_same_key "${_SGA_KEYS[j]}" "$key"; then
          [[ $found == 1 ]] && continue
          found=1
          keys[k]="${_SGA_KEYS[j]}"
          values[k]="$value"
        else
          keys[k]="${_SGA_KEYS[j]}"
          values[k]="${_SGA_VALUES[j]}"
        fi
        k=$((k + 1))
      done
      if [[ $found == 0 ]]; then
        keys[k]="$key"
        values[k]="$value"
        k=$((k + 1))
      fi
      _SGA_KEYS=()
      _SGA_VALUES=()
      for ((j = 0; j < k; j++)); do
        _SGA_KEYS[j]="${keys[j]}"
        _SGA_VALUES[j]="${values[j]}"
      done
      _SGA_N=$k
      continue
    fi
    if _scoped_git_auth_is_helper_key "$key"; then
      # Drop the inherited entries for this key once, then append in order.
      case "$purged" in *$'\n'"$key"$'\n'*) ;; *)
        purged+="$key"$'\n'
        keys=()
        values=()
        k=0
        for ((j = 0; j < _SGA_N; j++)); do
          _scoped_git_auth_same_key "${_SGA_KEYS[j]}" "$key" && continue
          keys[k]="${_SGA_KEYS[j]}"
          values[k]="${_SGA_VALUES[j]}"
          k=$((k + 1))
        done
        _SGA_KEYS=()
        _SGA_VALUES=()
        for ((j = 0; j < k; j++)); do
          _SGA_KEYS[j]="${keys[j]}"
          _SGA_VALUES[j]="${values[j]}"
        done
        _SGA_N=$k
        ;;
      esac
      _SGA_KEYS[_SGA_N]="$key"
      _SGA_VALUES[_SGA_N]="$value"
      _SGA_N=$((_SGA_N + 1))
      continue
    fi
    have=0
    for ((j = 0; j < _SGA_N; j++)); do
      if [[ ${_SGA_KEYS[j]} == "$key" && ${_SGA_VALUES[j]} == "$value" ]]; then
        have=1
        break
      fi
    done
    [[ $have == 1 ]] && continue
    _SGA_KEYS[_SGA_N]="$key"
    _SGA_VALUES[_SGA_N]="$value"
    _SGA_N=$((_SGA_N + 1))
  done
}

# `scoped_git_auth_export` -- install SCOPED_GIT_AUTH_PAIRS into this process's
# environment as git's numbered configuration, on top of whatever is already
# there (see _scoped_git_auth_merge for exactly how).
#
# Not renumbering from zero is not politeness. A caller may run after
# `setup-nix` has already put its own `GIT_CONFIG_COUNT` into the job
# environment; discarding it would silently drop that configuration for every
# later step of the job. But a credential header for a URL this call covers is
# REPLACED, never added beside the inherited one: two values for one
# `http.<url>.extraHeader` make git send two `Authorization` headers, which
# GitHub refuses with HTTP 400.
scoped_git_auth_export() {
  local old="${GIT_CONFIG_COUNT:-0}" j

  _scoped_git_auth_merge
  # Indirect assignment (`printf -v`) rather than a nameref: GitHub's macOS
  # runner images ship bash 3.2, `declare -n` needs 4.3, and `setup-nix`
  # deliberately supports those runners.
  for ((j = 0; j < _SGA_N; j++)); do
    printf -v "GIT_CONFIG_KEY_${j}" '%s' "${_SGA_KEYS[j]}"
    printf -v "GIT_CONFIG_VALUE_${j}" '%s' "${_SGA_VALUES[j]}"
    export "GIT_CONFIG_KEY_${j}" "GIT_CONFIG_VALUE_${j}"
  done
  # Entries past the new count are ignored by git; unset them anyway so a
  # dropped duplicate's value does not linger in every child's environment.
  [[ $old =~ ^[0-9]+$ ]] || old=0
  for ((j = _SGA_N; j < old; j++)); do
    unset "GIT_CONFIG_KEY_${j}" "GIT_CONFIG_VALUE_${j}"
  done
  _SGA_KEYS=()
  _SGA_VALUES=()

  export GIT_CONFIG_COUNT="$_SGA_N"
  # Without a URL-embedded credential a misconfigured scope would block on an
  # interactive prompt instead of failing; make it fail.
  export GIT_TERMINAL_PROMPT=0
}

# Clear invocation configuration only inside the private command subshell.
# It must not override the scoped file or seed the shared deduplication step.
_scoped_git_auth_clear_invocation_config() {
  local key
  for key in "${!GIT_CONFIG_@}"; do
    case "$key" in GIT_CONFIG_COUNT|GIT_CONFIG_PARAMETERS|GIT_CONFIG_KEY_*|GIT_CONFIG_VALUE_*) unset "$key" ;; esac
  done
  unset GIT_CONFIG
}

# Run a command with the job's credential shape through Git's supported global
# configuration channel. Repro deliberately scrubs numbered invocation config
# before cross-repository Git calls; GIT_CONFIG_GLOBAL survives that boundary.
#
# The private file carries the helper configuration described in "THE HELPER
# SHAPE" above -- per scope a header reset, a helper reset and the helper. So
# a tool that runs Git itself (Repro, and anything it starts) gets
# the same 401-then-helper flow as every other Git in the job. The helper
# reads a `git-token` file in the same private directory as the
# configuration, holding GH_TOKEN for this command only; that file lives no
# longer than the command.
#
# The token exists only in a mode-600 file in a mode-700 directory: never in a
# checkout, a persistent global config, a URL, the config file or a
# subprocess argument.
scoped_git_auth_with_global() (
  # A caller's xtrace must not echo anything derived from the token.
  case $- in *x*) set +x ;; esac
  local scratch config key scope value section attribute i
  scratch="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/repro-git-auth.XXXXXXXX")" || return
  config="${scratch}/config"
  trap 'rm -f -- "$config" "$scratch/git-token"; rmdir -- "$scratch"' EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM

  SCOPED_GIT_AUTH_REWRITES=1 scoped_git_auth_build || return
  scoped_git_auth_report
  _SGA_HELPER_PAIRS=()
  if [[ -n ${SCOPED_GIT_AUTH_SCOPES[*]+set} && ${#SCOPED_GIT_AUTH_SCOPES[@]} -gt 0 ]]; then
    chmod 700 "$scratch" 2>/dev/null || :
    scoped_git_auth_write_git_token "$scratch" "$GH_TOKEN" || return
    _scoped_git_auth_helper_pairs "$(_scoped_git_auth_for_git "$scratch")" || return
  else
    # No token: only the credential-free scheme rewrites.
    for ((i = 0; i < ${#SCOPED_GIT_AUTH_PAIRS[@]}; i += 2)); do
      _SGA_HELPER_PAIRS+=("${SCOPED_GIT_AUTH_PAIRS[i]}" "${SCOPED_GIT_AUTH_PAIRS[i + 1]}")
    done
  fi
  (
    umask 077
    set -C
    {
      # Do not let a runner's persistent helper save a credential or answer
      # for a URL outside the scopes either.
      printf '[credential]\n\thelper =\n'
      # Match authenticated-clone's process-wide Windows Git path support.
      # Importing the runner's whole global config would also import credentials.
      printf '[core]\n\tlongpaths = true\n'
      for ((i = 0; i < ${#_SGA_HELPER_PAIRS[@]}; i += 2)); do
        key="${_SGA_HELPER_PAIRS[i]}"
        value="${_SGA_HELPER_PAIRS[i + 1]}"
        case "$key" in
          http.*.extraHeader)
            section=http; attribute=extraHeader
            scope="${key#http.}"; scope="${scope%.extraHeader}" ;;
          url.*.insteadOf)
            section=url; attribute=insteadOf
            scope="${key#url.}"; scope="${scope%.insteadOf}" ;;
          credential.*.helper)
            section=credential; attribute=helper
            scope="${key#credential.}"; scope="${scope%.helper}" ;;
          *) echo 'scoped-git-auth: unsupported private-config key' >&2; exit 2 ;;
        esac
        # Git quoted subsection/value escaping, without passing anything to
        # `git config` argv. Newlines cannot become injected config sections.
        scope="${scope//\\/\\\\}"; scope="${scope//\"/\\\"}"
        scope="${scope//$'\n'/\\n}"; scope="${scope//$'\t'/\\t}"; scope="${scope//$'\b'/\\b}"
        value="${value//\\/\\\\}"; value="${value//\"/\\\"}"
        value="${value//$'\n'/\\n}"; value="${value//$'\t'/\\t}"; value="${value//$'\b'/\\b}"
        printf '[%s "%s"]\n\t%s = "%s"\n' "$section" "$scope" "$attribute" "$value"
      done
    } >"$config"
  ) || return

  _scoped_git_auth_clear_invocation_config
  export GIT_CONFIG_GLOBAL="$config" GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
  "$@"
)

# `scoped_git_auth_emit` -- REMOVED. It installed a job-scoped credential:
# the token in `$MCL_JOB_CREDENTIALS_DIR/git-token` and a credential helper in
# GIT_CONFIG_* for `$GITHUB_ENV`, which every later step of the job could read.
# Nothing installs a credential for later steps now: a step that fetches
# private repositories uses scoped_git_auth_export (this step's processes
# only) or runs inside refresh-build-auth (`run:`). It refuses, loudly, so a
# caller that still uses it fails rather than running unauthenticated.
scoped_git_auth_emit() {
  echo "::error::scoped_git_auth_emit is removed: no credential is installed for later steps. Use scoped_git_auth_export in the step that fetches, or run the step inside refresh-build-auth (run:)." >&2
  return 2
}

# `scoped_git_auth_report` -- say what was covered, without saying with what.
scoped_git_auth_report() {
  local count=0 _scope
  for _scope in ${SCOPED_GIT_AUTH_SCOPES[@]+"${SCOPED_GIT_AUTH_SCOPES[@]}"}; do count=$((count + 1)); done
  if [[ $count -eq 0 ]]; then
    echo "scoped-git-auth: no token supplied; git is configured for public clones only."
    return 0
  fi
  echo "scoped-git-auth: git credential scoped to ${count} URL prefix(es):"
  for _scope in ${SCOPED_GIT_AUTH_SCOPES[@]+"${SCOPED_GIT_AUTH_SCOPES[@]}"}; do
    echo "  ${_scope}"
  done
}

# `scoped_git_auth_owner_of <owner/name>` -- the owner half of a `owner/name`
# repository spec, or empty when the spec has no owner.
scoped_git_auth_owner_of() {
  case "$1" in
  */*) printf '%s' "${1%%/*}" ;;
  *) printf '' ;;
  esac
}

# `scoped_git_auth_require_covered <what> <owner...>` -- fail loudly when an
# owner this job is about to clone from is not one the token is scoped to.
#
# THIS IS THE POINT OF THE FUNCTION, so it is worth stating plainly: before the
# credential was owner-scoped, a mismatch here was invisible -- the catch-all
# authenticated every github.com URL, so cloning `some-other-org/thing` worked by
# accident. It now fails, and it fails as a bare 403/404 from GitHub on a private
# repository, which reads as "the repo does not exist". That diagnostic has cost
# this org real hours. So the disagreement is detected here, by name, before the
# first fetch.
scoped_git_auth_require_covered() {
  local what="$1"
  shift
  local owners="${TOKEN_OWNERS:-metacraft-labs}"
  local bad=() _o _t found

  for _o in "$@"; do
    [[ -z $_o ]] && continue
    found=0
    for _t in $owners; do
      [[ $_o == "$_t" ]] && {
        found=1
        break
      }
    done
    [[ $found == 0 ]] && bad+=("$_o")
  done

  [[ ${#bad[@]} -eq 0 ]] && return 0

  echo "::error::${what} is configured to clone from GitHub owner(s) [${bad[*]}], but the CI token for this job is scoped to [${owners}]. These two must be changed together: the Git CLI credential is installed as an 'http.https://github.com/<owner>/.extraHeader', so a private repository under an owner outside that list is not authenticated and GitHub answers 404 -- indistinguishable from a typo in the repository name. Fix by adding the owner to the action's 'token-owner' input (it is whitespace-separated and accepts several), or by cloning from an owner already in it." >&2
  return 1
}
