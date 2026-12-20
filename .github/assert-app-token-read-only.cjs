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
// Usage: assert-app-token-read-only.cjs [--allowlist FILE] FILE...
// With no FILE, scans .github/workflows/*.yml|yaml and */action.yml|yaml.
"use strict";

const fs = require("node:fs");
const path = require("node:path");

const MINT = /^\s*(-\s+)?uses:\s*["']?actions\/create-github-app-token@/;
// refresh-build-auth mints too: its `repositories` input is required and its
// `contents-permission` defaults to read.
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
    const level = step.inputs.get("contents-permission");
    if (level !== undefined && !CONTENTS_OK.has(level))
      problems.push(`requests contents-permission: ${level}`);
    const extra = step.inputs.get("permissions");
    if (extra !== undefined && extra !== "")
      problems.push(`requests permissions: ${extra}`);
    return problems;
  }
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
    for (const step of mintSteps(text)) {
      count++;
      const where = `${f}:${step.line} (${step.id || step.name || "unnamed step"})`;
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
        `assert-app-token-read-only: ${failures.length} of ${count} token-minting step(s) ask for more than contents: read. Add permission-contents: read, or name the step in ${allowFile} with the reason it writes.`,
      );
      process.exit(1);
    }
    console.log(
      `assert-app-token-read-only: ${count} token-minting step(s), all contents: read or allowlisted`,
    );
  } catch (e) {
    console.error("assert-app-token-read-only: " + e.message);
    process.exit(1);
  }
}
