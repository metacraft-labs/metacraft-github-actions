// Tests for assert-app-token-read-only.cjs, each with a negative control: a
// fixture the check must refuse, so a check that silently passes everything
// fails here.
"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const chk = require("./assert-app-token-read-only.cjs");

function workflow(withBlock) {
  return [
    "on: push",
    "jobs:",
    "  build:",
    "    runs-on: ubuntu-latest",
    "    steps:",
    "      - uses: actions/checkout@v4",
    "      - name: Generate CI token",
    "        id: token",
    "        uses: actions/create-github-app-token@v2",
    "        with:",
    ...withBlock.map((l) => "          " + l),
    "      - run: make",
    "",
  ].join("\n");
}

function inTemp(t, files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "app-token-check-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  for (const [name, text] of Object.entries(files)) {
    fs.mkdirSync(path.dirname(path.join(dir, name)), { recursive: true });
    fs.writeFileSync(path.join(dir, name), text);
  }
  return dir;
}

const KEY = [
  "app-id: ${{ secrets.CI_CLONE_APP_ID }}",
  "private-key: ${{ secrets.CI_CLONE_APP_PRIVATE_KEY }}",
];

test("a contents: read request passes", (t) => {
  const dir = inTemp(t, {
    "w.yml": workflow([...KEY, "permission-contents: read"]),
  });
  const r = chk.check(["w.yml"], new Set(), dir);
  assert.equal(r.count, 1);
  assert.deepEqual(r.failures, []);
});

test("negative control: a step with no permission-* input is refused", (t) => {
  const dir = inTemp(t, {
    "w.yml": workflow([...KEY, "owner: metacraft-labs"]),
  });
  const r = chk.check(["w.yml"], new Set(), dir);
  assert.equal(r.failures.length, 1);
  assert.match(
    r.failures[0],
    /^w\.yml:9 \(token\): requests no permission-\* input/,
  );
});

test("negative control: write or extra permissions are refused", (t) => {
  for (const extra of [
    ["permission-contents: write"],
    [
      "permission-contents: read",
      "permission-organization-self-hosted-runners: write",
    ],
    ["permission-contents: read", "permission-pull-requests: write"],
  ]) {
    const dir = inTemp(t, { "w.yml": workflow([...KEY, ...extra]) });
    const r = chk.check(["w.yml"], new Set(), dir);
    assert.equal(r.failures.length, 1, extra.join(","));
  }
});

test("metadata: read is allowed beside contents: read", (t) => {
  const dir = inTemp(t, {
    "w.yml": workflow([
      ...KEY,
      "permission-contents: read",
      "permission-metadata: read",
    ]),
  });
  assert.deepEqual(chk.check(["w.yml"], new Set(), dir).failures, []);
});

const SCOPED_WRITE = [
  ...KEY,
  "owner: metacraft-labs",
  "repositories: packages",
  "permission-contents: write",
];

test("an allowlisted step passes, and only that step", (t) => {
  const dir = inTemp(t, {
    "w.yml": workflow(SCOPED_WRITE),
    "allow.txt": "w.yml\ttoken\tpublishes a release\n",
  });
  const allow = chk.readAllowlist(path.join(dir, "allow.txt"));
  assert.deepEqual(chk.check(["w.yml"], allow, dir).failures, []);
  const other = chk.readAllowlist(
    path.join(inTemp(t, { "a.txt": "w.yml\tother\twhy\n" }), "a.txt"),
  );
  assert.equal(chk.check(["w.yml"], other, dir).failures.length, 1);
});

test("negative control: an allowlisted write without repositories: is refused", (t) => {
  const dir = inTemp(t, {
    "w.yml": workflow([
      ...KEY,
      "owner: metacraft-labs",
      "permission-contents: write",
    ]),
    "allow.txt": "w.yml\ttoken\tpublishes a release\n",
  });
  const allow = chk.readAllowlist(path.join(dir, "allow.txt"));
  const r = chk.check(["w.yml"], allow, dir);
  assert.equal(r.failures.length, 1);
  assert.match(r.failures[0], /names no repositories:/);
});

test("negative control: an allowlisted step with no permission-* input is refused", (t) => {
  const dir = inTemp(t, {
    "w.yml": workflow([...KEY, "repositories: packages"]),
    "allow.txt": "w.yml\ttoken\tpublishes a release\n",
  });
  const allow = chk.readAllowlist(path.join(dir, "allow.txt"));
  const r = chk.check(["w.yml"], allow, dir);
  assert.equal(r.failures.length, 1);
  assert.match(r.failures[0], /requests no permission-contents input/);
});

function refreshWorkflow(withBlock) {
  return [
    "on: push",
    "jobs:",
    "  build:",
    "    runs-on: ubuntu-latest",
    "    steps:",
    "      - name: Build",
    "        id: build",
    "        uses: ./refresh-build-auth",
    "        with:",
    ...withBlock.map((l) => "          " + l),
    "",
  ].join("\n");
}

test("a refresh-build-auth step that names its repositories passes", (t) => {
  const dir = inTemp(t, {
    "w.yml": refreshWorkflow([...KEY, "repositories: a b", "run: make"]),
  });
  const r = chk.check(["w.yml"], new Set(), dir);
  assert.equal(r.count, 1);
  assert.deepEqual(r.failures, []);
});

test("negative control: refresh-build-auth without repositories, or asking to write, is refused", (t) => {
  for (const [extra, why] of [
    [["run: make"], /without repositories/],
    [
      ["repositories: a", "contents-permission: write"],
      /contents-permission: write/,
    ],
    [
      ["repositories: a", "permissions: pull-requests:write"],
      /permissions: pull-requests:write/,
    ],
  ]) {
    const dir = inTemp(t, { "w.yml": refreshWorkflow([...KEY, ...extra]) });
    const r = chk.check(["w.yml"], new Set(), dir);
    assert.equal(r.failures.length, 1, extra.join(","));
    assert.match(r.failures[0], why);
  }
});

test("an allowlist entry without a reason is rejected", (t) => {
  const dir = inTemp(t, { "a.txt": "w.yml\ttoken\n" });
  assert.throws(() => chk.readAllowlist(path.join(dir, "a.txt")), /reason/);
});

test("this repository's own workflows and actions pass", () => {
  const root = path.join(__dirname, "..");
  const files = [];
  for (const f of fs.readdirSync(path.join(root, ".github", "workflows")))
    if (/\.ya?ml$/.test(f)) files.push(path.join(".github", "workflows", f));
  const r = chk.check(
    files,
    chk.readAllowlist(
      path.join(root, ".github", "app-token-write-allowlist.txt"),
    ),
    root,
  );
  assert.ok(r.count > 0, "the scan found no token-minting step");
  assert.deepEqual(r.failures, []);
});
