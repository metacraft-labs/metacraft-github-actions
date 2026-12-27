#!/usr/bin/env bash
#
# ensure-host-decompressors-step-test.sh — contract suite for
# ensure-host-decompressors.sh.
#
# WHAT IS BEING GUARDED
# ---------------------
# `repro` provisions a declared tool from a tarball by running the host `tar`,
# which runs `gzip` / `xz` / `bzip2` as a child process. On runners whose PATH
# is a Nix profile without them, `repro build` fails long after setup reported
# success, with `tar (child): xz: Cannot exec`. The script either puts the
# missing tools on PATH or fails up front, naming them.
#
# CASES
# -----
#   1. every tool present            -> exit 0, PATH file untouched, nix never run
#   2. xz missing, nix provides it   -> exit 0, its bin/ appended to GITHUB_PATH
#   3. xz missing, no nix            -> exit 1, error names xz
#   4. nix build succeeds, but the output has no bin/xz
#                                    -> exit 1, error names xz
#   5. nix build fails               -> exit 1, error names xz
#   6. xz AND bzip2 missing, no nix  -> exit 1, error names BOTH
#   7. xz missing, and the nix on PATH has the new CLI and flakes disabled
#      (a pre-installed Nix with a stock nix.conf, which setup-nix never
#      configured)                   -> exit 0, its bin/ appended: the script
#                                       enables them on its own command line
#   8. xz missing, nix provides it   -> built from the fleet's locked Nixpkgs
#                                       (pins/nix.json), never the registry's
#                                       `nixpkgs`
#   9. xz missing, the pin locks no Nixpkgs
#                                    -> exit 1, nix never run, error names xz
#
# NEGATIVE CONTROLS
# -----------------
# Cases 1, 2, 4, 6 and 7 are each paired with a MUTANT of the shipped script with
# one guard removed, and the suite requires the case to FAIL against it. A case
# that passes against both the real script and one with its guard deleted is
# not testing anything. Mutants are made by exact-line replacement, and
# `mutate` aborts if the line is not there: a control that silently stopped
# mutating would be the same defect one level up.
#
# The script under test is run with `env -i` and a PATH made of stub
# directories only, so "missing" means missing — nothing from the machine
# running the suite can stand in for a tool the case says is absent.
#
# No network. Stock runner: bash and coreutils.
#
# Run:  bash setup-dev-env/ensure-host-decompressors-step-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="${HERE}/ensure-host-decompressors.sh"
BASH_BIN="$(command -v bash)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
# The script reads the pin through ../setup-nix and ../pins beside it, so the
# mutants live in a tree with the same layout.
mkdir -p "${WORK}/tree/setup-dev-env"
ln -s "${HERE}/../setup-nix" "${WORK}/tree/setup-nix"
ln -s "${HERE}/../pins" "${WORK}/tree/pins"
# The installable the real pin locks, read the way the script reads it.
LOCKED="$(SETUP_NIX_NIX_PIN="${HERE}/../pins/nix.json" bash "${HERE}/../setup-nix/pinned-nix.sh" nixpkgs)" || {
  echo "ABORT: cannot read the locked Nixpkgs from pins/nix.json" >&2
  exit 2
}

fails=0
pass() { echo "ok   - $*"; }
fail() { echo "FAIL - $*"; fails=$((fails + 1)); }

# A directory holding a stub executable for each named tool.
tooldir() {
  local d="$1"; shift
  mkdir -p "${d}"
  local t
  for t in "$@"; do
    printf '#!%s\nexit 0\n' "${BASH_BIN}" >"${d}/${t}"
    chmod +x "${d}/${t}"
  done
}

# A stub `nix`. Uses bash builtins only: it runs under the same stripped PATH
# as the script. MODE is fixed when the stub is written.
#   ok    -> prints the pre-built output for the requested attribute
#   nobin -> prints an output directory with no bin/ in it
#   fail  -> exits non-zero
#   strict -> like ok, but refuses `build` the way a Nix with a stock
#             nix.conf does, unless the command line enables nix-command and
#             flakes with --extra-experimental-features (or
#             --experimental-features)
make_nix() {
  local path="$1" mode="$2" log="$3" outroot="$4"
  cat >"${path}" <<EOF
#!${BASH_BIN}
echo "\$*" >>"${log}"
attr="\${@: -1}"; attr="\${attr#*#}"
case "${mode}" in
  strict)
    features=""; prev=""
    for a in "\$@"; do
      case "\${prev}" in
        --extra-experimental-features|--experimental-features) features="\${features} \${a}" ;;
      esac
      prev="\${a}"
    done
    case " \${features} " in *" nix-command "*) ;; *)
      echo "error: experimental Nix feature 'nix-command' is disabled; add '--extra-experimental-features nix-command' to enable it" >&2; exit 1 ;;
    esac
    case " \${features} " in *" flakes "*) ;; *)
      echo "error: experimental Nix feature 'flakes' is disabled; add '--extra-experimental-features flakes' to enable it" >&2; exit 1 ;;
    esac
    echo "${outroot}/\${attr}-doc"; echo "${outroot}/\${attr}" ;;
  ok)    echo "${outroot}/\${attr}-doc"; echo "${outroot}/\${attr}" ;;
  nobin) echo "${outroot}/\${attr}-nobin" ;;
  fail)  echo "error: attribute build failed" >&2; exit 1 ;;
esac
EOF
  chmod +x "${path}"
}

# Pre-built nix outputs: `<attr>` carries bin/<tool>; `<attr>-doc` and
# `<attr>-nobin` do not. `-doc` is printed first so a script that took the
# first printed path would pick an output without the tool.
outroot="${WORK}/store"
tooldir "${outroot}/xz/bin" xz
tooldir "${outroot}/bzip2/bin" bzip2
mkdir -p "${outroot}/xz-doc/share" "${outroot}/xz-nobin/share"
mkdir -p "${outroot}/bzip2-doc/share"

# run <script> <case-name> <PATH> <nix-or-empty>  -> sets RC, OUT, GP, NIXLOG
run() {
  local script="$1" name="$2" path="$3" nix="$4"
  GP="${WORK}/${name}.github_path"; : >"${GP}"
  NIXLOG="${WORK}/${name}.nixlog"; : >"${NIXLOG}"
  OUT="$(env -i PATH="${path}" GITHUB_PATH="${GP}" \
          ENSURE_HOST_TOOLS_NIX="${nix}" ${PIN_OVERRIDE:+ENSURE_HOST_TOOLS_NIX_PIN="${PIN_OVERRIDE}"} \
          "${BASH_BIN}" "${script}" 2>&1)"
  RC=$?
}

# mutate <from-line> <to-line> -> path of a mutated copy of the script
mutate() {
  local from="$1" to="$2" dst
  dst="$(mktemp "${WORK}/tree/setup-dev-env/mutant.XXXXXX")"
  local found=0 line
  while IFS= read -r line || [ -n "${line}" ]; do
    if [ "${line}" = "${from}" ]; then
      printf '%s\n' "${to}"; found=1
    else
      printf '%s\n' "${line}"
    fi
  done <"${SCRIPT}" >"${dst}"
  if [ "${found}" -ne 1 ]; then
    echo "ABORT: mutate could not find the line to replace:" >&2
    echo "  ${from}" >&2
    exit 2
  fi
  echo "${dst}"
}

all="${WORK}/all";   tooldir "${all}" tar gzip xz bzip2
noxz="${WORK}/noxz"; tooldir "${noxz}" tar gzip bzip2
two="${WORK}/two";   tooldir "${two}" tar gzip

nix_ok="${WORK}/nix-ok";       make_nix "${nix_ok}" ok "${WORK}/nix-ok.log" "${outroot}"
nix_nobin="${WORK}/nix-nobin"; make_nix "${nix_nobin}" nobin "${WORK}/nix-nobin.log" "${outroot}"
nix_fail="${WORK}/nix-fail";   make_nix "${nix_fail}" fail "${WORK}/nix-fail.log" "${outroot}"
nix_strict="${WORK}/nix-strict"; make_nix "${nix_strict}" strict "${WORK}/nix-strict.log" "${outroot}"

# ---- case predicates: return 0 when the case's contract holds ------------

case1() { # every tool present
  : >"${WORK}/nix-ok.log"
  run "$1" case1 "${all}" "${nix_ok}"
  [ "${RC}" -eq 0 ] && [ ! -s "${GP}" ] && [ ! -s "${WORK}/nix-ok.log" ]
}
case2() { # xz missing, nix provides it
  run "$1" case2 "${noxz}" "${nix_ok}"
  [ "${RC}" -eq 0 ] && grep -qxF "${outroot}/xz/bin" "${GP}"
}
case3() { # xz missing, no nix
  run "$1" case3 "${noxz}" ""
  [ "${RC}" -eq 1 ] && [[ "${OUT}" == *"::error::"*"xz"* ]]
}
case4() { # nix succeeds without providing bin/xz
  run "$1" case4 "${noxz}" "${nix_nobin}"
  [ "${RC}" -eq 1 ] && [[ "${OUT}" == *"::error::"*"xz"* ]]
}
case5() { # nix build fails
  run "$1" case5 "${noxz}" "${nix_fail}"
  [ "${RC}" -eq 1 ] && [[ "${OUT}" == *"::error::"*"xz"* ]]
}
case6() { # two missing, no nix: both named
  run "$1" case6 "${two}" ""
  [ "${RC}" -eq 1 ] && [[ "${OUT}" == *"::error::"*"xz"* ]] \
    && [[ "${OUT}" == *"::error::"*"bzip2"* ]]
}

case7() { # xz missing; nix refuses the new CLI and flakes unless enabled
  run "$1" case7 "${noxz}" "${nix_strict}"
  [ "${RC}" -eq 0 ] && grep -qxF "${outroot}/xz/bin" "${GP}"
}

case8() { # the build names the locked Nixpkgs, and nothing else
  : >"${WORK}/nix-ok.log"
  run "$1" case8 "${noxz}" "${nix_ok}"
  [ "${RC}" -eq 0 ] && grep -qF -- " ${LOCKED}#xz" "${WORK}/nix-ok.log" \
    && ! grep -qE -- '(^| )nixpkgs#' "${WORK}/nix-ok.log"
}
case9() { # a pin with no locked Nixpkgs builds nothing
  : >"${WORK}/nix-ok.log"
  printf '{"tool": "nix", "schema": 1, "version": "2.0.0"}\n' >"${WORK}/unlocked.json"
  PIN_OVERRIDE="${WORK}/unlocked.json" run "$1" case9 "${noxz}" "${nix_ok}"
  [ "${RC}" -eq 1 ] && [ ! -s "${WORK}/nix-ok.log" ] && [[ "${OUT}" == *"::error::"*"xz"* ]]
}

check() { # check <name> <description>
  if "$1" "${SCRIPT}"; then pass "$2"; else fail "$2"; echo "${OUT}" | sed 's/^/    | /'; fi
}
control() { # control <case> <description> <from> <to>
  local m; m="$(mutate "$3" "$4")" || exit 2
  if "$1" "${m}"; then
    fail "negative control: $2 — the case still passes with that guard removed"
  else
    pass "negative control: $2"
  fi
}

check case1 "1. every tool present: nothing appended, nix never run"
check case2 "2. xz missing, nix provides it: its bin/ reaches GITHUB_PATH"
check case3 "3. xz missing, no nix: fails naming xz"
check case4 "4. nix succeeds but yields no bin/xz: fails naming xz"
check case5 "5. nix build fails: fails naming xz"
check case6 "6. xz and bzip2 missing, no nix: fails naming both"
check case7 "7. a nix with nix-command and flakes disabled still provides xz"
check case8 "8. xz is built from the fleet's locked Nixpkgs"
check case9 "9. a pin that locks no Nixpkgs builds nothing"

control case1 "the PATH presence check" \
  '  if command -v "${tool}" >/dev/null 2>&1; then' \
  '  if false; then'
control case2 "appending the provided bin/ to GITHUB_PATH" \
  '      echo "${p}/bin" >>"${GITHUB_PATH}"' \
  '      :'
control case4 "re-checking PATH instead of trusting nix build's exit status" \
  '  command -v "${tool}" >/dev/null 2>&1 || still+=("${tool}")' \
  '  :'
control case7 "enabling nix-command and flakes on the nix build command line" \
  '  if ! out="$("${NIX}" --extra-experimental-features '"'"'nix-command flakes'"'"' build --no-link --print-out-paths "${NIXPKGS}#${attr}" 2>&1)"; then' \
  '  if ! out="$("${NIX}" build --no-link --print-out-paths "${NIXPKGS}#${attr}" 2>&1)"; then'
control case8 "building from the locked Nixpkgs, not the registry's" \
  '  if ! NIXPKGS="$(SETUP_NIX_NIX_PIN="${NIX_PIN}" "${BASH}" "${HERE}/../setup-nix/pinned-nix.sh" nixpkgs)"; then' \
  '  if ! NIXPKGS=nixpkgs; then'
control case9 "building nothing when the pin locks no Nixpkgs" \
  '    NIX=""' \
  '    :'
control case6 "naming every missing tool, not just the first" \
  '  echo "::error::ensure-host-decompressors: not on PATH and could not be provided: ${still[*]}. repro provisions tools from tarballs with the host tar, which runs these as child processes; without them a later '"'"'repro build'"'"' fails with '"'"'tar (child): <tool>: Cannot exec'"'"'. Put them on the runner'"'"'s PATH, or make nix available to this step."' \
  '  echo "::error::ensure-host-decompressors: not on PATH and could not be provided: ${still[0]}."'

echo
if [ "${fails}" -ne 0 ]; then
  echo "${fails} failure(s)"
  exit 1
fi
echo "all ensure-host-decompressors cases and controls passed"
