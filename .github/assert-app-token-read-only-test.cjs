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

// The check a job runs after its last use of a minted token.
const ASSERT_STEP = [
  "      - name: The minted token was stored nowhere",
  "        env:",
  "          ASSERT_TOKEN: ${{ steps.token.outputs.token }}",
  "        run: bash .github/assert-no-persisted-credential.sh",
];

function workflow(withBlock, rest = ASSERT_STEP) {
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
    ...rest,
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
  "repositories: reprobuild",
];
// The App inputs alone, for refresh-build-auth, whose `repositories` the
// cases set themselves.
const APP = KEY.filter((l) => !l.startsWith("repositories:"));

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
      ...KEY.filter((l) => !l.startsWith("repositories:")),
      "owner: metacraft-labs",
      "permission-contents: write",
    ]),
    "allow.txt": "w.yml\ttoken\tpublishes a release\n",
  });
  const allow = chk.readAllowlist(path.join(dir, "allow.txt"));
  const r = chk.check(["w.yml"], allow, dir);
  // Refused twice over: as a mint, and as an allowlisted one.
  assert.ok(r.failures.length >= 1);
  assert.ok(
    r.failures.every((f) => /names no repositories:/.test(f)),
    r.failures.join("\n"),
  );
});

test("negative control: an allowlisted step with no permission-* input is refused", (t) => {
  const dir = inTemp(t, {
    "w.yml": workflow([...KEY]),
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
    "w.yml": refreshWorkflow([...APP, "repositories: a b", "run: make"]),
  });
  const r = chk.check(["w.yml"], new Set(), dir);
  assert.equal(r.count, 1);
  assert.deepEqual(r.failures, []);
});

test("negative control: refresh-build-auth without repositories, or asking to write, is refused", (t) => {
  for (const [extra, why] of [
    [["run: make"], /without repositories/],
    [
      ["repositories: a", "contents-permission: write", "run: make"],
      /contents-permission: write/,
    ],
    [
      ["repositories: a", "permissions: pull-requests:write", "run: make"],
      /permissions: pull-requests:write/,
    ],
  ]) {
    const dir = inTemp(t, { "w.yml": refreshWorkflow([...APP, ...extra]) });
    const r = chk.check(["w.yml"], new Set(), dir);
    assert.equal(r.failures.length, 1, extra.join(","));
    assert.match(r.failures[0], why);
  }
});

test("an allowlist entry without a reason is rejected", (t) => {
  const dir = inTemp(t, { "a.txt": "w.yml\ttoken\n" });
  assert.throws(() => chk.readAllowlist(path.join(dir, "a.txt")), /reason/);
});

// ---------------------------------------------------------------------------
// Where the token goes.

const READ = [...KEY, "owner: metacraft-labs", "permission-contents: read"];

function failuresOf(t, text) {
  const dir = inTemp(t, { "w.yml": text });
  return chk.check(["w.yml"], new Set(), dir).failures;
}

test("a token in one step's env, in known inputs, checked afterwards, passes", (t) => {
  const text = workflow(READ, [
    "      - uses: actions/checkout@v4",
    "        with:",
    "          repository: metacraft-labs/reprobuild",
    "          token: ${{ steps.token.outputs.token }}",
    "          persist-credentials: false",
    "      - uses: ./setup-reprobuild",
    "        with:",
    "          gh-token: ${{ steps.token.outputs.token }}",
    "      - uses: actions/github-script@v7",
    "        with:",
    "          github-token: ${{ steps.token.outputs.token }}",
    "          script: core.info('x')",
    "      - name: Build",
    "        env:",
    "          STEP_GITHUB_TOKEN: ${{ steps.token.outputs.token }}",
    "        run: |",
    "          . refresh-build-auth/step-token-env.sh",
    "          make",
    ...ASSERT_STEP,
  ]);
  assert.deepEqual(failuresOf(t, text), []);
});

test("negative control: a mint without repositories: is refused", (t) => {
  const f = failuresOf(
    t,
    workflow(READ.filter((l) => !l.startsWith("repositories:"))),
  );
  assert.equal(f.length, 1);
  assert.match(f[0], /w\.yml:9 \(token\): names no repositories:/);
});

test("negative control: skip-token-revoke: true is refused", (t) => {
  const f = failuresOf(t, workflow([...READ, "skip-token-revoke: true"]));
  assert.equal(f.length, 1);
  assert.match(f[0], /skip-token-revoke: true, so the token outlives the job/);
  assert.deepEqual(
    failuresOf(t, workflow([...READ, "skip-token-revoke: false"])),
    [],
  );
});

test("negative control: a token in a job env or a workflow env is refused", (t) => {
  const jobEnv = workflow(READ).replace(
    "    runs-on: ubuntu-latest\n",
    "    runs-on: ubuntu-latest\n    env:\n      GH_TOKEN: ${{ steps.token.outputs.token }}\n",
  );
  const f = failuresOf(t, jobEnv);
  assert.equal(f.length, 1, f.join("\n"));
  assert.match(f[0], /referenced outside any step/);
  const output = workflow(READ).replace(
    "    runs-on: ubuntu-latest\n",
    "    runs-on: ubuntu-latest\n    outputs:\n      token: ${{ steps.token.outputs.token }}\n",
  );
  assert.match(failuresOf(t, output).join("\n"), /referenced outside any step/);
});

test("negative control: a token expanded in a run script is refused", (t) => {
  const f = failuresOf(
    t,
    workflow(READ, [
      '      - run: git clone "https://x:${{ steps.token.outputs.token }}@github.com/o/r"',
      ...ASSERT_STEP,
    ]),
  );
  assert.equal(f.length, 1, f.join("\n"));
  assert.match(f[0], /expanded in 'run', not passed through the step's env/);
});

test("negative control: a token handed to an input that stores it is refused", (t) => {
  for (const [uses, input] of [
    ["metacraft-labs/devops-modules/.github/setup-nix@dev", "nix-github-token"],
    ["./git-auth", "gh-token"],
    ["./setup-nix", "gh-token"],
  ]) {
    const f = failuresOf(
      t,
      workflow(READ, [
        `      - uses: ${uses}`,
        "        with:",
        `          ${input}: \${{ steps.token.outputs.token }}`,
        ...ASSERT_STEP,
      ]),
    );
    assert.equal(f.length, 1, `${uses}: ${f.join("\n")}`);
    assert.match(
      f[0],
      new RegExp(`as '${input}', which is not an input known`),
    );
  }
});

test("negative control: a checkout that persists the token is refused", (t) => {
  for (const persist of [[], ["          persist-credentials: true"]]) {
    const f = failuresOf(
      t,
      workflow(READ, [
        "      - uses: actions/checkout@v4",
        "        with:",
        "          token: ${{ steps.token.outputs.token }}",
        ...persist,
        ...ASSERT_STEP,
      ]),
    );
    assert.equal(f.length, 1, f.join("\n"));
    assert.match(f[0], /without persist-credentials: false/);
  }
});

test("negative control: a step that writes its token variable onward is refused", (t) => {
  for (const line of [
    'echo "GH_TOKEN=$TOK" >> "$GITHUB_ENV"',
    'echo "t=${TOK}" >> "$GITHUB_OUTPUT"',
    'git config --global http.extraheader "AUTHORIZATION: bearer $TOK"',
    'echo "access-tokens = github.com=$TOK" >> ~/.config/nix/nix.conf',
    'printf "machine github.com password %s" "$TOK" > ~/.netrc',
  ]) {
    const f = failuresOf(
      t,
      workflow(READ, [
        "      - env:",
        "          TOK: ${{ steps.token.outputs.token }}",
        "        run: |",
        "          set -e",
        `          ${line}`,
        ...ASSERT_STEP,
      ]),
    );
    assert.equal(f.length, 1, `${line}: ${f.join("\n")}`);
    assert.match(f[0], /writes TOK where a later step or job reads it/);
  }
  // Control: the same sinks written without the token pass.
  assert.deepEqual(
    failuresOf(
      t,
      workflow(READ, [
        "      - env:",
        "          TOK: ${{ steps.token.outputs.token }}",
        "        run: |",
        '          echo "done=1" >> "$GITHUB_OUTPUT"',
        '          curl -H @- https://api.github.com <<<"Authorization: Bearer $TOK"',
        ...ASSERT_STEP,
      ]),
    ),
    [],
  );
});

test("negative control: a job with no check after the token's last use is refused", (t) => {
  const use = [
    "      - env:",
    "          GH_TOKEN: ${{ steps.token.outputs.token }}",
    "        run: gh api /user",
  ];
  for (const [rest, why] of [
    [[...use], "no check at all"],
    [[...ASSERT_STEP, ...use], "the check runs before the last use"],
    [
      [...use, "      - run: bash .github/assert-no-persisted-credential.sh"],
      "the check is not given the token",
    ],
    [
      [
        ...use,
        "      - env:",
        "          GH_TOKEN: ${{ steps.token.outputs.token }}",
        "        run: bash .github/assert-no-persisted-credential.sh",
      ],
      "the token is not in an ASSERT_TOKEN* variable",
    ],
  ]) {
    const f = failuresOf(t, workflow(READ, rest));
    assert.equal(f.length, 1, `${why}: ${f.join("\n")}`);
    assert.match(
      f[0],
      /\(job build\): no step after the last use of token runs assert-no-persisted-credential\.sh/,
      why,
    );
  }
});

test("two tokens in a job are each checked after their own last use", (t) => {
  const second = [
    "      - name: Fresh token",
    "        id: fresh",
    "        uses: actions/create-github-app-token@v2",
    "        with:",
    ...READ.map((l) => "          " + l),
    "      - env:",
    "          GH_TOKEN: ${{ steps.fresh.outputs.token }}",
    "        run: gh api /user",
  ];
  const assertFresh = [
    "      - env:",
    "          ASSERT_TOKEN_FRESH: ${{ steps.fresh.outputs.token }}",
    "        run: bash .github/assert-no-persisted-credential.sh",
  ];
  assert.deepEqual(
    failuresOf(t, workflow(READ, [...ASSERT_STEP, ...second, ...assertFresh])),
    [],
  );
  const f = failuresOf(t, workflow(READ, [...ASSERT_STEP, ...second]));
  assert.equal(f.length, 1, f.join("\n"));
  assert.match(f[0], /last use of fresh runs/);
});

test("refresh-build-auth with run keeps its token; without run it is a mint like any other", (t) => {
  const withRun = refreshWorkflow([...KEY, "run: make"]);
  assert.deepEqual(failuresOf(t, withRun), []);
  const withoutRun =
    refreshWorkflow([...KEY]) +
    [
      "      - env:",
      "          GH_TOKEN: ${{ steps.build.outputs.token }}",
      "        run: gh api /user",
      "",
    ].join("\n");
  const f = failuresOf(t, withoutRun);
  assert.equal(f.length, 1, f.join("\n"));
  assert.match(f[0], /last use of build runs/);
});

test("the step parser reads env, with and run of a step, and the job's steps", () => {
  const { jobs } = chk.jobsOf(
    [
      "jobs:",
      "  a:",
      "    steps:",
      "      - name: one",
      "        env:",
      "          X: 1",
      "        run: |",
      "          echo $X",
      "",
      "          # a comment in the script",
      "      - uses: actions/checkout@v4",
      "        with:",
      "          token: t",
      "  b:",
      "    steps:",
      "    - run: true",
      "",
    ].join("\n"),
  );
  assert.deepEqual(
    jobs.map((j) => [j.name, j.steps.length]),
    [
      ["a", 2],
      ["b", 1],
    ],
  );
  const [one, two] = jobs[0].steps;
  assert.equal(one.env.get("X").value, "1");
  assert.ok(one.run.some((r) => r.text.includes("echo $X")));
  assert.ok(one.run.some((r) => r.text.includes("# a comment")));
  assert.equal(two.with.get("token").value, "t");
  assert.equal(two.keys.get("uses"), "actions/checkout@v4");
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
