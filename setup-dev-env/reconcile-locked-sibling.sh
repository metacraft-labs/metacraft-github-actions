#!/usr/bin/env bash
# Leftover locked siblings in CI are replaced, never adopted. Source this
# library; no globals. The lock remains authoritative.
locked_sibling_url() { # generated committed lock, selected name, exact revision
  local file=$1 name=$2 revision=$3 line deps="" entry body n r u found="" count=0
  local in_deps=0 item
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    if [ "$in_deps" = 1 ]; then
      # Multi-line layout: one inline table per line, `#` comments, `]` last.
      item=${line#"${line%%[![:space:]]*}"}
      case "$item" in '' | '#'*) continue ;; ']'*) in_deps=0; continue ;; esac
      item=${item%,}; deps=${deps:+$deps, }$item
      continue
    fi
    case "$line" in
    'deps = [') deps=""; in_deps=1 ;;
    'deps = ['*) deps=${line#deps = [} ;;
    esac
  done <"$file"
  deps=${deps%]}
  # Same generated inline-table grammar used by clone-siblings' committed reader.
  while [ -n "$deps" ]; do
    case "$deps" in '{ '*' }'*) ;; *) return 1 ;; esac
    entry=${deps%%" }"*}; body=${entry#"{ "}
    deps=${deps#"$entry }"}; deps=${deps#", "}
    n=$(locked_sibling_field "$body" name) || return 1
    [ "$n" = "$name" ] || continue
    r=$(locked_sibling_field "$body" revision) || return 1
    [ "$r" = "$revision" ] || return 1
    u=$(locked_sibling_field "$body" url) || return 1
    count=$((count + 1)); found=$u
  done
  [ "$count" = 1 ] && [ -n "$found" ] || return 1
  printf '%s\n' "$found"
}
locked_sibling_field() {
  local body=", $1" key=$2 rest
  case "$body" in *", $key = \""*) ;; *) return 1 ;; esac
  rest=${body#*", $key = \""}; printf '%s' "${rest%%\"*}"
}
locked_sibling_identity() {
  local url=$1
  case "$url" in
    https://github.com/*) url=${url#https://github.com/} ;;
    ssh://git@github.com/*) url=${url#ssh://git@github.com/} ;;
    git@github.com:*) url=${url#git@github.com:} ;;
    file:///*) printf '%s\n' "${url%/}"; return ;;
    *) return 1 ;;
  esac
  url=${url%/}; url=${url%.git}
  case "$url" in */*) ;; *) return 1 ;; esac
  case "$url" in *[!a-zA-Z0-9_./-]*|*../*|/*|*/*/*) return 1 ;; esac
  printf 'github.com/%s\n' "$url" | tr '[:upper:]' '[:lower:]'
}
locked_sibling_reason() { # constant category only; never configuration values
  printf 'setup-dev-env: locked sibling refusal reason=%s\n' "$1" >&2
}
# Git for a checkout `repro develop` made in this job: the repository's own
# fsmonitor, hooks, ext transport and proxy are overridden and replace refs
# are ignored, so reading HEAD runs nothing the checkout's configuration names.
locked_sibling_git() { # git directory, git arguments...
  local dir=$1
  shift
  GIT_NO_REPLACE_OBJECTS=1 git --git-dir="$dir" -c core.fsmonitor=false \
    -c core.hooksPath=/dev/null -c protocol.ext.allow=never -c http.proxy= "$@"
}
# This job's runner layout: CI, and the consumer's parent within the runner
# workspace. Prints the physical consumer and its parent, one per line.
# Status 2 outside CI, 3 when CI places the consumer outside the runner
# workspace, 1 (with a reason) when a path cannot be resolved.
locked_sibling_layout() { # consumer
  local consumer parent scope
  [ "${GITHUB_ACTIONS:-}" = true ] && [ -n "${RUNNER_WORKSPACE:-}" ] || return 2
  consumer=$(cd "$1" && pwd -P) || { locked_sibling_reason consumer-path; return 1; }
  parent=$(cd "$consumer/.." && pwd -P) || { locked_sibling_reason consumer-parent; return 1; }
  scope=$(cd "$RUNNER_WORKSPACE" && pwd -P) || { locked_sibling_reason runner-path; return 1; }
  case "$parent/" in "$scope/"*) ;; *) return 3 ;; esac
  printf '%s\n%s\n' "$consumer" "$parent"
}
# Before `repro develop`: on a self-hosted runner the directory beside the
# consumer outlives the job, so whatever is at a selected sibling's path may
# be any earlier job's. Git honours a repository's own configuration
# (core.fsmonitor and hooks run commands, http.proxy and credential helpers
# see the job's traffic), so nothing is run in it, not even `git status`:
# within this job's runner layout it is removed, as clone-siblings replaces
# its destinations, and `repro develop` clones the locked revision afresh.
# A link there is removed itself, never what it points at. Outside CI the
# path is left to `repro develop`'s own non-destructive adoption.
reconcile_locked_sibling() { # consumer, selected name/revision, actual selected path
  local name=$2 target=$4 layout status consumer parent path
  [ -e "$target" ] || [ -L "$target" ] || return 0
  layout=$(locked_sibling_layout "$1")
  status=$?
  case "$status" in
  0) ;;
  2) return 0 ;;
  3) locked_sibling_reason runner-scope; return 1 ;;
  *) return 1 ;;
  esac
  consumer=${layout%%$'\n'*}
  parent=${layout#*$'\n'}
  case "$name" in ''|.|..|*[!a-zA-Z0-9_.-]*) locked_sibling_reason selected-name; return 1 ;; esac
  # The selected path as Repro reported it, with only its directory resolved.
  path=${target//\\//}
  path=${path%/}
  [ "${path##*/}" = "$name" ] || { locked_sibling_reason checkout-location; return 1; }
  case "$path" in */*) ;; *) locked_sibling_reason checkout-location; return 1 ;; esac
  [ "$(cd "${path%/*}/" && pwd -P)" = "$parent" ] || { locked_sibling_reason checkout-location; return 1; }
  path=$parent/$name
  [ "$path" != "$consumer" ] || { locked_sibling_reason checkout-location; return 1; }
  if [ -L "$path" ]; then
    rm -f -- "$path" || { locked_sibling_reason replace-failed; return 1; }
  elif [ -d "$path" ]; then
    rm -rf -- "$path" || { locked_sibling_reason replace-failed; return 1; }
  else
    locked_sibling_reason checkout-layout
    return 1
  fi
  [ ! -e "$path" ] && [ ! -L "$path" ] || { locked_sibling_reason replace-failed; return 1; }
  printf 'setup-dev-env: locked sibling %s: removed what an earlier job left at %s; repro develop clones it afresh\n' "$name" "$path" >&2
}
# After `repro develop`, in this job's runner layout: the selected path is a
# checkout of its own, and its HEAD is the locked revision. Elsewhere nothing
# was there before develop (reconcile refused it) or develop adopted it.
verify_locked_sibling() { # consumer, selected name/revision, actual selected path
  local revision=$3 target=$4 status head
  locked_sibling_layout "$1" >/dev/null
  status=$?
  case "$status" in
  0) ;;
  2 | 3) return 0 ;;
  *) return 1 ;;
  esac
  target=${target//\\//}
  target=${target%/}
  [ ! -L "$target" ] && [ -d "$target/.git" ] && [ ! -L "$target/.git" ] || { locked_sibling_reason develop-layout; return 1; }
  head=$(locked_sibling_git "$target/.git" rev-parse --verify HEAD 2>/dev/null) || { locked_sibling_reason head-read; return 1; }
  [ "$head" = "$revision" ] || { locked_sibling_reason head-mismatch; return 1; }
}
