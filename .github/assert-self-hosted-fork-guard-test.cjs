// Tests for assert-self-hosted-fork-guard.cjs. Each refusal has a passing
// control beside it, so a check that passes everything fails here.
"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const chk = require("./assert-self-hosted-fork-guard.cjs");

const G = chk.GUARD;

function workflow(jobLines) {
  return [
    "on: [push, pull_request]",
    "jobs:",
    "  build:",
    ...jobLines,
    "    steps:",
    "      - run: make",
    "",
  ].join("\n");
}

function failures(t, text) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "fork-guard-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  fs.writeFileSync(path.join(dir, "w.yml"), text);
  return chk.check(["w.yml"], dir);
}

test("a guarded self-hosted job passes, in every spelling of the guard", (t) => {
  for (const cond of [
    `    if: ${G}`,
    `    if: \${{ ${G} }}`,
    `    if: \${{ (${G}) && needs.plan.outputs.needed == 'true' }}`,
    `    if: always() && (${G}) && needs.a.result == 'success'`,
    [
      "    if: >-",
      "      !cancelled() &&",
      `      (${G}) &&`,
      "      needs.a.result == 'success'",
    ].join("\n"),
  ]) {
    const r = failures(
      t,
      workflow(["    runs-on: [self-hosted, linux, x64]", cond]),
    );
    assert.equal(r.selfHosted, 1, cond);
    assert.deepEqual(r.failures, [], cond);
  }
});

test("negative control: a self-hosted job without the guard is refused", (t) => {
  for (const runsOn of [
    "    runs-on: [self-hosted, linux, x64]",
    "    runs-on: self-hosted",
    "    runs-on: eph-linux-x64-release",
    "    runs-on:\n      - self-hosted\n      - linux",
    "    runs-on: ${{ needs.choose.outputs.hosted == 'true' && 'ubuntu-latest' || 'eph-linux' }}",
    "    runs-on:\n      group: release-runners",
  ]) {
    const r = failures(
      t,
      workflow([runsOn, "    if: needs.plan.outputs.needed == 'true'"]),
    );
    assert.equal(r.failures.length, 1, runsOn);
    assert.match(
      r.failures[0],
      /^w\.yml:3 \(job build\): .*does not refuse a fork's pull request/,
    );
  }
});

test("negative control: a guard a fork can get around is refused", (t) => {
  for (const cond of [
    `    if: ${G} || always()`,
    `    if: always() || (${G})`,
    `    if: (${G}) && x || y`,
    "    if: github.event_name != 'pull_request'x",
    `    if: \${{ !(${G}) }}`,
    "    if: github.event.pull_request.head.repo.full_name == github.repository",
  ]) {
    const r = failures(
      t,
      workflow(["    runs-on: [self-hosted, linux, x64]", cond]),
    );
    assert.equal(r.failures.length, 1, cond);
  }
});

test("negative control: a guard on a step, not the job, is refused", (t) => {
  const text = [
    "on: pull_request",
    "jobs:",
    "  build:",
    "    runs-on: [self-hosted, linux]",
    "    steps:",
    `      - if: ${G}`,
    "        run: make",
    "",
  ].join("\n");
  assert.equal(failures(t, text).failures.length, 1);
});

test("hosted jobs need no guard, and a matrix is read value by value", (t) => {
  for (const lines of [
    ["    runs-on: ubuntu-latest"],
    ["    runs-on: [windows-2025]"],
    [
      "    strategy:",
      "      matrix:",
      "        os: [ubuntu-24.04, macos-15]",
      "    runs-on: ${{ matrix.os }}",
    ],
    [
      "    strategy:",
      "      matrix:",
      "        include:",
      "          - { os: ubuntu-24.04, case: pin }",
      "          - { os: windows-2025, case: pin }",
      "    runs-on: ${{ matrix.os }}",
    ],
  ]) {
    const r = failures(t, workflow(lines));
    assert.equal(r.selfHosted, 0, lines.join("\n"));
    assert.deepEqual(r.failures, []);
  }
});

test("negative control: a matrix that names a self-hosted runner needs the guard", (t) => {
  for (const lines of [
    [
      "    strategy:",
      "      matrix:",
      "        include:",
      "          - system: x86_64-linux",
      "            runner: [self-hosted, linux, x64]",
      "          - system: aarch64-darwin",
      "            runner: macos-15",
      "    runs-on: ${{ matrix.runner }}",
    ],
    [
      "    strategy:",
      "      matrix:",
      "        os: [ubuntu-24.04, nixos-ci]",
      "    runs-on: ${{ matrix.os }}",
    ],
    [
      "    strategy:",
      "      matrix:",
      "        os: ${{ fromJSON(needs.plan.outputs.os) }}",
      "    runs-on: ${{ matrix.os }}",
    ],
    ["    runs-on: ${{ matrix.os }}"],
  ]) {
    const r = failures(t, workflow(lines));
    assert.equal(r.failures.length, 1, lines.join("\n"));
    // Control: the same job with the guard passes.
    assert.deepEqual(
      failures(t, workflow([...lines, `    if: ${G}`])).failures,
      [],
      lines.join("\n"),
    );
  }
});

test("a job that calls a reusable workflow is not a runner job", (t) => {
  const text = [
    "on: pull_request",
    "jobs:",
    "  call:",
    "    uses: ./.github/workflows/other.yml",
    "",
  ].join("\n");
  assert.equal(failures(t, text).selfHosted, 0);
});

test("this repository's workflows pass, and the check sees their self-hosted jobs", () => {
  const root = path.join(__dirname, "..");
  const files = chk.defaultFiles(root);
  const r = chk.check(files, root);
  assert.deepEqual(r.failures, []);
  // pins.yml: reprobuild-cache and the Linux pin release build;
  // release-tools.yml: plan, build, verify-msi, assemble and publish.
  assert.ok(r.selfHosted >= 7, `only ${r.selfHosted} self-hosted jobs found`);
});
