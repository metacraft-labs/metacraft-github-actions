#!/usr/bin/env node
// assert-self-hosted-fork-guard.cjs -- every job that can run on a
// self-hosted runner refuses a pull request from a fork, at the job level.
//
// WHY THIS EXISTS
// ---------------
// A pull request from a fork runs the fork's code: its workflow steps, its
// build scripts, its tests. On a GitHub-hosted runner that code gets a fresh
// VM that is thrown away. On a self-hosted runner it gets a machine on the
// organisation's network that later jobs reuse, with whatever caches,
// credentials and neighbours that machine has. So a job that can land on a
// self-hosted runner carries, as a conjunct of its own `if:`,
//
//     github.event_name != 'pull_request' ||
//       github.event.pull_request.head.repo.full_name == github.repository
//
// and a fork's pull request skips it. The guard sits on the job, not on a step:
// a step-level condition still hands the fork the runner for every other step,
// and it sits on every such job, not only on the first one of a chain, because
// `always()` and `!cancelled()` run a job whose needs were skipped.
//
// WHICH JOBS
// ----------
// A job is taken to be hosted only when its runner is provably a GitHub-hosted
// image: a literal `ubuntu-*`, `windows-*` or `macos-*` label (alone, or as
// the one element of a list), or `${{ matrix.<key> }}` whose every value in
// the job's matrix is one. Anything else -- `self-hosted`, a scale set name, a
// label list, an expression the check cannot evaluate, a matrix value it
// cannot read -- is treated as self-hosted and needs the guard. A job that
// calls a reusable workflow (`uses:`) runs nothing itself here; a workflow of
// this repository that it calls is checked as a file of its own.
//
// The guard must be the whole condition, or one top-level `&&` conjunct of it
// (parenthesised). `G || x` and `x || (G)` let a fork through and are refused.
//
// REUSE ACROSS THE FLEET
// ----------------------
// The script has no dependencies and reads the workflows the way the other
// line-based assert-* checks here do, so any repository can run it on its own
// tree from a pinned checkout of this repository:
//
//     node <metacraft-github-actions>/.github/assert-self-hosted-fork-guard.cjs \
//       --root . [FILE...]
//
// With no FILE it scans <root>/.github/workflows/*.yml|yaml. Exit 0 when every
// self-hosted job is guarded, 1 otherwise, 2 on a usage error.
"use strict";

const fs = require("node:fs");
const path = require("node:path");

const GUARD =
  "github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name == github.repository";
const HOSTED = /^(ubuntu|windows|macos)-[A-Za-z0-9.-]+$/;

function indentOf(line) {
  return line.length - line.trimStart().length;
}
function blankOrComment(line) {
  const t = line.trim();
  return t === "" || t.startsWith("#");
}
function stripComment(v) {
  // A ` #` outside quotes starts a comment.
  let q = "";
  for (let i = 0; i < v.length; i++) {
    const c = v[i];
    if (q) {
      if (c === q) q = "";
    } else if (c === "'" || c === '"') q = c;
    else if (c === "#" && (i === 0 || /\s/.test(v[i - 1])))
      return v.slice(0, i);
  }
  return v;
}
function unquote(v) {
  const t = stripComment(v).trim();
  return t.replace(/^(["'])(.*)\1$/, "$2");
}

/** Jobs of a workflow: {name, line, keys: Map key -> {value, block: [lines]}}. */
function jobsOf(text) {
  const lines = text.split("\n");
  const jobs = [];
  const at = lines.findIndex((l) => /^jobs:\s*$/.test(l));
  if (at < 0) return jobs;
  let end = lines.length;
  for (let i = at + 1; i < lines.length; i++)
    if (!blankOrComment(lines[i]) && indentOf(lines[i]) === 0) {
      end = i;
      break;
    }
  const starts = [];
  for (let i = at + 1; i < end; i++) {
    const m = /^ {2}([A-Za-z0-9_-]+):\s*$/.exec(lines[i]);
    if (m) starts.push([i, m[1]]);
  }
  starts.forEach(([start, name], n) => {
    const stop = n + 1 < starts.length ? starts[n + 1][0] : end;
    const keys = new Map();
    let key = null;
    for (let i = start + 1; i < stop; i++) {
      const l = lines[i];
      const m = /^ {4}([A-Za-z0-9_-]+):\s*(.*)$/.exec(l);
      if (m) {
        key = { value: m[2], block: [], line: i + 1 };
        keys.set(m[1], key);
        continue;
      }
      if (key && (indentOf(l) > 4 || blankOrComment(l))) key.block.push(l);
      else if (!blankOrComment(l)) key = null;
    }
    jobs.push({ name, line: start + 1, keys });
  });
  return jobs;
}

/** The text of a scalar key: inline, or a folded/literal block joined. */
function scalar(entry) {
  if (!entry) return "";
  const v = stripComment(entry.value).trim();
  if (/^[>|][-+]?$/.test(v))
    return entry.block
      .filter((l) => !blankOrComment(l))
      .map((l) => l.trim())
      .join(" ");
  return unquote(entry.value);
}

/** The labels of a runs-on value: a list, or one string. */
function runsOnLabels(entry) {
  const v = stripComment(entry.value).trim();
  if (v === "") {
    const items = entry.block
      .filter((l) => /^\s*-\s/.test(l))
      .map((l) => unquote(l.replace(/^\s*-\s+/, "")));
    if (items.length) return items;
    // `runs-on:` with a `group:`/`labels:` mapping: a runner group.
    return ["(runner group)"];
  }
  const flow = /^\[(.*)\]$/.exec(v);
  if (flow)
    return flow[1]
      .split(",")
      .map((s) => unquote(s))
      .filter(Boolean);
  return [unquote(v)];
}

/** Every value the job's matrix gives `key`, or null when one is unreadable.
 * A key directly under `matrix:` lists one value per leg (`os: [a, b]`); in an
 * `include` entry the key holds ONE value, which may be a runner's label list
 * (`runner: [self-hosted, linux]`). */
function matrixValues(job, key) {
  const strategy = job.keys.get("strategy");
  if (!strategy) return null;
  const lines = strategy.block;
  const at = lines.findIndex((l) => /^\s*matrix:\s*$/.test(stripComment(l)));
  if (at < 0) return null;
  const legIndent = indentOf(lines[at]) + 2;
  const values = [];
  let readable = true;
  for (let i = at + 1; i < lines.length; i++) {
    if (blankOrComment(lines[i])) continue;
    if (indentOf(lines[i]) < legIndent) break;
    const l = stripComment(lines[i]);
    // one-line flow mappings: `- { os: ubuntu-24.04, case: pin }`
    for (const flow of l.matchAll(/\{([^{}]*)\}/g))
      for (const pair of flow[1].split(/,(?![^[]*\])/)) {
        const m = /^\s*([A-Za-z0-9_-]+)\s*:\s*(.*)$/.exec(pair);
        if (m && m[1] === key) values.push(oneValue(m[2]));
      }
    const m = new RegExp(`^(\\s*)(-\\s+)?${key}:\\s*(.*)$`).exec(l);
    if (!m) continue;
    const direct = !m[2] && m[1].length === legIndent;
    const v = m[3].trim();
    if (v === "") {
      // a block list below: one value per item under a direct key
      const base = indentOf(lines[i]);
      const items = [];
      for (
        let k = i + 1;
        k < lines.length &&
        (blankOrComment(lines[k]) || indentOf(lines[k]) > base);
        k++
      ) {
        const item = /^\s*-\s+(.*)$/.exec(stripComment(lines[k]));
        if (item) items.push(unquote(item[1]));
      }
      if (!items.length) readable = false;
      else if (direct) values.push(...items);
      else values.push("[" + items.join(",") + "]");
    } else if (direct) {
      const flow = /^\[(.*)\]$/.exec(v);
      if (flow)
        values.push(
          ...flow[1]
            .split(",")
            .map((s) => unquote(s))
            .filter(Boolean),
        );
      else values.push(oneValue(v)); // an expression, e.g. fromJSON(...): unreadable as hosted
    } else values.push(oneValue(v));
  }
  if (!readable || values.length === 0) return null;
  return values;
}

/** One matrix value: a scalar, or a runner's label list kept as one value. */
function oneValue(v) {
  const t = stripComment(v).trim().replace(/,$/, "").trim();
  const flow = /^\[(.*)\]$/.exec(t);
  if (flow)
    return (
      "[" +
      flow[1]
        .split(",")
        .map((s) => unquote(s))
        .join(",") +
      "]"
    );
  return unquote(t);
}

function hostedValue(v) {
  if (v.startsWith("[")) {
    const labels = v.slice(1, -1).split(",").filter(Boolean);
    return labels.length === 1 && HOSTED.test(labels[0]);
  }
  return HOSTED.test(v);
}

/** Why the job may run on a self-hosted runner, or "" when it cannot. */
function selfHostedReason(job) {
  const runsOn = job.keys.get("runs-on");
  if (!runsOn) return "";
  const labels = runsOnLabels(runsOn);
  if (labels.length === 1) {
    const only = labels[0];
    if (HOSTED.test(only)) return "";
    const m = /^\$\{\{\s*matrix\.([A-Za-z0-9_-]+)\s*\}\}$/.exec(only);
    if (m) {
      const values = matrixValues(job, m[1]);
      if (values === null)
        return `runs-on is matrix.${m[1]}, whose values this check cannot read`;
      const other = values.filter((v) => !hostedValue(v));
      return other.length ? `matrix.${m[1]} includes ${other.join(", ")}` : "";
    }
    if (/\$\{\{/.test(only))
      return `runs-on is an expression (${only}) that can name a self-hosted runner`;
    return `runs-on is ${only}`;
  }
  return `runs-on is [${labels.join(", ")}]`;
}

/** The condition with `${{ }}` removed and whitespace collapsed. */
function normalize(cond) {
  let c = cond.trim();
  const m = /^\$\{\{([\s\S]*)\}\}$/.exec(c);
  if (m) c = m[1];
  return c.replace(/\s+/g, " ").trim();
}

/** Split at a top-level operator (outside parentheses and quotes). */
function splitTop(expr, op) {
  const parts = [];
  let depth = 0;
  let q = "";
  let last = 0;
  for (let i = 0; i < expr.length; i++) {
    const c = expr[i];
    if (q) {
      if (c === q) q = "";
      continue;
    }
    if (c === "'" || c === '"') q = c;
    else if (c === "(") depth++;
    else if (c === ")") depth--;
    else if (depth === 0 && expr.startsWith(op, i)) {
      parts.push(expr.slice(last, i).trim());
      last = i + op.length;
      i += op.length - 1;
    }
  }
  parts.push(expr.slice(last).trim());
  return parts;
}

function stripParens(e) {
  let t = e.trim();
  while (t.startsWith("(") && t.endsWith(")")) {
    const inner = t.slice(1, -1);
    // only strip when the parentheses enclose the whole expression
    let depth = 0;
    let whole = true;
    for (let i = 0; i < inner.length; i++) {
      if (inner[i] === "(") depth++;
      else if (inner[i] === ")") depth--;
      if (depth < 0) {
        whole = false;
        break;
      }
    }
    if (!whole) break;
    t = inner.trim();
  }
  return t;
}

/** True when `cond` cannot be true for a fork's pull request because of the guard. */
function guarded(cond) {
  const c = stripParens(normalize(cond));
  if (c === GUARD) return true;
  if (splitTop(c, "||").length > 1) return false;
  return splitTop(c, "&&").some((part) => stripParens(part) === GUARD);
}

function check(files, root = ".") {
  const failures = [];
  let selfHosted = 0;
  for (const f of files) {
    const text = fs.readFileSync(path.join(root, f), "utf8");
    for (const job of jobsOf(text)) {
      const reason = selfHostedReason(job);
      if (!reason) continue;
      selfHosted++;
      const cond = scalar(job.keys.get("if"));
      if (cond && guarded(cond)) continue;
      failures.push(
        `${f}:${job.line} (job ${job.name}): ${reason}, and its job-level if: does not refuse a fork's pull request` +
          (cond ? ` (if: ${normalize(cond)})` : " (no if:)"),
      );
    }
  }
  return { selfHosted, failures };
}

function defaultFiles(root) {
  const dir = path.join(root, ".github", "workflows");
  if (!fs.existsSync(dir)) return [];
  return fs
    .readdirSync(dir)
    .filter((f) => /\.ya?ml$/.test(f))
    .sort()
    .map((f) => path.join(".github", "workflows", f));
}

module.exports = {
  GUARD,
  jobsOf,
  selfHostedReason,
  guarded,
  check,
  defaultFiles,
};

if (require.main === module) {
  const args = process.argv.slice(2);
  let root = ".";
  const ri = args.indexOf("--root");
  if (ri >= 0) {
    if (!args[ri + 1]) {
      console.error(
        "usage: assert-self-hosted-fork-guard.cjs [--root DIR] [FILE...]",
      );
      process.exit(2);
    }
    root = args[ri + 1];
    args.splice(ri, 2);
  }
  const files = args.length ? args : defaultFiles(root);
  if (files.length === 0) {
    console.error("assert-self-hosted-fork-guard: no workflow to scan");
    process.exit(2);
  }
  const { selfHosted, failures } = check(files, root);
  for (const f of failures) console.error("::error::" + f);
  if (failures.length) {
    console.error(
      `assert-self-hosted-fork-guard: ${failures.length} of ${selfHosted} self-hosted job(s) can run a fork's pull request. Add to each job's if: (${GUARD}) && ...`,
    );
    process.exit(1);
  }
  console.log(
    `assert-self-hosted-fork-guard: ${selfHosted} self-hosted job(s) in ${files.length} workflow(s), each refusing a fork's pull request`,
  );
}
