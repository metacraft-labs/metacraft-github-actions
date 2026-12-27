#!/usr/bin/env node
// assert-app-token-read-only.cjs -- every GitHub App installation token this
// repository mints asks for `contents: read` and nothing more, unless the step
// is named in .github/app-token-write-allowlist.txt with a reason. An
// allowlisted step must still request its permissions explicitly and name the
// `repositories:` the token may touch.
//
// WHY THIS EXISTS
// ---------------
// actions/create-github-app-token mints a token with EVERY permission the App
// holds unless the step passes `permission-*` inputs; then the token carries
// only those. A token minted without them inherits whatever the App was granted
// for some other purpose, and every later step of the job -- including the
// repository code the job builds -- can use it. The CI clone App holds
// `contents: read` only, but a step can still be handed another App's key, so
// the request has to say what it needs.
//
// The scan is line based on purpose (the repository's other assert-* checks
// are too, and no YAML parser is on the runner without installing one): a
// step is the `- ...` item that contains `uses: actions/create-github-app-token@`
// or `uses:` this repository's refresh-build-auth, and its `with:` block is every deeper-indented line after `with:`.
//
// WHERE THE TOKEN MAY GO
// ----------------------
// The permission request is half of it. A read token is still a credential for
// every repository it names, so the check also holds each mint to:
//
// - `repositories:`, always. Without it the token covers every repository the
//   App is installed on, not only the ones the job reads.
// - Revocation. The action revokes the token in its post step unless
//   `skip-token-revoke: true`, which is refused.
// - Step scope. Every `steps.<mint>.outputs.token` reference sits in one step's
//   `env:` or in a `with:` input on the short list INPUT_SINKS names, inputs
//   whose action keeps the token in its own steps' processes. A reference in a
//   job or workflow `env:`, a job output, a `run:` script, or any other input
//   (devops-modules setup-nix's `nix-github-token`, git-auth's `gh-token`, both
//   of which write the token where later steps read it) is refused, as is a
//   step that writes a token-bound variable to GITHUB_ENV, GITHUB_OUTPUT, git's
//   global or system configuration, a netrc or nix.conf.
// - A check afterwards. Every job that mints runs
//   .github/assert-no-persisted-credential.sh after its last use of the token,
//   with each minted token in an ASSERT_TOKEN* variable of that step, so the
//   job fails if the token reached a git configuration, a credential file or
//   nix.conf.
//
// Usage: assert-app-token-read-only.cjs [--allowlist FILE] FILE...
// With no FILE, scans .github/workflows/*.yml|yaml and */action.yml|yaml.
"use strict";

const fs = require("node:fs");
const path = require("node:path");

const MINT = /^\s*(-\s+)?uses:\s*["']?actions\/create-github-app-token@/;
// refresh-build-auth mints too: its `repositories` and `run` inputs are
// required, its `contents-permission` defaults to read, and it hands the token
// to the `run` command only, revoking it in its own last step.
const REFRESH =
  /^\s*(-\s+)?uses:\s*["']?(\.\/|metacraft-labs\/metacraft-github-actions\/)refresh-build-auth(@|["']?\s*$)/;
const ALLOWED_EXTRA = new Map([["permission-metadata", "read"]]);
const CONTENTS_OK = new Set(["read"]);

function indentOf(line) {
  return line.length - line.trimStart().length;
}

function unquote(v) {
  const t = v.replace(/\s+#.*$/, "").trim();
  return t.replace(/^(["'])(.*)\1$/, "$2");
}

/** Every token-minting step in `text`, with its line, name and `with:` inputs. */
function mintSteps(text) {
  const lines = text.split("\n");
  const steps = [];
  for (let i = 0; i < lines.length; i++) {
    const kind = MINT.test(lines[i])
      ? "mint"
      : REFRESH.test(lines[i])
        ? "refresh"
        : "";
    if (!kind) continue;
    // The step item starts at the nearest `- ` at or above this line whose
    // indentation is <= the `uses:` key's.
    let start = i;
    const usesIndent = indentOf(lines[i]);
    while (start > 0 && !/^\s*-\s/.test(lines[start])) start--;
    const itemIndent = indentOf(lines[start]);
    const keyIndent = /^\s*-\s/.test(lines[i]) ? usesIndent + 2 : usesIndent;
    let end = i + 1;
    while (end < lines.length) {
      const l = lines[end];
      if (l.trim() === "" || l.trimStart().startsWith("#")) {
        end++;
        continue;
      }
      if (indentOf(l) <= itemIndent) break;
      end++;
    }
    const body = lines.slice(start, end);
    let name = "";
    let id = "";
    const inputs = new Map();
    for (let k = 0; k < body.length; k++) {
      const l = body[k].replace(/^(\s*)-\s/, "$1  ");
      const m = /^(\s*)([A-Za-z0-9_-]+):\s*(.*)$/.exec(l);
      if (!m || m[1].length !== keyIndent) continue;
      if (m[2] === "name") name = unquote(m[3]);
      if (m[2] === "id") id = unquote(m[3]);
      if (m[2] === "with") {
        for (let w = k + 1; w < body.length; w++) {
          const wl = body[w];
          if (wl.trim() === "" || wl.trimStart().startsWith("#")) continue;
          if (indentOf(wl) <= keyIndent) break;
          const wm = /^\s*([A-Za-z0-9_-]+):\s*(.*)$/.exec(wl);
          if (wm) inputs.set(wm[1], unquote(wm[2]));
        }
      }
    }
    steps.push({ line: i + 1, name, id, inputs, kind });
    i = end - 1;
  }
  return steps;
}

/** Problems with one step's permission request, as strings; empty = fine. */
function stepProblems(step) {
  const problems = [];
  if (step.kind === "refresh") {
    if (!step.inputs.get("repositories"))
      problems.push(
        "uses refresh-build-auth without repositories:, which it refuses at run time",
      );
    if (!step.inputs.get("run"))
      problems.push(
        "uses refresh-build-auth without run:, which it refuses at run time (it hands its token to that command only)",
      );
    const level = step.inputs.get("contents-permission");
    if (level !== undefined && !CONTENTS_OK.has(level))
      problems.push(`requests contents-permission: ${level}`);
    const extra = step.inputs.get("permissions");
    if (extra !== undefined && extra !== "")
      problems.push(`requests permissions: ${extra}`);
    return problems;
  }
  const revoke = step.inputs.get("skip-token-revoke");
  if (revoke !== undefined && revoke !== "false")
    problems.push(
      `sets skip-token-revoke: ${revoke}, so the token outlives the job`,
    );
  const contents = step.inputs.get("permission-contents");
  if (contents === undefined)
    problems.push(
      "requests no permission-* input, so the token carries every permission the App holds",
    );
  else if (!CONTENTS_OK.has(contents))
    problems.push(`requests permission-contents: ${contents}`);
  for (const [k, v] of step.inputs) {
    if (!k.startsWith("permission-") || k === "permission-contents") continue;
    if (ALLOWED_EXTRA.get(k) !== v) problems.push(`requests ${k}: ${v}`);
  }
  return problems;
}

/** What an allowlisted step must still satisfy, as strings; empty = fine. */
function allowlistedProblems(step) {
  const problems = [];
  if (
    step.kind !== "refresh" &&
    step.inputs.get("permission-contents") === undefined
  )
    problems.push(
      "is allowlisted but requests no permission-contents input, so the token carries every permission the App holds",
    );
  const repos = step.inputs.get("repositories");
  if (repos === undefined || repos === "")
    problems.push(
      "is allowlisted but names no repositories:, so its grant covers every repository the App is installed on",
    );
  return problems;
}

// ---------------------------------------------------------------------------
// Where a minted token goes.

const TOKEN_REF = /steps\.([A-Za-z0-9_-]+)\.outputs\.token\b/g;
// `with:` inputs a token may be handed to: the action uses it in its own
// steps' processes only. `persist` names an input that must also be "false".
const INPUT_SINKS = [
  {
    uses: /^actions\/checkout@/,
    input: "token",
    persist: "persist-credentials",
  },
  { uses: /^actions\/github-script@/, input: "github-token" },
  {
    uses: /^(\.\/|metacraft-labs\/metacraft-github-actions\/)setup-reprobuild(@|$)/,
    input: "gh-token",
  },
  {
    uses: /^(\.\/|metacraft-labs\/metacraft-github-actions\/)reprobuild-provision(@|$)/,
    input: "gh-token",
  },
];
// A `run:` line that writes one of these keeps what it writes past the step.
const PERSISTING_SINK =
  /GITHUB_ENV|GITHUB_OUTPUT|GITHUB_STATE|git\s+config\s+(--global|--system)|\.netrc|\.git-credentials|nix\.conf/;
const ASSERT_SCRIPT = "assert-no-persisted-credential.sh";

function isBlankOrComment(line) {
  const t = line.trim();
  return t === "" || t.startsWith("#");
}

/** The jobs of a workflow (or the one step list of an action), each with its
 * steps. A step is {start, end, keyIndent, top: Map line->top key,
 * sub: Map line->sub key, keys: Map key->value, env: Map, with: Map, run}. */
function jobsOf(text) {
  const lines = text.split("\n");
  const jobs = [];
  const jobsAt = lines.findIndex((l) => /^jobs:\s*$/.test(l));
  if (jobsAt >= 0) {
    let current = null;
    for (let i = jobsAt + 1; i < lines.length; i++) {
      const l = lines[i];
      if (isBlankOrComment(l)) continue;
      if (indentOf(l) === 0) break;
      const m = /^ {2}([A-Za-z0-9_-]+):\s*$/.exec(l);
      if (m) {
        current = { name: m[1], start: i, end: lines.length };
        if (jobs.length) jobs[jobs.length - 1].end = i;
        jobs.push(current);
      }
    }
    if (jobs.length) {
      let last = jobs[jobs.length - 1];
      for (let i = last.start + 1; i < lines.length; i++)
        if (!isBlankOrComment(lines[i]) && indentOf(lines[i]) === 0) {
          last.end = i;
          break;
        }
    }
  } else {
    jobs.push({ name: "(action)", start: 0, end: lines.length });
  }
  for (const job of jobs) job.steps = stepsIn(lines, job.start, job.end);
  return { lines, jobs };
}

function stepsIn(lines, from, to) {
  const steps = [];
  let at = -1;
  for (let i = from; i < to; i++)
    if (/^\s*steps:\s*$/.test(lines[i])) {
      at = i;
      break;
    }
  if (at < 0) return steps;
  const stepsIndent = indentOf(lines[at]);
  let itemIndent = -1;
  let i = at + 1;
  while (i < to) {
    const l = lines[i];
    if (isBlankOrComment(l)) {
      i++;
      continue;
    }
    if (
      indentOf(l) < stepsIndent ||
      (indentOf(l) === stepsIndent && !/^\s*-\s/.test(l))
    )
      break;
    if (!/^\s*-\s/.test(l)) {
      i++;
      continue;
    }
    if (itemIndent < 0) itemIndent = indentOf(l);
    if (indentOf(l) !== itemIndent) {
      i++;
      continue;
    }
    let end = i + 1;
    while (end < to) {
      const n = lines[end];
      if (!isBlankOrComment(n) && indentOf(n) <= itemIndent) break;
      end++;
    }
    steps.push(parseStep(lines, i, end, itemIndent + 2));
    i = end;
  }
  return steps;
}

function parseStep(lines, start, end, keyIndent) {
  const step = {
    start,
    end,
    keyIndent,
    top: new Map(),
    sub: new Map(),
    keys: new Map(),
    env: new Map(),
    with: new Map(),
    run: [],
  };
  let top = "";
  let subIndent = -1;
  for (let k = start; k < end; k++) {
    const l = k === start ? lines[k].replace(/^(\s*)-\s/, "$1  ") : lines[k];
    if (isBlankOrComment(l) && top !== "run") continue;
    const m = /^(\s*)([A-Za-z0-9_-]+):\s*(.*)$/.exec(l);
    if (m && m[1].length === keyIndent) {
      top = m[2];
      subIndent = -1;
      step.keys.set(top, unquote(m[3]));
      step.top.set(k, top);
      if (top === "run" && m[3].trim() !== "" && !/^[|>]/.test(m[3].trim()))
        step.run.push({ line: k, text: m[3] });
      continue;
    }
    step.top.set(k, top);
    if (top === "run") {
      step.run.push({ line: k, text: l });
      continue;
    }
    if ((top === "env" || top === "with") && m) {
      if (subIndent < 0) subIndent = m[1].length;
      if (m[1].length === subIndent) {
        step.sub.set(k, m[2]);
        step[top].set(m[2], { value: unquote(m[3]), line: k });
        continue;
      }
    }
    if (top === "env" || top === "with") {
      // a continuation line of the last sub key
      let prev = k - 1;
      while (prev >= start && !step.sub.has(prev)) prev--;
      if (prev >= start) step.sub.set(k, step.sub.get(prev));
    }
  }
  return step;
}

/** Mint steps that hand out a token: create-github-app-token. (refresh-build-auth
 * has no token output: the token never leaves its own steps.) */
function handsOutToken(step) {
  const uses = step.keys.get("uses") || "";
  const id = step.keys.get("id") || "";
  if (!id) return false;
  return /^actions\/create-github-app-token@/.test(uses);
}

function flowProblems(text) {
  const { lines, jobs } = jobsOf(text);
  const problems = [];
  const at = (k) => `${k + 1}`;
  for (const job of jobs) {
    const mints = new Set(
      job.steps.filter(handsOutToken).map((s) => s.keys.get("id")),
    );
    if (mints.size === 0) continue;
    const lastUse = new Map(); // id -> index of the last step that uses it
    const asserted = new Map(); // step index -> Set of ids bound to ASSERT_TOKEN*
    for (let k = job.start; k < job.end; k++) {
      for (const m of lines[k].matchAll(TOKEN_REF)) {
        const id = m[1];
        if (!mints.has(id)) continue;
        const si = job.steps.findIndex((s) => k >= s.start && k < s.end);
        if (si < 0) {
          problems.push(
            `${at(k)} (${id}): the token is referenced outside any step (a job or workflow env, or a job output), so it reaches every step`,
          );
          continue;
        }
        const step = job.steps[si];
        const top = step.top.get(k);
        const sub = step.sub.get(k);
        const isAssert = step.run.some((r) => r.text.includes(ASSERT_SCRIPT));
        if (top === "env") {
          if (isAssert && /^ASSERT_TOKEN/.test(sub || "")) {
            if (!asserted.has(si)) asserted.set(si, new Set());
            asserted.get(si).add(id);
            continue;
          }
          for (const r of step.run)
            if (
              PERSISTING_SINK.test(r.text) &&
              new RegExp(`\\$\\{?${sub}\\b`).test(r.text)
            )
              problems.push(
                `${at(r.line)} (${id}): writes ${sub} where a later step or job reads it`,
              );
        } else if (top === "with") {
          const uses = step.keys.get("uses") || "";
          const sink = INPUT_SINKS.find(
            (s) => s.uses.test(uses) && s.input === sub,
          );
          if (!sink)
            problems.push(
              `${at(k)} (${id}): hands the token to ${uses || "a step"} as '${sub}', which is not an input known to keep it in its own steps; pass it through one step's env instead`,
            );
          else if (
            sink.persist &&
            (step.with.get(sink.persist) || {}).value !== "false"
          )
            problems.push(
              `${at(k)} (${id}): ${uses} gets the token without ${sink.persist}: false, so it is stored in the checkout's git configuration`,
            );
        } else if (top === "if") {
          continue;
        } else {
          problems.push(
            `${at(k)} (${id}): the token is expanded in '${top}', not passed through the step's env`,
          );
        }
        if (!isAssert) lastUse.set(id, Math.max(lastUse.get(id) ?? -1, si));
      }
    }
    // Each token is checked after its own last use: a job that mints a fresh
    // token after a long build checks the first one before minting the second.
    const missing = [...mints]
      .filter((id) => {
        const minted = job.steps.findIndex(
          (s) => handsOutToken(s) && s.keys.get("id") === id,
        );
        const after = Math.max(lastUse.get(id) ?? -1, minted);
        return ![...asserted].some(([si, ids]) => si > after && ids.has(id));
      })
      .sort();
    if (missing.length)
      problems.push(
        `${at(job.start)} (job ${job.name}): no step after the last use of ${missing.join(", ")} runs ${ASSERT_SCRIPT} with that token in an ASSERT_TOKEN* env variable`,
      );
  }
  return problems;
}

function readAllowlist(file) {
  const entries = new Set();
  if (!file || !fs.existsSync(file)) return entries;
  for (const raw of fs.readFileSync(file, "utf8").split("\n")) {
    const line = raw.replace(/#.*$/, "").trim();
    if (!line) continue;
    const [p, step, ...reason] = line.split("\t");
    if (!p || !step || reason.join("").trim() === "")
      throw new Error(
        `allowlist line needs <path>TAB<step id or name>TAB<reason>: ${raw}`,
      );
    entries.add(p + "\t" + step);
  }
  return entries;
}

function defaultFiles(root) {
  const out = [];
  const wf = path.join(root, ".github", "workflows");
  if (fs.existsSync(wf))
    for (const f of fs.readdirSync(wf).sort())
      if (/\.ya?ml$/.test(f)) out.push(path.join(".github", "workflows", f));
  for (const d of fs.readdirSync(root).sort()) {
    for (const f of ["action.yml", "action.yaml"]) {
      const p = path.join(d, f);
      if (fs.existsSync(path.join(root, p))) out.push(p);
    }
  }
  return out;
}

function check(files, allowlist, root = ".") {
  const failures = [];
  let count = 0;
  for (const f of files) {
    const text = fs.readFileSync(path.join(root, f), "utf8");
    for (const problem of flowProblems(text)) failures.push(`${f}:${problem}`);
    for (const step of mintSteps(text)) {
      count++;
      const where = `${f}:${step.line} (${step.id || step.name || "unnamed step"})`;
      if (step.kind === "mint") {
        const repos = step.inputs.get("repositories");
        if (repos === undefined || repos === "")
          failures.push(
            `${where}: names no repositories:, so the token covers every repository the App is installed on`,
          );
      }
      const problems = stepProblems(step);
      if (problems.length === 0) continue;
      if (
        allowlist.has(f + "\t" + step.id) ||
        allowlist.has(f + "\t" + step.name)
      ) {
        // An allowlist entry relaxes the contents level only: the step must
        // still say what it asks for and name the repositories it writes to,
        // so no allowlisted token carries an owner-wide or inherited grant.
        const scope = allowlistedProblems(step);
        if (scope.length) failures.push(`${where}: ${scope.join("; ")}`);
        continue;
      }
      failures.push(`${where}: ${problems.join("; ")}`);
    }
  }
  return { count, failures };
}

module.exports = {
  jobsOf,
  flowProblems,
  mintSteps,
  stepProblems,
  allowlistedProblems,
  readAllowlist,
  check,
};

if (require.main === module) {
  const args = process.argv.slice(2);
  let allowFile = ".github/app-token-write-allowlist.txt";
  const ai = args.indexOf("--allowlist");
  if (ai >= 0) {
    allowFile = args[ai + 1];
    args.splice(ai, 2);
  }
  try {
    const files = args.length ? args : defaultFiles(".");
    const { count, failures } = check(files, readAllowlist(allowFile));
    if (count === 0 && args.length === 0) {
      console.error(
        "assert-app-token-read-only: found no token-minting step at all; the scan is broken",
      );
      process.exit(1);
    }
    for (const f of failures) console.error("::error::" + f);
    if (failures.length) {
      console.error(
        `assert-app-token-read-only: ${failures.length} problem(s) across ${count} token-minting step(s). A mint asks for permission-contents: read (or is named in ${allowFile} with the reason it writes), names its repositories:, keeps revocation on, hands the token to one step's env or a known input, and its job runs ${ASSERT_SCRIPT} after the last use.`,
      );
      process.exit(1);
    }
    console.log(
      `assert-app-token-read-only: ${count} token-minting step(s): contents: read or allowlisted, repositories named, revoked, step-scoped, and checked afterwards`,
    );
  } catch (e) {
    console.error("assert-app-token-read-only: " + e.message);
    process.exit(1);
  }
}
