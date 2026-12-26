// Contract suite for setup-dev-env's own token (action-token.cjs) and its
// wiring in action.yml. GitHub's App and installation endpoints are a
// loopback stand-in that verifies the App JWT and records every request.
// `core` is a recorder that refuses exportVariable / addPath: the token is a
// step output only. Every check that something is absent has a control or a
// mutant that puts it there.
"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const crypto = require("node:crypto");
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");
const { spawn } = require("node:child_process");

const HERE = __dirname;
const MODULE = path.join(HERE, "action-token.cjs");
const { publicKey, privateKey } = crypto.generateKeyPairSync("rsa", {
  modulusLength: 2048,
  publicKeyEncoding: { type: "spki", format: "pem" },
  privateKeyEncoding: { type: "pkcs8", format: "pem" },
});

/** Loopback stand-in: org installation, token mint, revoke, repo listing. */
function fakeGitHub(
  t,
  { grant, readable = {}, scopes = {}, failedRevokes = 0 } = {},
) {
  const seen = [];
  const answers = [];
  const live = new Set();
  const server = http.createServer((req, res) => {
    let body = "";
    req.on("data", (c) => (body += c));
    req.on("end", () => {
      const auth = (req.headers.authorization || "").replace(/^Bearer /, "");
      const reply = (status, json) => {
        res.writeHead(status, { "content-type": "application/json" });
        res.end(json === undefined ? "" : JSON.stringify(json));
      };
      seen.push({ method: req.method, url: req.url, auth, body });
      if (req.method === "DELETE" && req.url === "/installation/token") {
        if (failedRevokes-- > 0) return reply(502, { message: "Bad gateway" });
        if (!live.has(auth)) return reply(401, { message: "Bad credentials" });
        live.delete(auth);
        return reply(204);
      }
      if (
        req.method === "GET" &&
        req.url.startsWith("/installation/repositories")
      ) {
        const repos = readable[auth];
        if (!repos) return reply(401, { message: "Bad credentials" });
        const page = Number(
          new URL(req.url, "http://x").searchParams.get("page") || 1,
        );
        const slice = repos.slice((page - 1) * 100, page * 100);
        // A name alone is a read-only repository; an object says more.
        return reply(200, {
          total_count: repos.length,
          repositories: slice.map((r) =>
            typeof r === "string"
              ? {
                  full_name: r,
                  permissions: {
                    admin: false,
                    maintain: false,
                    push: false,
                    triage: false,
                    pull: true,
                  },
                }
              : r,
          ),
        });
      }
      if (req.method === "GET" && req.url === "/rate_limit") {
        // A personal access token: GitHub names its scopes in a header.
        if (!(auth in scopes))
          return reply(401, { message: "Bad credentials" });
        const headers = { "content-type": "application/json" };
        if (scopes[auth] !== null) headers["x-oauth-scopes"] = scopes[auth];
        res.writeHead(200, headers);
        return res.end("{}");
      }
      const [h, p, s] = auth.split(".");
      const valid = crypto.verify(
        "RSA-SHA256",
        Buffer.from(h + "." + p),
        publicKey,
        Buffer.from(s || "", "base64url"),
      );
      if (!valid) return reply(401, { message: "bad JWT" });
      if (
        req.method === "GET" &&
        req.url === "/orgs/metacraft-labs/installation"
      )
        return reply(200, { id: 77 });
      if (
        req.method === "POST" &&
        req.url === "/app/installations/77/access_tokens"
      ) {
        const asked = JSON.parse(body || "{}");
        const token = `ghs_action_sentinel_${crypto.randomUUID()}`;
        live.add(token);
        const answer = {
          token,
          permissions: { ...(asked.permissions || {}), metadata: "read" },
          repository_selection: asked.repositories ? "selected" : "all",
          repositories: (asked.repositories || []).map((name) => ({ name })),
        };
        const given = grant ? grant(answer) : answer;
        answers.push(given);
        return reply(201, given);
      }
      return reply(404, { message: "Not Found" });
    });
  });
  return new Promise((resolve) => {
    server.listen(0, "127.0.0.1", () => {
      t.after(() => server.close());
      resolve({
        url: `http://127.0.0.1:${server.address().port}`,
        seen,
        answers,
        live,
        minted: () =>
          seen
            .filter((r) => r.method === "POST")
            .map((r) => JSON.parse(r.body)),
        revoked: () =>
          seen.filter((r) => r.method === "DELETE").map((r) => r.auth),
      });
    });
  });
}

/** A recording `core`; anything that would reach a later step throws. */
function recorder() {
  const out = { outputs: {}, secrets: [] };
  out.core = {
    setOutput: (k, v) => (out.outputs[k] = v),
    setSecret: (v) => out.secrets.push(v),
    exportVariable: () => {
      throw new Error("exportVariable reaches later steps");
    },
    addPath: () => {
      throw new Error("addPath reaches later steps");
    },
  };
  return out;
}

function load(file = MODULE) {
  delete require.cache[require.resolve(file)];
  return require(file);
}

function env(gh, extra) {
  return {
    GITHUB_API_URL: gh.url,
    TOKEN_OWNERS: "metacraft-labs",
    MCL_EVENT_NAME: "push",
    MCL_REPOSITORY: "metacraft-labs/consumer",
    MCL_REF: "refs/heads/agents",
    MCL_PULL_REQUEST: "false",
    ...extra,
  };
}

test("app-id: a contents:read token for exactly the named repositories, revoked at the end", async (t) => {
  const gh = await fakeGitHub(t);
  const r = recorder();
  const m = load();
  await m.acquire(
    r.core,
    env(gh, {
      APP_ID: "123",
      APP_PRIVATE_KEY: privateKey,
      REPOSITORIES: "runquota, metacraft-labs/io-mon",
    }),
  );
  assert.deepEqual(gh.minted(), [
    { repositories: ["runquota", "io-mon"], permissions: { contents: "read" } },
  ]);
  const token = r.outputs.token;
  assert.match(token, /^ghs_action_sentinel_/);
  assert.equal(r.outputs.minted, "true");
  assert.ok(r.secrets.includes(token), "the token is masked");
  assert.ok(gh.live.has(token));
  await m.revoke(r.core, env(gh, { TOKEN: token, MINTED: "true" }));
  assert.deepEqual(gh.revoked(), [token]);
  assert.ok(!gh.live.has(token), "revoked");
});

test("app-id: a grant wider than asked is revoked and fails the step", async (t) => {
  const gh = await fakeGitHub(t, {
    grant: (a) => ({
      ...a,
      permissions: { ...a.permissions, contents: "write" },
    }),
  });
  const r = recorder();
  await assert.rejects(
    load().acquire(
      r.core,
      env(gh, {
        APP_ID: "1",
        APP_PRIVATE_KEY: privateKey,
        REPOSITORIES: "runquota",
      }),
    ),
    /carries more than requested.*contents:write/,
  );
  assert.equal(gh.revoked().length, 1);
  assert.equal(r.outputs.token, undefined);
});

test("app-id: an all-repositories grant is refused", async (t) => {
  const gh = await fakeGitHub(t, {
    grant: (a) => ({ ...a, repository_selection: "all" }),
  });
  await assert.rejects(
    load().acquire(
      recorder().core,
      env(gh, {
        APP_ID: "1",
        APP_PRIVATE_KEY: privateKey,
        REPOSITORIES: "runquota",
      }),
    ),
    /repository selection 'all'/,
  );
  assert.equal(gh.revoked().length, 1);
});

test("repositories stays under token-owner; without it the call is compatibility mode", async (t) => {
  const gh = await fakeGitHub(t);
  const m = load();
  // No repositories: compatibility mode; see the compatibility tests.
  const r = recorder();
  await m.acquire(
    r.core,
    env(gh, {
      GH_TOKEN_INPUT: "x",
      REPOSITORIES: " ",
      MCL_EVENT_NAME: "push",
    }),
    BEFORE_END,
  );
  assert.equal(r.outputs.compat, "gh-token");
  await assert.rejects(
    m.acquire(
      recorder().core,
      env(gh, {
        APP_ID: "1",
        APP_PRIVATE_KEY: privateKey,
        REPOSITORIES: "evil-org/x",
      }),
    ),
    /not under token-owner/,
  );
  await assert.rejects(
    m.acquire(
      recorder().core,
      env(gh, { APP_ID: "1", REPOSITORIES: "runquota" }),
    ),
    /together or not at all/,
  );
  assert.deepEqual(gh.minted(), [], "nothing was minted");
});

test("gh-token: accepted only when it reads nothing outside repositories", async (t) => {
  const scoped = "ghs_caller_scoped";
  const wide = "ghs_caller_wide";
  const many = Array.from({ length: 150 }, (_, i) => `metacraft-labs/r${i}`);
  const gh = await fakeGitHub(t, {
    readable: {
      [scoped]: ["metacraft-labs/runquota"],
      [wide]: ["metacraft-labs/runquota", "metacraft-labs/infra"],
      ghs_paged: many,
    },
  });
  const m = load();
  const r = recorder();
  await m.acquire(
    r.core,
    env(gh, { GH_TOKEN_INPUT: scoped, REPOSITORIES: "runquota io-mon" }),
  );
  assert.equal(r.outputs.token, scoped);
  assert.equal(
    r.outputs.minted,
    "false",
    "a caller's token is the caller's to revoke",
  );
  assert.ok(r.secrets.includes(scoped));
  // CONTROL: a token that can read one more repository is refused.
  await assert.rejects(
    m.acquire(
      recorder().core,
      env(gh, { GH_TOKEN_INPUT: wide, REPOSITORIES: "runquota" }),
    ),
    /outside `repositories` \(metacraft-labs\/infra\)/,
  );
  // Every page is read: repository 150 is outside a list of the first 149.
  await assert.rejects(
    m.acquire(
      recorder().core,
      env(gh, {
        GH_TOKEN_INPUT: "ghs_paged",
        REPOSITORIES: many.slice(0, 149).join(" "),
      }),
    ),
    /metacraft-labs\/r149/,
  );
  // A token GitHub cannot list repositories for (a PAT, an expired token).
  await assert.rejects(
    m.acquire(
      recorder().core,
      env(gh, { GH_TOKEN_INPUT: "ghp_pat", REPOSITORIES: "runquota" }),
    ),
    /answered HTTP 401/,
  );
  await m.revoke(recorder().core, env(gh, { TOKEN: scoped, MINTED: "false" }));
  assert.deepEqual(gh.revoked(), [], "a caller's token is not revoked");
});

test("no credential: no token, anonymous fetches", async (t) => {
  const gh = await fakeGitHub(t);
  const r = recorder();
  await load().acquire(r.core, env(gh, {}));
  assert.equal(r.outputs.token, "");
  assert.equal(r.outputs.minted, "false");
  assert.deepEqual(gh.seen, []);
});

test("MUTANT: an acquire that exports the token to later steps is caught", async (t) => {
  const gh = await fakeGitHub(t);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "action-token-mutant-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const source = fs
    .readFileSync(MODULE, "utf8")
    .replace(
      'require("../refresh-build-auth/scoped-token.cjs")',
      JSON.stringify(
        path.join(HERE, "../refresh-build-auth/scoped-token.cjs"),
      ).replace(/^/, "require(") + ")",
    )
    .replaceAll(
      'core.setOutput("token", token);',
      'core.setOutput("token", token); core.exportVariable("GH_TOKEN", token);',
    );
  assert.match(source, /exportVariable\("GH_TOKEN"/, "the mutation applied");
  fs.writeFileSync(path.join(dir, "action-token.cjs"), source);
  await assert.rejects(
    load(path.join(dir, "action-token.cjs")).acquire(
      recorder().core,
      env(gh, {
        APP_ID: "1",
        APP_PRIVATE_KEY: privateKey,
        REPOSITORIES: "runquota",
      }),
    ),
    /exportVariable reaches later steps/,
  );
});

test("the module writes no file command and no file", () => {
  const source = fs.readFileSync(MODULE, "utf8");
  for (const forbidden of [
    "GITHUB_ENV",
    "GITHUB_PATH",
    "exportVariable",
    "writeFile",
    "appendFile",
    "netrc",
    "access-tokens",
  ])
    assert.ok(
      !source
        .split("\n")
        .filter((l) => !l.trim().startsWith("//"))
        .join("\n")
        .includes(forbidden),
      forbidden,
    );
});

// ---------------------------------------------------------------------------
// compat-revoke: the node action that revokes the compatibility token when
// the job ends.
// ---------------------------------------------------------------------------
const REVOKE_DIR = path.join(HERE, "compat-revoke");

/** What is wrong with a compat-revoke action.yml, as strings; [] when right. */
function revokeActionProblems(text) {
  const problems = [];
  if (!/^ {2}using: node20$/m.test(text)) problems.push("not a node20 action");
  if (!/^ {2}main: main\.cjs$/m.test(text))
    problems.push("main is not main.cjs");
  if (!/^ {2}post: post\.cjs$/m.test(text)) problems.push("no post step");
  // The post step must run whether the job passed, failed or was cancelled.
  if (!/^ {2}post-if: always\(\)$/m.test(text))
    problems.push("the post step does not always run");
  const inputs = (text.split(/^inputs:\n/m)[1] || "").split(/^\S/m)[0];
  const names = [...inputs.matchAll(/^ {2}([A-Za-z0-9_-]+):/gm)].map(
    (m) => m[1],
  );
  if (JSON.stringify(names) !== JSON.stringify(["token"]))
    problems.push(`inputs are ${names.join(", ")}, not token alone`);
  if (/private-key|APP_PRIVATE_KEY/i.test(text))
    problems.push("names a private key");
  return problems;
}

/** Run a node script the way the runner runs a node action's main or post. */
function runNode(file, env) {
  // Asynchronously: the loopback GitHub answers from this process.
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [file], { env });
    let stdout = "";
    child.stdout.on("data", (d) => (stdout += d));
    child.stderr.on("data", (d) => (stdout += d));
    child.on("exit", (code) => resolve({ status: code, stdout, stderr: "" }));
  });
}

test("compat-revoke: the main step records the token and the post step revokes it", async (t) => {
  const gh = await fakeGitHub(t);
  const token = "ghs_compat_revoke_sentinel";
  gh.live.add(token);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "compat-revoke-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const state = path.join(dir, "state");
  fs.writeFileSync(state, "");
  const main = await runNode(path.join(REVOKE_DIR, "main.cjs"), {
    PATH: process.env.PATH,
    INPUT_TOKEN: token,
    GITHUB_STATE: state,
  });
  assert.equal(main.status, 0, main.stdout + main.stderr);
  assert.match(main.stdout, new RegExp("::add-mask::" + token));
  assert.deepEqual(gh.revoked(), [], "main revokes nothing");
  // The runner hands the post step the state as STATE_<name>.
  const m = /^token<<(\S+)\n([\s\S]*?)\n\1$/m.exec(
    fs.readFileSync(state, "utf8"),
  );
  assert.ok(m, "the token is in the action's state");
  const post = await runNode(path.join(REVOKE_DIR, "post.cjs"), {
    PATH: process.env.PATH,
    STATE_token: m[2],
    GITHUB_API_URL: gh.url,
  });
  assert.equal(post.status, 0, post.stdout + post.stderr);
  assert.deepEqual(gh.revoked(), [token]);
  assert.ok(!gh.live.has(token), "revoked");
  // A second post (a token already gone) still passes: 401 is revoked.
  const again = await runNode(path.join(REVOKE_DIR, "post.cjs"), {
    PATH: process.env.PATH,
    STATE_token: m[2],
    GITHUB_API_URL: gh.url,
  });
  assert.equal(again.status, 0, again.stdout + again.stderr);
  // No token: main refuses, so nothing is recorded as if it were one.
  const none = await runNode(path.join(REVOKE_DIR, "main.cjs"), {
    PATH: process.env.PATH,
    INPUT_TOKEN: "",
    GITHUB_STATE: state,
  });
  assert.equal(none.status, 1);
});

test("compat-revoke: the revocation is a post step that runs on failure and cancellation too", () => {
  const text = fs.readFileSync(path.join(REVOKE_DIR, "action.yml"), "utf8");
  assert.deepEqual(revokeActionProblems(text), []);
  // The post step reads only its state, never the job's outcome.
  const post = fs.readFileSync(path.join(REVOKE_DIR, "post.cjs"), "utf8");
  assert.doesNotMatch(post, /job\.status|JOB_STATUS|failure|success\(\)/);
});

test("MUTANT: a compat-revoke whose post step runs only on success is caught", () => {
  const text = fs.readFileSync(path.join(REVOKE_DIR, "action.yml"), "utf8");
  for (const [what, mutated] of [
    [
      "post-if success()",
      text.replace("post-if: always()", "post-if: success()"),
    ],
    ["post-if dropped", text.replace("  post-if: always()\n", "")],
    ["no post step", text.replace("  post: post.cjs\n", "")],
    [
      "a key input",
      text.replace(
        "inputs:\n",
        "inputs:\n  private-key:\n    description: k\n",
      ),
    ],
  ]) {
    assert.notEqual(mutated, text, `${what}: the mutation applied`);
    assert.notDeepEqual(revokeActionProblems(mutated), [], what);
  }
});

// ---------------------------------------------------------------------------
// Wiring in action.yml.
// ---------------------------------------------------------------------------
const ACTION = fs.readFileSync(path.join(HERE, "action.yml"), "utf8");
const STEPS = ACTION.split("\n  steps:\n")[1]
  .split(/\n    - name: /)
  .slice(1);
const stepNamed = (n) => STEPS.find((s) => s.split("\n")[0] === n);

test("wiring: the token is acquired first and revoked last, whatever happened", () => {
  const names = STEPS.map((s) => s.split("\n")[0]);
  const acquire = names.indexOf("Acquire this action's GitHub token");
  const revoke = names.indexOf("Revoke this action's GitHub token");
  assert.ok(acquire >= 0 && acquire <= 1, `acquire is step ${acquire}`);
  assert.equal(revoke, names.length - 1, "revoke is the last step");
  assert.match(
    stepNamed(names[revoke]),
    /if: \$\{\{ always\(\) && steps\.action-token\.outputs\.minted == 'true' && steps\.action-token\.outputs\.compat != 'true' \}\}/,
  );
  const check = names.indexOf(
    "Check that later steps get no GitHub credential",
  );
  assert.ok(
    check > 0 && check < revoke,
    "the closing check runs, before the revocation",
  );
  assert.doesNotMatch(
    stepNamed(names[check]),
    /\n      if:/,
    "the closing check always runs",
  );
});

const ACQUIRE = "Acquire this action's GitHub token";
const DUE =
  "steps.action-token.outputs.minted == 'true' && steps.repro-cli.outputs.install-source == 'source'";
// The rest of the replacing step's `if:`, and the condition on which the
// acquiring step gets the key.
const RUNNER_HEAD_CHECK =
  " && !startsWith(github.ref, 'refs/heads/gh-readonly-queue/') && (github.event.pull_request && github.event.pull_request.head.repo.full_name == github.repository || !github.event.pull_request && contains('|push|release|repository_dispatch|schedule|workflow_dispatch|', format('|{0}|', github.event_name)))";
const REMINT = "Replace the token after a long install";
const EITHER =
  "${{ steps.second-token.outputs.token || steps.action-token.outputs.token }}";

test("wiring: the key reaches the two minting steps only, gh-token the first only", () => {
  const acquire = stepNamed("Acquire this action's GitHub token");
  for (const input of [
    "&& inputs.app-private-key || '' }}",
    "inputs.app-private-key",
    "inputs.gh-token }}",
    "inputs.app-id }}",
  ]) {
    const holders = STEPS.filter((s) => s.includes(input));
    const want = /gh-token|\|\|/.test(input)
      ? [acquire]
      : [acquire, stepNamed(REMINT)];
    assert.deepEqual(holders, want, input);
  }
});

test("wiring: the token is handed by env: or with: to the action's own steps, never to a file command", () => {
  const uses = ACTION.split("\n").filter(
    (l) => !/^ *#/.test(l) && l.includes("-token.outputs.token }}"),
  );
  assert.ok(uses.length >= 5, "the action's fetching steps use it");
  for (const line of uses)
    assert.match(
      line,
      /^ {8}(GH_TOKEN|STEP_GITHUB_TOKEN|TOKEN|SECOND_TOKEN|MCL_COMPAT_TOKEN|gh-token|token): \$\{\{ steps\.(second-token\.outputs\.token|action-token\.outputs\.token|second-token\.outputs\.token \|\| steps\.action-token\.outputs\.token) \}\}$/,
      line,
    );
  assert.doesNotMatch(
    ACTION,
    /job-credentials\.cjs|nix-auth\.cjs|Configure (Git|Nix) authentication \(reprobuild\)/,
  );
  for (const nested of ACTION.matchAll(
    /uses: metacraft-labs\/metacraft-github-actions\/setup-nix@[0-9a-f]{40}\n {6}with:\n((?: {8}.*\n)+)/g,
  ))
    assert.doesNotMatch(
      nested[1],
      /gh-token|token-owner/,
      "setup-nix is handed no token",
    );
});

// ---------------------------------------------------------------------------
// Compatibility mode: app-id/app-private-key without repositories, until
// 2027-02-01. A read-only token for the repositories derived from the
// checkout, handed to the job's later steps and revoked when the job ends.
// ---------------------------------------------------------------------------
const BEFORE_END = () => new Date("2027-01-31T23:59:59Z");
const DAY_BEFORE_END = () => new Date("2027-01-30T23:59:59Z");
const AT_END = () => new Date("2027-02-01T00:00:00Z");
const DERIVED = [
  "codetracer",
  "io-mon",
  "nim-stackable-hooks",
  "reprobuild",
  "runquota",
];

/** A consumer checkout whose locks and sibling list name DERIVED (and more). */
function consumerCheckout(t, { locks = true } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "compat-consumer-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  if (!locks) return root;
  fs.writeFileSync(
    path.join(root, "flake.lock"),
    JSON.stringify({
      nodes: {
        root: { inputs: { runquota: "runquota" } },
        runquota: {
          locked: {
            type: "github",
            owner: "metacraft-labs",
            repo: "runquota",
            rev: "a",
          },
          original: {
            type: "github",
            owner: "metacraft-labs",
            repo: "runquota",
          },
        },
        nixpkgs: {
          locked: { type: "github", owner: "NixOS", repo: "nixpkgs", rev: "b" },
          original: { type: "indirect", id: "nixpkgs" },
        },
        iomon: {
          locked: {
            type: "git",
            url: "https://github.com/metacraft-labs/io-mon.git",
            rev: "c",
          },
          original: {
            type: "git",
            url: "https://github.com/metacraft-labs/io-mon.git?ref=dev",
          },
        },
      },
      root: "root",
      version: 7,
    }),
  );
  fs.writeFileSync(
    path.join(root, "repro.lock"),
    'deps = [\n  { name = "nim-stackable-hooks", url = "https://github.com/metacraft-labs/nim-stackable-hooks", revision = "d" },\n' +
      '  { name = "x", url = "https://github.com/other-org/x", revision = "e" }\n]\n',
  );
  fs.mkdirSync(path.join(root, ".github"));
  fs.writeFileSync(
    path.join(root, ".github", "sibling-repos"),
    "# siblings\ncodetracer\nmetacraft-labs/reprobuild=abc123\nother-org/y\n",
  );
  return root;
}

/** The environment the action-token step gets in a compatibility-mode push run. */
function compatEnv(gh, consumer, extra = {}) {
  return env(gh, {
    APP_ID: "123",
    APP_PRIVATE_KEY: privateKey,
    GITHUB_WORKSPACE: consumer,
    MCL_CONSUMER_ROOT: ".",
    MCL_EVENT_NAME: "push",
    MCL_REPOSITORY: "metacraft-labs/consumer",
    MCL_PULL_REQUEST: "false",
    GITHUB_REPOSITORY: "metacraft-labs/consumer",
    GITHUB_WORKFLOW_REF:
      "metacraft-labs/consumer/.github/workflows/ci.yml@refs/heads/main",
    GITHUB_JOB: "build",
    GITHUB_ACTION: "__metacraft-labs_metacraft-github-actions",
    GITHUB_SERVER_URL: "https://github.com",
    GITHUB_RUN_ID: "42",
    GITHUB_RUN_ATTEMPT: "1",
    ...extra,
  });
}

/** console.log lines printed while `fn` runs. */
async function printed(fn) {
  const lines = [];
  const original = console.log;
  console.log = (...a) => lines.push(a.join(" "));
  try {
    await fn();
  } finally {
    console.log = original;
  }
  return lines;
}

/** The checks on GitHub's ANSWER to a compatibility mint: read-only. */
function assertCompatGrant(answer) {
  assert.ok(answer, "nothing was minted");
  assert.deepEqual(answer.permissions, { contents: "read", metadata: "read" });
}

/** compat-token.cjs's source, runnable from another directory. */
function compatTokenSource() {
  return fs
    .readFileSync(path.join(HERE, "compat-token.cjs"), "utf8")
    .replace(
      'require("../refresh-build-auth/nix-access-tokens.cjs")',
      "require(" +
        JSON.stringify(
          path.join(HERE, "../refresh-build-auth/nix-access-tokens.cjs"),
        ) +
        ")",
    );
}

/** Load a copy of action-token.cjs with `edits` applied ([from, to] pairs). */
function mutant(t, edits) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "action-token-mutant-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  let source = fs
    .readFileSync(MODULE, "utf8")
    .replace(
      'require("../refresh-build-auth/scoped-token.cjs")',
      "require(" +
        JSON.stringify(
          path.join(HERE, "../refresh-build-auth/scoped-token.cjs"),
        ) +
        ")",
    );
  for (const [from, to] of edits) {
    assert.ok(source.includes(from), `mutation target not found: ${from}`);
    source = source.replace(from, to);
  }
  fs.writeFileSync(path.join(dir, "action-token.cjs"), source);
  return load(path.join(dir, "action-token.cjs"));
}

test("compatibility mode: a read-only token, a warning naming the caller and what to pass", async (t) => {
  const gh = await fakeGitHub(t);
  const consumer = consumerCheckout(t);
  const r = recorder();
  const lines = await printed(() =>
    load().acquire(r.core, compatEnv(gh, consumer), BEFORE_END),
  );
  // The request: explicit contents:read and metadata:read, no repository list.
  assert.deepEqual(gh.minted(), [
    { permissions: { contents: "read", metadata: "read" } },
  ]);
  // GitHub's answer: what the token really carries.
  assert.equal(gh.answers.length, 1);
  assertCompatGrant(gh.answers[0]);
  assert.equal(r.outputs.compat, "true");
  assert.equal(r.outputs.minted, "true");
  assert.ok(r.secrets.includes(r.outputs.token));
  assert.ok(gh.live.has(r.outputs.token), "not revoked here: the job holds it");
  // One warning line, in the shape the migration list is grepped by.
  const warnings = lines.filter((l) => l.startsWith("::warning"));
  assert.equal(warnings.length, 1, lines.join("\n"));
  assert.match(
    warnings[0],
    /^::warning title=setup-dev-env compatibility mode::setup-dev-env-compat repository=metacraft-labs\/consumer workflow=metacraft-labs\/consumer\/\.github\/workflows\/ci\.yml@refs\/heads\/main job=build step=__metacraft-labs_metacraft-github-actions run=https:\/\/github\.com\/metacraft-labs\/consumer\/actions\/runs\/42\/attempts\/1 ends=2027-02-01: deprecated: pass repositories:; compatibility ends 2027-02-01\. /,
  );
  for (const name of DERIVED)
    assert.ok(warnings[0].includes("metacraft-labs/" + name), name);
  assert.ok(
    !lines.join("\n").includes(r.outputs.token),
    "the token is not printed",
  );
  assert.ok(!lines.join("\n").includes(KEY_LINE), "the key is not printed");
});

const KEY_LINE = privateKey.split("\n")[1];

test("compatibility mode: the list it advises comes from the locks and the sibling list, renames followed", () => {
  const m = load();
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "compat-derive-"));
  try {
    assert.deepEqual(
      m.compatRepositories({
        consumer: dir,
        siblings: "",
        owner: "metacraft-labs",
      }),
      [],
    );
    fs.writeFileSync(
      path.join(dir, "repro.lock"),
      'url = "https://github.com/Metacraft-Labs/Gosti.git"\nurl = "git@github.com:metacraft-labs/infra"\n',
    );
    assert.deepEqual(
      m.compatRepositories({
        consumer: dir,
        siblings: "a, metacraft-labs/b=dev\nevil/c\n# d",
        owner: "metacraft-labs",
      }),
      ["a", "b", "gosti", "infra"],
    );
    assert.deepEqual(
      m.compatRepositories({
        consumer: dir,
        siblings: "nixos-modules devops-modules DemoVideoScript",
        owner: "metacraft-labs",
      }),
      ["devops-modules", "gosti", "infra", "uxs"],
    );
    fs.writeFileSync(path.join(dir, "flake.lock"), "not json");
    assert.throws(
      () =>
        m.compatRepositories({
          consumer: dir,
          siblings: "",
          owner: "metacraft-labs",
        }),
      /flake\.lock is not JSON/,
    );
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

/** Acquire in a run with `extra`; the outputs, the warning, GitHub's record. */
async function compatRun(t, m, extra, options = {}) {
  const gh = await fakeGitHub(t);
  const r = recorder();
  const lines = await printed(() =>
    m.acquire(
      r.core,
      compatEnv(gh, consumerCheckout(t, options), extra),
      BEFORE_END,
    ),
  );
  const warnings = lines.filter((l) => l.startsWith("::warning"));
  assert.equal(warnings.length, 1, lines.join("\n"));
  assert.match(warnings[0], /ends=2027-02-01/);
  return { gh, out: r.outputs, secrets: r.secrets, warning: warnings[0] };
}

const GH_ONLY = {
  APP_ID: "",
  APP_PRIVATE_KEY: "",
  GH_TOKEN_INPUT: "ghs_caller_sentinel",
};

test("compatibility mode: a checkout that names no repository, or whose lock is broken, still mints", async (t) => {
  const m = load();
  const none = await compatRun(t, m, {}, { locks: false });
  assert.equal(none.out.compat, "true");
  assert.match(none.warning, /The checkout names none/);
  const gh = await fakeGitHub(t);
  const consumer = consumerCheckout(t);
  fs.writeFileSync(path.join(consumer, "flake.lock"), "not json");
  const r = recorder();
  await printed(() => m.acquire(r.core, compatEnv(gh, consumer), BEFORE_END));
  assert.equal(r.outputs.compat, "true");
});

test("compatibility mode: gh-token alone is used as given, with the warning; beside the key it is not used", async (t) => {
  const m = load();
  const alone = await compatRun(t, m, GH_ONLY);
  assert.equal(alone.out.token, GH_ONLY.GH_TOKEN_INPUT);
  assert.equal(alone.out.compat, "gh-token");
  assert.equal(alone.out.minted, "false", "nothing here revokes it");
  assert.deepEqual(alone.gh.seen, []);
  assert.ok(alone.secrets.includes(GH_ONLY.GH_TOKEN_INPUT));
  assert.ok(!alone.warning.includes(GH_ONLY.GH_TOKEN_INPUT));
  const both = await compatRun(t, m, {
    GH_TOKEN_INPUT: GH_ONLY.GH_TOKEN_INPUT,
  });
  assert.equal(both.out.compat, "true");
  assert.ok(both.gh.live.has(both.out.token));
});

test("compatibility mode: refresh-build-auth's warning names its own next step", async (t) => {
  const r = await compatRun(t, load(), {
    MCL_COMPAT_ACTION: "refresh-build-auth",
  });
  assert.match(
    r.warning,
    /^::warning title=refresh-build-auth compatibility mode::refresh-build-auth-compat repository=metacraft-labs\/consumer .*pass run: and repositories:/,
  );
});

test("MUTANT: a compatibility mint that asks for write is refused, and its grant fails the answer check", async (t) => {
  const gh = await fakeGitHub(t);
  const m = mutant(t, [
    [
      'const COMPAT_PERMISSIONS = Object.freeze({\n  contents: "read",',
      'const COMPAT_PERMISSIONS = Object.freeze({\n  contents: "write",',
    ],
  ]);
  await assert.rejects(
    m.acquire(recorder().core, compatEnv(gh, consumerCheckout(t)), BEFORE_END),
    /contents:write \(a compatibility token is read-only\).*revoked/,
  );
  assert.equal(gh.answers.length, 1);
  assert.throws(() => assertCompatGrant(gh.answers[0]), /contents/);
  assert.equal(gh.live.size, 0, "the write token was revoked");
});

test("compatibility mode: a grant wider than read-only is revoked and fails the step", async (t) => {
  for (const extra of [{ contents: "write" }, { actions: "read" }]) {
    const gh = await fakeGitHub(t, {
      grant: (a) => ({ ...a, permissions: { ...a.permissions, ...extra } }),
    });
    await assert.rejects(
      load().acquire(
        recorder().core,
        compatEnv(gh, consumerCheckout(t)),
        BEFORE_END,
      ),
      /carries more than requested/,
    );
    assert.equal(gh.live.size, 0);
  }
});

test("compatibility mode ends on 2027-02-01 (UTC): refused from that instant, before any request", async (t) => {
  const gh = await fakeGitHub(t);
  const consumer = consumerCheckout(t);
  await assert.rejects(
    load().acquire(recorder().core, compatEnv(gh, consumer), AT_END),
    /compatibility mode \(no repositories:\) is refused: compatibility mode ended on 2027-02-01/,
  );
  assert.deepEqual(gh.seen, []);
  const r = recorder();
  await load().acquire(r.core, compatEnv(gh, consumer), BEFORE_END);
  assert.equal(r.outputs.compat, "true");
  // gh-token alone ends at the same instant.
  await assert.rejects(
    load().acquire(recorder().core, compatEnv(gh, consumer, GH_ONLY), AT_END),
    /ended on 2027-02-01/,
  );
});

// Everything a caller controls that could plausibly name a date or a clock:
// the step's inputs are fixed by action.yml, so these are job/workflow env.
const CLOCK_OVERRIDES = {
  MCL_COMPAT_NOW: "2026-01-01T00:00:00Z",
  MCL_COMPAT_END: "2099-01-01",
  COMPAT_END: "2099-01-01",
  SETUP_DEV_ENV_COMPAT_UNTIL: "2099-01-01",
  SETUP_DEV_ENV_NOW: "2026-01-01",
  INPUT_COMPAT_NOW: "2026-01-01",
  FAKETIME: "2026-01-01 00:00:00",
  TZ: "Pacific/Kiritimati",
};

/** True when a caller's override attempts leave an after-date refusal in place. */
async function overridesStillRefused(t, m) {
  const gh = await fakeGitHub(t);
  try {
    await m.acquire(
      recorder().core,
      compatEnv(gh, consumerCheckout(t), CLOCK_OVERRIDES),
      AT_END,
    );
    return false;
  } catch (error) {
    return /ended on 2027-02-01/.test(error.message) && gh.seen.length === 0;
  }
}

test("compatibility mode: no caller input or variable moves the end date", async (t) => {
  assert.equal(await overridesStillRefused(t, load()), true);
  // The production call passes no clock: action.yml calls acquire(core).
  const step = stepNamed("Acquire this action's GitHub token");
  assert.match(
    step,
    /await require\(process\.env\.ACTION_TOKEN_MODULE\)\.acquire\(core\);\n/,
  );
  assert.doesNotMatch(step, /NOW|CLOCK|_END|UNTIL|SUNSET|DATE/);
  // The module reads no time from its environment.
  const code = fs
    .readFileSync(MODULE, "utf8")
    .split("\n")
    .filter((l) => !l.trim().startsWith("//"))
    .join("\n");
  assert.doesNotMatch(
    code,
    /env\.[A-Z_]*(NOW|CLOCK|END|UNTIL|SUNSET|DATE|TIME)\b/,
  );
  assert.equal((code.match(/new Date\(/g) || []).length, 1, "one clock");
  assert.match(
    code,
    /function systemClock\(\) \{\n {2}return new Date\(\);\n\}/,
  );
});

test("MUTANT: a module that takes the clock from the environment is caught", async (t) => {
  const m = mutant(t, [
    [
      "  const refusal = compatRefusal(clock());",
      "  if (env.MCL_COMPAT_NOW) clock = () => new Date(env.MCL_COMPAT_NOW);\n  const refusal = compatRefusal(clock());",
    ],
  ]);
  assert.equal(await overridesStillRefused(t, m), false);
});

test("MUTANT: a module without the date check is caught", async (t) => {
  const m = mutant(t, [["  if (now.getTime() >= COMPAT_END)", "  if (false)"]]);
  assert.equal(await overridesStillRefused(t, m), false);
});

const FORK_PR = {
  MCL_EVENT_NAME: "pull_request_target",
  MCL_PULL_REQUEST: "true",
  MCL_PULL_REQUEST_HEAD_REPOSITORY: "someone/consumer",
};
const PUBLIC_PR = {
  MCL_EVENT_NAME: "pull_request",
  MCL_PULL_REQUEST: "true",
  MCL_PULL_REQUEST_HEAD_REPOSITORY: "Metacraft-Labs/Consumer",
};

/** No token at all, and nothing asked of GitHub? */
const anonymous = ({ gh, out }) =>
  gh.seen.length === 0 && out.token === "" && out.compat === "false";

test("compatibility mode: the repository's own pull requests get the token", async (t) => {
  const m = load();
  for (const event of ["pull_request", "pull_request_target"]) {
    const own = { ...PUBLIC_PR, MCL_EVENT_NAME: event };
    assert.equal((await compatRun(t, m, own)).out.compat, "true", event);
    const gh = await compatRun(t, m, { ...own, ...GH_ONLY });
    assert.equal(gh.out.compat, "gh-token", event);
  }
});

const FORK_RUNS = [
  "pull_request",
  "pull_request_target",
  "pull_request_review",
  "pull_request_review_comment",
].map((event) => ({ ...FORK_PR, MCL_EVENT_NAME: event }));

/** Every run of `runs` is anonymous, with the App key and with gh-token? */
async function allAnonymous(t, m, runs) {
  for (const run of runs)
    for (const credentials of [{}, GH_ONLY])
      if (!anonymous(await compatRun(t, m, { ...run, ...credentials })))
        return false;
  return true;
}

test("compatibility mode: a pull request from another repository gets no token, whatever the event", async (t) => {
  const m = load();
  // A deleted fork has no head repository.
  const deleted = { ...FORK_PR, MCL_PULL_REQUEST_HEAD_REPOSITORY: "" };
  assert.ok(await allAnonymous(t, m, [...FORK_RUNS, deleted]));
  const r = await compatRun(t, m, FORK_PR);
  assert.match(r.warning, /comes from another repository/);
  // True whatever the job had: an earlier step's credential stays.
  assert.match(
    r.warning,
    /repository\. This action adds no credential: its fetches and the later steps have only the one an earlier step gave them\. /,
  );
});

const ALLOWED = [
  "merge_group",
  "pull_request",
  "pull_request_target",
  "push",
  "repository_dispatch",
  "schedule",
  "workflow_dispatch",
];
// Two a fork can set off, one nobody uses here, one GitHub does not have yet,
// and a run whose event is not known.
const UNCHECKED = [
  "workflow_run",
  "issue_comment",
  "release",
  "an_event_of_the_future",
  "",
].map((event) => ({ MCL_EVENT_NAME: event }));

test("compatibility mode: the events that can get a token are exactly these seven", () => {
  assert.deepEqual([...load().ALLOWED_EVENTS].sort(), ALLOWED);
});

// A pull request event whose payload names no pull request.
const NO_PAYLOAD = ["pull_request", "pull_request_target"].map((event) => ({
  MCL_EVENT_NAME: event,
  MCL_PULL_REQUEST: "false",
  MCL_PULL_REQUEST_HEAD_REPOSITORY: "",
}));

test("compatibility mode: a pull request event without its payload gets no token", async (t) => {
  const m = load();
  assert.ok(await allAnonymous(t, m, NO_PAYLOAD));
  const r = await compatRun(t, m, NO_PAYLOAD[0]);
  assert.match(r.warning, /names no pull request to check/);
});

test("compatibility mode: the events its callers run under get a token", async (t) => {
  const m = load();
  for (const event of ALLOWED) {
    const r = await compatRun(t, m, {
      MCL_EVENT_NAME: event,
      ...(event.startsWith("pull_request")
        ? {
            MCL_PULL_REQUEST: "true",
            MCL_PULL_REQUEST_HEAD_REPOSITORY: "metacraft-labs/consumer",
          }
        : {}),
    });
    assert.equal(r.out.compat, "true", event);
  }
});

test("compatibility mode: a run of any other event gets no token", async (t) => {
  const m = load();
  assert.ok(await allAnonymous(t, m, UNCHECKED));
  const r = await compatRun(t, m, UNCHECKED[0]);
  assert.match(r.warning, /a run of this event/);
});

test("compatibility mode: app-id without its key and no gh-token runs anonymously, with the warning", async (t) => {
  const m = load();
  for (const extra of [{ APP_PRIVATE_KEY: "" }, { APP_ID: "" }]) {
    const r = await compatRun(t, m, extra);
    assert.ok(anonymous(r));
    assert.match(r.warning, /came without its key/);
    assert.match(r.warning, /gh-token\. This action adds no credential: /);
  }
  const given = await compatRun(t, m, {
    APP_PRIVATE_KEY: "",
    GH_TOKEN_INPUT: "ghs_x",
  });
  assert.equal(given.out.compat, "gh-token");
  assert.doesNotMatch(given.warning, /adds no credential/);
});

test("MUTANT: the checks on who gets no token are caught when they are gone, or exempt pull_request", async (t) => {
  const gone = ["  let got = compatDenied(env);", '  let got = "";'];
  const exempt = [
    '  if (env.MCL_PULL_REQUEST !== "true") return "";',
    '  if (env.MCL_PULL_REQUEST !== "true" || env.MCL_EVENT_NAME === "pull_request") return "";',
  ];
  const events = [
    "!ALLOWED_EVENTS.has(event)",
    '["workflow_run", "issue_comment"].includes(env.MCL_EVENT_NAME)',
  ];
  const payload = ['    return "payload";', '    return "";'];
  assert.equal(await allAnonymous(t, mutant(t, [gone]), FORK_RUNS), false);
  assert.equal(await allAnonymous(t, mutant(t, [exempt]), FORK_RUNS), false);
  assert.equal(await allAnonymous(t, mutant(t, [events]), UNCHECKED), false);
  assert.equal(await allAnonymous(t, mutant(t, [payload]), NO_PAYLOAD), false);
});

// --- The compatibility steps, run in order the way the runner runs them ---

/** The `env:` of an action.yml step, by name, as written. */
function stepEnv(name) {
  const block = stepNamed(name);
  assert.ok(block, name);
  const env = {};
  const section = block.split("\n      env:\n")[1];
  if (!section) return env;
  for (const line of section.split("\n")) {
    const m = /^ {8}([A-Za-z0-9_-]+): (.*)$/.exec(line);
    if (!m) break;
    env[m[1]] = m[2];
  }
  return env;
}

/** Render `${{ }}` the way these steps use it. */
function renderExpr(value, ctx) {
  return String(value).replace(/\$\{\{\s*([\s\S]*?)\s*\}\}/g, (_, e) => {
    const m = /^(.+?) && 'true' \|\| 'false'$/.exec(e);
    const get = (p) =>
      p.split(".").reduce((v, k) => (v == null ? undefined : v[k]), ctx);
    if (m) return get(m[1]) ? "true" : "false";
    if (e.endsWith(" && inputs.app-private-key || ''"))
      return evaluate(e, { github: ctx.github, inputs: ctx.inputs });
    const v = e.split(" || ").map(get).find(Boolean);
    return v === undefined || v === null ? "" : String(v);
  });
}

function readFileCommand(file) {
  const out = {};
  const text = fs.existsSync(file) ? fs.readFileSync(file, "utf8") : "";
  for (const m of text.matchAll(
    /^([^=\n<]+)<<(\S+)\n([\s\S]*?)\n\2$|^([^=\n<]+)=(.*)$/gm,
  )) {
    if (m[1]) out[m[1]] = m[3];
    else out[m[4]] = m[5];
  }
  return out;
}

/** Run a github-script step's script in a child, as github-script does. */
function githubScript(script, env, cwd) {
  const harness = `
const fs = require("node:fs"); const crypto = require("node:crypto");
const core = {
  setOutput(n, v) { const d = "d_" + crypto.randomUUID(); fs.appendFileSync(process.env.GITHUB_OUTPUT, n + "<<" + d + "\\n" + v + "\\n" + d + "\\n"); },
  setSecret(v) { process.stdout.write("::add-mask::" + v + "\\n"); },
  exportVariable() { throw new Error("exportVariable"); }, addPath() { throw new Error("addPath"); },
};
const AsyncFunction = (async () => {}).constructor;
new AsyncFunction("require", "core", process.env.INPUT_SCRIPT)(require, core).then(
  () => process.exit(0), (e) => { console.log("::error::" + e.message); process.exit(1); });`;
  return new Promise((resolve) => {
    const child = spawn(process.execPath, ["-e", harness], {
      env: { ...env, INPUT_SCRIPT: script },
      cwd,
    });
    let out = "";
    child.stdout.on("data", (d) => (out += d));
    child.stderr.on("data", (d) => (out += d));
    child.on("exit", (code) => resolve({ code, out }));
  });
}

// The later step: what a caller's own command can find. Reads the needle
// from a file; prints verdicts, never an environment.
const LATER_STEP_PROBE = `
set -u
res="$PROBE_OUT"; needle="$PROBE_NEEDLE"
pid=$$
while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
  if grep -qF -f "$needle" "/proc/$pid/environ" 2>/dev/null; then echo "ancestor-has-key $pid" >>"$res"
  elif [ -r "/proc/$pid/environ" ]; then echo "ancestor-clean $pid" >>"$res"; fi
  pid="$(sed -n 's/^PPid:[[:space:]]*//p' "/proc/$pid/status" 2>/dev/null)"
done
for f in /proc/[0-9]*/environ; do
  grep -qF -f "$needle" "$f" 2>/dev/null && echo "process-has-key \${f%/environ}" >>"$res"
done
pw="$(printf 'url=https://github.com/metacraft-labs/runquota.git\\n\\n' | git credential fill 2>/dev/null | sed -n 's/^password=//p')"
test -n "$pw" && test "$pw" = "$EXPECT_TOKEN" && echo "git-uses-compat-token" >>"$res"
last="$(printf '%s' "$NIX_CONFIG" | tail -n 1)"
case "$last" in "access-tokens = "*"github.com=$EXPECT_TOKEN"*) echo "nix-uses-compat-token" >>"$res" ;; esac
case "$last" in *"gitlab.com=keep-gitlab-sentinel"*) echo "nix-keeps-other-hosts" >>"$res" ;; esac
true
`;

/**
 * Run the compatibility steps of `actionText` (acquire, compat-revoke's main,
 * the hand-over) in a fresh job, then a later step running the probe, then
 * compat-revoke's post. `moduleDir` holds action-token.cjs/compat-token.cjs.
 */
/**
 * Processes a step left behind (Linux): those running in `dir`, the directory
 * it ran in, and those that inherited `marker`, a value only that step's
 * environment had. A process that has shed both is not found.
 */
function outliving(dir, marker) {
  const real = fs.realpathSync(dir);
  return fs
    .readdirSync("/proc")
    .filter((p) => /^[0-9]+$/.test(p))
    .filter((p) => {
      try {
        if (fs.readlinkSync(`/proc/${p}/cwd`) === real) return true;
        return fs.readFileSync(`/proc/${p}/environ`).includes(marker);
      } catch {
        return false;
      }
    })
    .map(Number);
}

async function compatJob(
  t,
  gh,
  { actionText = ACTION, moduleDir = HERE, given = "", late = false } = {},
) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "compat-job-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const consumer = consumerCheckout(t);
  const bin = path.join(root, "bin");
  fs.mkdirSync(bin);
  const json = JSON.stringify({
    "access-tokens": {
      value: {
        "github.com": "old-job-token",
        "gitlab.com": "keep-gitlab-sentinel",
      },
    },
  });
  fs.writeFileSync(
    path.join(bin, "nix"),
    `#!/bin/sh\ncase " $* " in *" --json "*) printf '%s' '${json}'; exit 0 ;; esac\nexit 1\n`,
    { mode: 0o755 },
  );
  let outlived = [];
  const files = {};
  for (const f of ["env", "state", "out1", "out2", "out3", "needle", "result"])
    fs.writeFileSync((files[f] = path.join(root, f)), "");
  fs.writeFileSync(files.needle, KEY_LINE + "\n");
  const job = {
    PATH: bin + path.delimiter + process.env.PATH,
    HOME: root,
    GITHUB_WORKSPACE: consumer,
    GITHUB_ENV: files.env,
    GITHUB_STATE: files.state,
    GITHUB_API_URL: gh.url,
    GITHUB_REPOSITORY: "metacraft-labs/consumer",
    GITHUB_JOB: "build",
    GIT_CONFIG_NOSYSTEM: "1",
    GIT_TERMINAL_PROMPT: "0",
    NIX_CONFIG: "experimental-features = nix-command flakes\n",
  };
  const inputs = {
    "app-id": given ? "" : "123",
    "app-private-key": given ? "" : privateKey,
    "gh-token": given,
    repositories: "",
    "token-owner": "metacraft-labs",
    siblings: "",
  };
  const ctx = {
    inputs,
    steps: {
      roots: {
        outputs: {
          "consumer-directory": ".",
          "action-token-module": path.join(moduleDir, "action-token.cjs"),
          "compat-token-module": path.join(moduleDir, "compat-token.cjs"),
        },
      },
    },
    github: {
      event_name: "push",
      repository: "metacraft-labs/consumer",
      event: { repository: { private: true, visibility: "private" } },
    },
  };
  const stepsText = actionText
    .split("\n  steps:\n")[1]
    .split(/\n    - name: /)
    .slice(1);
  const named = (n) => stepsText.find((s) => s.split("\n")[0] === n);
  const envOf = (n) => {
    const env = {};
    const section = (named(n) || "").split("\n      env:\n")[1] || "";
    for (const line of section.split("\n")) {
      const m = /^ {8}([A-Za-z0-9_-]+): (.*)$/.exec(line);
      if (!m) break;
      env[m[1]] = renderExpr(m[2], ctx);
    }
    return env;
  };
  const jobEnvNow = () => ({ ...job, ...readFileCommand(files.env) });
  // 1. Acquire (github-script, the key in this step's env only).
  let r = await githubScript(
    "await require(process.env.ACTION_TOKEN_MODULE).acquire(core);",
    {
      ...jobEnvNow(),
      ...envOf("Acquire this action's GitHub token"),
      GITHUB_OUTPUT: files.out1,
    },
    consumer,
  );
  assert.equal(r.code, 0, r.out);
  ctx.steps["action-token"] = { outputs: readFileCommand(files.out1) };
  assert.equal(
    ctx.steps["action-token"].outputs.compat,
    given ? "gh-token" : "true",
  );
  // 2. compat-revoke's main, with its `with:` as INPUT_*.
  const revokeStep = named("Revoke the compatibility token when the job ends");
  const withToken = /\n {6}with:\n {8}token: (.*)\n/.exec(revokeStep)[1];
  if (!given) {
    r = await runNode(path.join(REVOKE_DIR, "main.cjs"), {
      ...jobEnvNow(),
      INPUT_TOKEN: renderExpr(withToken, ctx),
      ...(/private-key/.test(revokeStep)
        ? { "INPUT_PRIVATE-KEY": privateKey }
        : {}),
    });
    assert.equal(r.status, 0, r.stdout);
  }
  // After a long install: the second mint, and its own compat-revoke main.
  if (late) {
    const acquired = ctx.steps["action-token"].outputs;
    ctx.steps["action-token"].outputs = {
      ...acquired,
      "minted-at": new Date(Date.now() - 90 * 60000).toISOString(),
    };
    fs.writeFileSync((files.out4 = path.join(root, "out4")), "");
    const marker = crypto.randomUUID();
    r = await githubScript(
      "await require(process.env.ACTION_TOKEN_MODULE).remint(core);",
      {
        ...jobEnvNow(),
        ...envOf(REMINT),
        GITHUB_OUTPUT: files.out4,
        STEP_MARKER: marker,
      },
      consumer,
    );
    assert.equal(r.code, 0, r.out);
    outlived = outliving(consumer, marker);
    ctx.steps["second-token"] = { outputs: readFileCommand(files.out4) };
    fs.writeFileSync((files.state2 = path.join(root, "state2")), "");
    r = await runNode(path.join(REVOKE_DIR, "main.cjs"), {
      ...jobEnvNow(),
      GITHUB_STATE: files.state2,
      INPUT_TOKEN: ctx.steps["second-token"].outputs.token,
    });
    assert.equal(r.status, 0, r.stdout);
  }
  // 3. The hand-over to later steps.
  r = await githubScript(
    "require(process.env.COMPAT_TOKEN_MODULE).install(core);",
    {
      ...jobEnvNow(),
      ...envOf("Hand the compatibility token to the job's later steps"),
      GITHUB_OUTPUT: files.out3,
    },
    consumer,
  );
  assert.equal(r.code, 0, r.out);
  const token = (ctx.steps["second-token"] || ctx.steps["action-token"]).outputs
    .token;
  // 4. A caller's later step.
  const later = await new Promise((resolve) => {
    const child = spawn(
      "bash",
      ["--noprofile", "--norc", "-c", LATER_STEP_PROBE],
      {
        env: {
          ...jobEnvNow(),
          PROBE_OUT: files.result,
          PROBE_NEEDLE: files.needle,
          EXPECT_TOKEN: token,
        },
        cwd: consumer,
      },
    );
    child.on("exit", (code) => resolve(code));
  });
  assert.equal(later, 0);
  const verdicts = fs.readFileSync(files.result, "utf8").trim().split("\n");
  // 5. The job ends: every compat-revoke's post.
  for (const file of [files.state2, files.state].filter(Boolean)) {
    const state = /^token<<(\S+)\n([\s\S]*?)\n\1$/m.exec(
      fs.readFileSync(file, "utf8"),
    );
    r = await runNode(path.join(REVOKE_DIR, "post.cjs"), {
      PATH: process.env.PATH,
      STATE_token: state ? state[2] : "",
      GITHUB_API_URL: gh.url,
    });
    assert.equal(r.status, 0, r.stdout);
  }
  return {
    token,
    verdicts,
    outlived,
    jobEnv: fs.readFileSync(files.env, "utf8"),
  };
}

test("compatibility mode end to end: later steps read with the token, find no key anywhere, and it is revoked when the job ends", async (t) => {
  const gh = await fakeGitHub(t);
  const { token, verdicts, jobEnv } = await compatJob(t, gh);
  assert.ok(verdicts.includes("git-uses-compat-token"), verdicts.join("\n"));
  assert.ok(verdicts.includes("nix-uses-compat-token"), verdicts.join("\n"));
  assert.ok(verdicts.includes("nix-keeps-other-hosts"), verdicts.join("\n"));
  assert.ok(
    verdicts.filter((v) => v.startsWith("ancestor-clean")).length >= 2,
    `the probe could not read its ancestors' environments:\n${verdicts.join("\n")}`,
  );
  assert.deepEqual(
    verdicts.filter((v) => /-has-key /.test(v)),
    [],
    "a later step can read the App key",
  );
  assert.ok(!jobEnv.includes(KEY_LINE), "the key is in the job environment");
  assert.deepEqual(gh.revoked(), [token]);
  assert.equal(gh.live.size, 0);
  assertCompatGrant(gh.answers[0]);
});

test("compatibility mode end to end with gh-token: later steps use it, and it is left to its caller", async (t) => {
  const gh = await fakeGitHub(t);
  const given = "ghs_caller_sentinel";
  const r = await compatJob(t, gh, { given });
  assert.equal(r.token, given);
  for (const want of [
    "git-uses-compat-token",
    "nix-uses-compat-token",
    "nix-keeps-other-hosts",
  ])
    assert.ok(r.verdicts.includes(want), want);
  assert.deepEqual(gh.revoked(), []);
});

test("MUTANT: a compatibility mint that leaves a key-holding process beside later steps is caught", async (t) => {
  // The shape a job credential broker has: a process that outlives the mint
  // step with the key in its environment.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "compat-mutant-"));
  const pids = [];
  t.after(() => {
    for (const pid of pids)
      try {
        process.kill(pid);
      } catch {}
    fs.rmSync(dir, { recursive: true, force: true });
  });
  fs.writeFileSync(path.join(dir, "compat-token.cjs"), compatTokenSource());
  const pidFile = path.join(dir, "pid");
  let source = fs
    .readFileSync(MODULE, "utf8")
    .replace(
      'require("../refresh-build-auth/scoped-token.cjs")',
      "require(" +
        JSON.stringify(
          path.join(HERE, "../refresh-build-auth/scoped-token.cjs"),
        ) +
        ")",
    );
  const from = '  core.setOutput("compat", "true");\n';
  assert.ok(source.includes(from));
  source = source.replace(
    from,
    from +
      `  { const c = require("node:child_process").spawn(process.execPath, ["-e", "setTimeout(() => {}, 60000)"], { env: process.env, detached: true, stdio: "ignore" }); c.unref(); require("node:fs").writeFileSync(${JSON.stringify(pidFile)}, String(c.pid)); }\n`,
  );
  fs.writeFileSync(path.join(dir, "action-token.cjs"), source);
  const gh = await fakeGitHub(t);
  const { verdicts } = await compatJob(t, gh, { moduleDir: dir });
  pids.push(Number(fs.readFileSync(pidFile, "utf8")));
  assert.ok(
    verdicts.some((v) => v.startsWith("process-has-key")),
    verdicts.join("\n"),
  );
});

test("MUTANT: an action.yml that hands the key to a later step is caught", async (t) => {
  // The hand-over step given the key, with a module that passes it on to
  // the job environment.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "compat-mutant-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  fs.writeFileSync(
    path.join(dir, "compat-token.cjs"),
    compatTokenSource().replace(
      '  add("MCL_COMPAT_GITHUB_TOKEN", token);',
      '  add("MCL_COMPAT_GITHUB_TOKEN", token);\n  if (env.APP_PRIVATE_KEY) add("APP_PRIVATE_KEY", env.APP_PRIVATE_KEY);',
    ),
  );
  const action = ACTION.replace(
    "        MCL_COMPAT_TOKEN: ${{ steps.second-token.outputs.token || steps.action-token.outputs.token }}\n",
    "        MCL_COMPAT_TOKEN: ${{ steps.second-token.outputs.token || steps.action-token.outputs.token }}\n        APP_PRIVATE_KEY: ${{ inputs.app-private-key }}\n",
  );
  assert.notEqual(action, ACTION, "the mutation applied");
  // action-token.cjs, unchanged, with its require pointed back here.
  fs.writeFileSync(
    path.join(dir, "action-token.cjs"),
    fs
      .readFileSync(MODULE, "utf8")
      .replace(
        'require("../refresh-build-auth/scoped-token.cjs")',
        "require(" +
          JSON.stringify(
            path.join(HERE, "../refresh-build-auth/scoped-token.cjs"),
          ) +
          ")",
      ),
  );
  const gh = await fakeGitHub(t);
  const { verdicts, jobEnv } = await compatJob(t, gh, {
    actionText: action,
    moduleDir: dir,
  });
  assert.ok(
    verdicts.some((v) => v.startsWith("ancestor-has-key")),
    verdicts.join("\n"),
  );
  assert.ok(jobEnv.includes(KEY_LINE));
});

test("compatibility hand-over: Nix's other hosts come from its JSON configuration, and no Nix means Git only", () => {
  const m = require(path.join(HERE, "compat-token.cjs"));
  const fakeRun = (answers) => (cmd, args) => {
    const key = args.join(" ");
    return answers[key] || { status: 1, stdout: "" };
  };
  const json =
    '{"access-tokens":{"value":{"github.com":"old","gitlab.com":"g","github.com/metacraft-labs":"old2"}}}';
  const tokens = m.effectiveAccessTokens(
    fakeRun({
      "--extra-experimental-features nix-command config show --json": {
        status: 0,
        stdout: json,
      },
    }),
  );
  assert.deepEqual(tokens, {
    "github.com": "old",
    "gitlab.com": "g",
    "github.com/metacraft-labs": "old2",
  });
  // Older Nix: show-config --json.
  assert.deepEqual(
    m.effectiveAccessTokens(
      fakeRun({
        "--extra-experimental-features nix-command show-config --json": {
          status: 0,
          stdout: json,
        },
      }),
    ),
    tokens,
  );
  assert.equal(
    m.effectiveAccessTokens(() => ({ error: { code: "ENOENT" } })),
    null,
  );
  assert.throws(() => m.effectiveAccessTokens(fakeRun({})), /cannot read/);
  const text = m.jobEnvironment(
    "ghs_T",
    {
      GIT_CONFIG_COUNT: "2",
      NIX_CONFIG: "a = b\naccess-tokens = github.com=old\n",
    },
    tokens,
  );
  const env = readFileCommand(writeTemp(text));
  assert.equal(env.MCL_COMPAT_GITHUB_TOKEN, "ghs_T");
  assert.equal(env.GIT_CONFIG_COUNT, "5");
  assert.equal(env.GIT_CONFIG_KEY_2, "credential.https://github.com.helper");
  assert.equal(env.GIT_CONFIG_VALUE_2, "");
  assert.equal(env.GIT_CONFIG_VALUE_3, m.HELPER);
  assert.equal(
    env.NIX_CONFIG,
    "a = b\naccess-tokens = gitlab.com=g github.com=ghs_T",
  );
  // Only these names reach the job.
  assert.deepEqual(Object.keys(env).sort(), [
    "GIT_CONFIG_COUNT",
    "GIT_CONFIG_KEY_2",
    "GIT_CONFIG_KEY_3",
    "GIT_CONFIG_KEY_4",
    "GIT_CONFIG_VALUE_2",
    "GIT_CONFIG_VALUE_3",
    "GIT_CONFIG_VALUE_4",
    "MCL_COMPAT_GITHUB_TOKEN",
    "NIX_CONFIG",
  ]);
  const noNix = readFileCommand(writeTemp(m.jobEnvironment("ghs_T", {}, null)));
  assert.equal(noNix.NIX_CONFIG, undefined);
  assert.equal(noNix.GIT_CONFIG_COUNT, "3");
});

function writeTemp(text) {
  const file = path.join(
    fs.mkdtempSync(path.join(os.tmpdir(), "compat-env-")),
    "env",
  );
  fs.writeFileSync(file, text);
  return file;
}

/** What is wrong with the second mint's wiring in `text`; [] when right. */
function secondMintProblems(text) {
  const steps = text
    .split("\n  steps:\n")[1]
    .split(/\n    - name: /)
    .slice(1);
  const at = (n) => steps.findIndex((s) => s.split("\n")[0] === n);
  const problems = [];
  const mint = at(REMINT);
  if (mint < at("Install the repro CLI (reprobuild)"))
    problems.push("not after the install");
  if (!steps[mint].includes(`\n      if: \${{ ${DUE}${RUNNER_HEAD_CHECK} }}\n`))
    problems.push("the key is handed over when no second token is due");
  const register = steps[mint + 1];
  if (
    !register.includes(
      "\n      if: ${{ always() && steps.second-token.outputs.token && steps.action-token.outputs.compat == 'true' }}\n",
    ) ||
    !/compat-revoke@[0-9a-f]{40}\n {6}with:\n {8}token: \$\{\{ steps\.second-token\.outputs\.token \}\}/.test(
      register,
    )
  )
    problems.push("a second compatibility token is not registered at once");
  const last = steps[steps.length - 1];
  if (
    !last.includes(
      "\n        TOKEN: ${{ steps.action-token.outputs.token }}\n",
    ) ||
    !last.includes(
      "\n        SECOND_TOKEN: ${{ steps.second-token.outputs.token }}\n",
    )
  )
    problems.push("the last step does not revoke both");
  steps.slice(0, -1).forEach((s, i) => {
    const name = s.split("\n")[0];
    const code = s.replace(/^ *#.*$/gm, "");
    if (
      i > mint + 1 &&
      code.replaceAll(EITHER, "").includes(".outputs.token }}")
    )
      problems.push(`${name}: uses the first token`);
    if (i < mint && code.includes("second-token"))
      problems.push(`${name}: runs before the second mint`);
  });
  return problems;
}

test("wiring: a second mint follows the CLI install, and every later step uses it", () => {
  assert.deepEqual(secondMintProblems(ACTION), []);
  assert.equal(ACTION.split(EITHER).length - 1, 5);
});

test("MUTANT: a later step left on the first token, or a second one nobody revokes, is caught", () => {
  for (const [from, to] of [
    [
      `STEP_GITHUB_TOKEN: ${EITHER}`,
      "STEP_GITHUB_TOKEN: ${{ steps.action-token.outputs.token }}",
    ],
    [
      "steps.second-token.outputs.token && steps.action-token.outputs.compat == 'true'",
      "false",
    ],
    ["        SECOND_TOKEN: ${{ steps.second-token.outputs.token }}\n", ""],
  ]) {
    assert.ok(ACTION.includes(from));
    assert.notDeepEqual(secondMintProblems(ACTION.replace(from, to)), []);
  }
});

/** acquire(), then remint() `minutes` later, with action.yml's own env. */
async function remintAfter(t, m, minutes, repositories, options, later = {}) {
  const gh = await fakeGitHub(t, options);
  const first = recorder();
  const second = recorder();
  const start = DAY_BEFORE_END().getTime();
  const base = compatEnv(gh, consumerCheckout(t), {
    REPOSITORIES: repositories,
  });
  let error = "";
  const lines = await printed(async () => {
    await m.acquire(first.core, base, () => new Date(start));
    const handed = {
      TOKEN: first.outputs.token,
      MINTED_AT: first.outputs["minted-at"],
      COMPAT: first.outputs.compat,
    };
    await m
      .remint(
        second.core,
        { ...base, ...handed, ...later },
        () => new Date(start + minutes * 60000),
      )
      .catch((e) => (error = e.message));
  });
  return { gh, first, second, error, lines };
}

for (const [mode, repositories] of [
  ["repositories", "runquota io-mon"],
  ["compatibility mode", ""],
])
  test(`second mint, ${mode}: an old token is replaced by one of the same grant and revoked`, async (t) => {
    const { gh, first, second, error } = await remintAfter(
      t,
      load(),
      90,
      repositories,
    );
    assert.equal(error, "");
    const token = second.outputs.token;
    assert.match(token, /^ghs_action_sentinel_/);
    assert.notEqual(token, first.outputs.token);
    assert.ok(second.secrets.includes(token), "the second token is masked");
    for (const step of [first, second])
      assert.ok(step.secrets.includes(privateKey), "the key is masked");
    const [one, two] = gh.minted();
    assert.deepEqual(two, one, "the same grant");
    assert.deepEqual(gh.revoked(), [first.outputs.token]);
    assert.deepEqual([...gh.live], [token]);
  });

test("second mint: a recent token is kept", async (t) => {
  const { gh, second } = await remintAfter(t, load(), 4, "");
  assert.deepEqual(second.outputs, {});
  assert.equal(gh.minted().length, 1);
  assert.deepEqual(gh.revoked(), []);
});

test("second mint: a grant wider than asked is revoked and fails the step", async (t) => {
  for (const repositories of ["runquota", ""]) {
    let n = 0;
    const grant = (a) =>
      ++n === 1
        ? a
        : { ...a, permissions: { ...a.permissions, contents: "write" } };
    const r = await remintAfter(t, load(), 90, repositories, { grant });
    assert.match(r.error, /carries more than requested.*contents:write/);
    assert.equal(r.second.outputs.token, undefined);
    assert.deepEqual([...r.gh.live], [r.first.outputs.token]);
  }
});

test("second mint: compatibility mode's own conditions are checked again", async (t) => {
  // The mode ended meanwhile: the job goes on with its first token.
  const ended = await remintAfter(t, load(), 2 * 24 * 60, "");
  assert.equal(ended.error, "");
  assert.match(
    ended.lines.join("\n"),
    /::warning .*no second token is minted: .*ended on 2027-02-01/,
  );
  assert.deepEqual(ended.second.outputs, {});
  assert.equal(ended.gh.minted().length, 1);
  assert.deepEqual([...ended.gh.live], [ended.first.outputs.token]);
  for (const [minutes, later, want] of [
    [90, FORK_PR, /comes from another repository/],
    [90, UNCHECKED[0], /a run of this event/],
  ]) {
    const r = await remintAfter(t, load(), minutes, "", {}, later);
    assert.match(r.error, want);
    assert.deepEqual(r.second.outputs, {});
    assert.equal(r.gh.minted().length, 1, "nothing is minted");
  }
  // They are compatibility mode's: a named grant is replaced all the same.
  const named = await remintAfter(t, load(), 2 * 24 * 60, "runquota");
  assert.equal(named.error, "");
  assert.equal(named.gh.minted().length, 2);
});

/** A pull request event's facts, with its head in `head`. */
const headIn = (event, head) => ({
  MCL_EVENT_NAME: event,
  MCL_PULL_REQUEST: "true",
  MCL_PULL_REQUEST_HEAD_REPOSITORY: head,
});
const QUEUE_REF = "refs/heads/gh-readonly-queue/main/pr-7-0123456789abcdef";

// Runs whose payload does not show their head to be in this repository.
const NOT_OUR_HEAD = {
  "a fork's pull request": headIn("pull_request", "someone/consumer"),
  "a fork's pull_request_target": headIn(
    "pull_request_target",
    "someone/consumer",
  ),
  "a deleted fork's": headIn("pull_request_target", ""),
  "no payload": { MCL_EVENT_NAME: "pull_request", MCL_PULL_REQUEST: "false" },
  "a merge group": { MCL_EVENT_NAME: "merge_group", MCL_REF: QUEUE_REF },
  "a push to a merge queue's branch": {
    MCL_EVENT_NAME: "push",
    MCL_REF: QUEUE_REF,
  },
  "a manual run on a merge queue's branch": {
    MCL_EVENT_NAME: "workflow_dispatch",
    MCL_REF: QUEUE_REF,
  },
  "a workflow_run": { MCL_EVENT_NAME: "workflow_run" },
  "an issue_comment": { MCL_EVENT_NAME: "issue_comment" },
  "an unknown event": { MCL_EVENT_NAME: "" },
};
const OUR_HEAD = {
  "a push": { MCL_EVENT_NAME: "push", MCL_REF: "refs/heads/agents" },
  "a release": { MCL_EVENT_NAME: "release", MCL_REF: "refs/tags/v1" },
  "a schedule": { MCL_EVENT_NAME: "schedule" },
  "a manual run": { MCL_EVENT_NAME: "workflow_dispatch" },
  "a repository_dispatch": { MCL_EVENT_NAME: "repository_dispatch" },
  "our own pull request": headIn("pull_request", "Metacraft-Labs/Consumer"),
  "our own pull_request_target": headIn(
    "pull_request_target",
    "metacraft-labs/consumer",
  ),
};

/** The run's context for the MCL_* `facts` of a run. */
const contextOf = (facts) => ({
  event_name: facts.MCL_EVENT_NAME,
  ref: facts.MCL_REF || "refs/heads/agents",
  repository: "metacraft-labs/consumer",
  event:
    facts.MCL_PULL_REQUEST === "true"
      ? {
          pull_request: {
            head: {
              repo: { full_name: facts.MCL_PULL_REQUEST_HEAD_REPOSITORY },
            },
          },
        }
      : {},
});
/** The same facts, every text in capitals: the runner sees no difference. */
const shouted = (facts) =>
  Object.fromEntries(
    Object.entries(facts).map(([name, value]) => [
      name,
      name === "MCL_PULL_REQUEST" ? value : value.toUpperCase(),
    ]),
  );

/**
 * The acquiring step in a run with `facts`, with the environment action.yml
 * gives it: what it was handed as the key, and what it did.
 */
async function firstMint(
  t,
  m,
  facts,
  {
    repositories = "runquota",
    action = ACTION,
    ghToken = "",
    appId = ghToken ? "" : "123",
    handKey,
  } = {},
) {
  const gh = await fakeGitHub(t, {
    readable: { [ghToken]: ["metacraft-labs/runquota"] },
  });
  const block = action
    .split(/\n    - name: /)
    .find((s) => s.startsWith(ACQUIRE + "\n"));
  const inputs = {
    "app-id": appId,
    "app-private-key": appId ? privateKey : "",
    "gh-token": ghToken,
    repositories,
    "token-owner": "metacraft-labs",
    siblings: "",
  };
  const ctx = { inputs, github: contextOf(facts), steps: {} };
  const step = {};
  for (const line of block.split("\n      env:\n")[1].split("\n")) {
    const found = /^ {8}([A-Za-z0-9_-]+): (.*)$/.exec(line);
    if (!found) break;
    step[found[1]] = renderExpr(found[2], ctx);
  }
  const handed = step.APP_PRIVATE_KEY;
  if (handKey) step.APP_PRIVATE_KEY = privateKey;
  const r = recorder();
  let error = "";
  const lines = await printed(() =>
    m
      .acquire(
        r.core,
        {
          ...step,
          GITHUB_API_URL: gh.url,
          GITHUB_WORKSPACE: consumerCheckout(t),
        },
        BEFORE_END,
      )
      .catch((e) => (error = e.message)),
  );
  return { gh, handed, out: r.outputs, lines, error };
}

test("first mint: with repositories, a run whose head is not shown to be in this repository gets no key and no token", async (t) => {
  const m = load();
  for (const [name, plain] of Object.entries(NOT_OUR_HEAD))
    for (const facts of [plain, shouted(plain)])
      for (const handKey of [false, true]) {
        // `handKey`: the module refuses by itself, whatever it is handed.
        const r = await firstMint(t, m, facts, { handKey });
        assert.equal(r.handed, "", `${name}: the key enters no step`);
        assert.equal(r.error, "", `${name}: the action goes on`);
        assert.equal(r.out.token, "", name);
        assert.equal(r.out.minted, "false", name);
        assert.deepEqual(r.gh.seen, [], name);
        assert.match(
          r.lines.join("\n"),
          /^::warning title=setup-dev-env::no token is minted: .*This action adds no credential/m,
          name,
        );
      }
});

test("first mint: with repositories, a run whose head is in this repository gets its token", async (t) => {
  const m = load();
  for (const [name, plain] of Object.entries(OUR_HEAD))
    for (const facts of [plain, shouted(plain)]) {
      const r = await firstMint(t, m, facts);
      assert.equal(r.handed, privateKey, name);
      assert.equal(r.error, "", name);
      assert.deepEqual(
        r.gh.minted(),
        [{ repositories: ["runquota"], permissions: { contents: "read" } }],
        name,
      );
      assert.equal(r.out.minted, "true", name);
      assert.ok(!r.lines.some((l) => l.startsWith("::warning")), name);
    }
});

test("first mint: a gh-token its caller limited is used in any run", async (t) => {
  for (const facts of [
    ...Object.values(NOT_OUR_HEAD),
    ...Object.values(OUR_HEAD),
  ]) {
    const r = await firstMint(t, load(), facts, { ghToken: "ghs_own" });
    assert.equal(r.error, "");
    assert.equal(r.out.token, "ghs_own");
    assert.equal(r.out.minted, "false");
  }
});

test("first mint: beside app-id, a refused run says that its gh-token is not used", async (t) => {
  const both = { ghToken: "ghs_own", appId: "123" };
  for (const facts of Object.values(NOT_OUR_HEAD)) {
    const r = await firstMint(t, load(), facts, both);
    assert.equal(r.out.token, "");
    assert.match(r.lines.join("\n"), /gh-token is not used beside app-id/);
    const alone = await firstMint(t, load(), facts);
    assert.doesNotMatch(alone.lines.join("\n"), /gh-token/);
  }
});

test("first mint: compatibility mode's runs get the key exactly when it mints for them", async (t) => {
  const m = load();
  const runs = { ...NOT_OUR_HEAD, ...OUR_HEAD };
  for (const event of ALLOWED.filter((e) => !e.startsWith("pull_request")))
    runs[`${event}, plain`] = { MCL_EVENT_NAME: event };
  let minted = 0;
  for (const [name, plain] of Object.entries(runs))
    for (const facts of [plain, shouted(plain)]) {
      const r = await firstMint(t, m, facts, { repositories: "" });
      assert.equal(r.error, "", name);
      // A release has the key by the later mints' rule, and is refused.
      if (name !== "a release")
        assert.equal(r.handed !== "", r.out.minted === "true", name);
      // Handed the key against the runner's rule, it still mints no more.
      const forced = { repositories: "", handKey: true };
      const same = await firstMint(t, m, facts, forced);
      assert.equal(same.out.minted, r.out.minted, name);
      const warning = r.lines.find((l) => l.startsWith("::warning"));
      const last = /No second one is minted in this run .*within an hour/;
      if (r.out.minted === "true") {
        minted++;
        const queue = Object.hasOwn(NOT_OUR_HEAD, name) || /^merge_/.test(name);
        assert.equal(last.test(warning), queue, name);
      } else assert.doesNotMatch(warning, last);
    }
  assert.ok(minted > 10, "the control: runs that mint");
});

test("MUTANT: a first mint without the head check, in the module or for the runner, is caught", async (t) => {
  const facts = NOT_OUR_HEAD["a fork's pull_request_target"];
  const unchecked = mutant(t, [
    ["(appId || key) && scoped.laterMintDenied(env)", '""'],
  ]);
  const minted = async (m, options) =>
    (await firstMint(t, m, facts, options)).gh.minted().length;
  // The runner's half alone keeps the key away; the module's alone refuses.
  assert.equal((await firstMint(t, unchecked, facts)).handed, "");
  assert.equal(await minted(unchecked), 0);
  const rule =
    /APP_PRIVATE_KEY: \$\{\{ \(.*\) && inputs\.app-private-key \|\| '' \}\}/;
  assert.match(ACTION, rule);
  const action = ACTION.replace(
    rule,
    "APP_PRIVATE_KEY: ${{ inputs.app-private-key }}",
  );
  const handed = await firstMint(t, load(), facts, { action });
  assert.equal(handed.handed, privateKey);
  assert.equal(handed.gh.minted().length, 0);
  assert.equal(await minted(unchecked, { action }), 1);
});

/**
 * Does the App key reach the step that replaces the token, in a run with
 * `facts` whose CLI came from `source`? The runner alone decides.
 */
function keyReachesRemint({
  facts,
  source = "source",
  minted = "true",
  action = ACTION,
}) {
  const step = action
    .split(/\n    - name: /)
    .find((s) => s.startsWith(REMINT + "\n"));
  const steps = {
    "action-token": { minted },
    "repro-cli": { "install-source": source },
  };
  return runsIn(step + "\n", "success", steps, contextOf(facts));
}

test("second mint: the key reaches its step only after a source build, for a token that was minted", () => {
  for (const [name, facts] of Object.entries(OUR_HEAD)) {
    assert.equal(keyReachesRemint({ facts }), true, name);
    assert.equal(keyReachesRemint({ facts, minted: "false" }), false, name);
    for (const source of ["release", "cache", "pin-release", "package", ""])
      assert.equal(keyReachesRemint({ facts, source }), false, source);
  }
});

test("second mint: the key reaches no step in a run whose head is not shown to be in this repository", () => {
  for (const [name, facts] of Object.entries(NOT_OUR_HEAD))
    assert.equal(keyReachesRemint({ facts }), false, name);
});

test("second mint: no file a job can write decides it: the source build is chosen before it starts", () => {
  const condition = /\n {6}if: (.*)\n/.exec(stepNamed(REMINT))[1];
  assert.deepEqual([...new Set(condition.match(/steps\.[\w-]+/g))].sort(), [
    "steps.action-token",
    "steps.repro-cli",
  ]);
  const leaf = fs.readFileSync(
    path.join(HERE, "../setup-reprobuild/action.yml"),
    "utf8",
  );
  assert.match(
    leaf,
    /\n  install-source:\n[\s\S]*?\n    value: \$\{\{ steps\.decide\.outputs\.install-source \}\}\n/,
  );
  const steps = leaf.split("\n  steps:\n")[1].split(/\n    - name: /);
  const decide = steps.findIndex((s) => s.includes("\n      id: decide\n"));
  const builds = steps.flatMap((s, i) =>
    s.includes("steps.decide.outputs.need-source == 'true'") ? [i] : [],
  );
  assert.ok(decide > 0 && builds.length > 3);
  assert.ok(builds.every((i) => i > decide));
});

test("second mint: the replacing step itself mints nothing for a head not shown to be in this repository", async (t) => {
  const m = load();
  for (const [name, facts] of Object.entries(NOT_OUR_HEAD)) {
    const r = await remintAfter(t, m, 90, "runquota", {}, facts);
    assert.match(r.error, /^no second token: /, name);
    assert.deepEqual(r.second.outputs, {}, name);
    assert.equal(r.gh.minted().length, 1, name);
  }
});

test("MUTANT: a second mint without the head check, or a key handed over for every minted token, is caught", () => {
  const facts = NOT_OUR_HEAD["a fork's pull_request_target"];
  const remint = stepNamed(REMINT);
  assert.equal(remint.split(RUNNER_HEAD_CHECK).length, 2);
  const unguarded = ACTION.replace(
    remint,
    remint.replace(RUNNER_HEAD_CHECK, ""),
  );
  assert.notDeepEqual(secondMintProblems(unguarded), []);
  assert.equal(keyReachesRemint({ facts, action: unguarded }), true);
  assert.equal(ACTION.split(DUE).length, 2);
  const action = ACTION.replace(
    DUE,
    "steps.action-token.outputs.minted == 'true'",
  );
  const early = { facts: OUR_HEAD["a push"], source: "release", action };
  assert.equal(keyReachesRemint(early), true);
  assert.notDeepEqual(secondMintProblems(action), []);
});

/**
 * An action.yml condition's value, with the run's context in `github`. Text
 * from there is compared in lower case: the runner compares without regard to
 * case.
 */
function evaluate(
  condition,
  { status = "success", steps = {}, github = {}, inputs = {} },
) {
  const js = condition
    .replace(
      /\bsteps\.([\w-]+)\.outputs\.([\w-]+)/g,
      (_, id, output) =>
        `out(${JSON.stringify(id)}, ${JSON.stringify(output)})`,
    )
    .replace(
      /\binputs\.([\w-]+)/g,
      (_, name) => `input(${JSON.stringify(name)})`,
    )
    .replace(
      /\bgithub((?:\.\w+)+)/g,
      (_, names) => `gh(${JSON.stringify(names.slice(1).split("."))})`,
    )
    .replace(/([!=])=/g, "$1==");
  const given = {
    out: (id, output) => (steps[id] || {})[output] || "",
    input: (name) => inputs[name] || "",
    always: () => true,
    success: () => status === "success",
    failure: () => status === "failure",
    cancelled: () => status === "cancelled",
    gh: (names) => {
      const v = names.reduce((o, n) => (o || {})[n], github);
      return typeof v === "string" ? v.toLowerCase() : v || "";
    },
    startsWith: (text, start) => text.startsWith(start),
    contains: (text, part) => text.includes(part),
    format: (text, value) => text.replace("{0}", value),
  };
  return new Function(...Object.keys(given), `return ${js};`)(
    ...Object.values(given),
  );
}

/** Does the runner run `step` in a job in `status`? Evaluates its `if:`. */
function runsIn(step, status, steps, github = {}) {
  const m = /\n {6}if: \$\{\{ (.*) \}\}\n/.exec(step);
  const condition = m ? m[1] : "success()";
  const named = /\b(always|success|failure|cancelled)\(\)/.test(condition);
  // Without a status function GitHub adds `success() &&`.
  return (
    Boolean(evaluate(condition, { status, steps, github })) &&
    (named || status === "success")
  );
}

/**
 * The tokens still alive after a job that GitHub cancels after the step
 * `cancelAfter` ("mint" or "remint"), or that runs on. The old token's first
 * `failedRevokes` revocations fail. The steps that register or revoke a token
 * run when their `if:` in `action` says so, then the job ends.
 */
async function aliveAfterJob(
  t,
  repositories,
  { action = ACTION, m = load(), cancelAfter = "", failedRevokes = 0 } = {},
) {
  // revokeToken's pauses between attempts, without the waiting.
  const real = globalThis.setTimeout;
  t.mock.method(globalThis, "setTimeout", (fn, ms, ...rest) =>
    real(fn, ms === 2000 || ms === 4000 ? 0 : ms, ...rest),
  );
  const minutes = cancelAfter === "mint" ? 0 : 90;
  const r = await remintAfter(t, m, minutes, repositories, { failedRevokes });
  const steps = {
    "action-token": r.first.outputs,
    "second-token": r.second.outputs,
  };
  const status = cancelAfter ? "cancelled" : r.error ? "failure" : "success";
  const recorded = [];
  await printed(async () => {
    for (const step of action.split(/\n    - name: /).slice(1)) {
      const token = /\/compat-revoke@[\s\S]*\n {8}token: (.*)/.exec(step);
      const last = step.startsWith("Revoke this action's GitHub token\n");
      if (!(token || last) || !runsIn(step + "\n", status, steps)) continue;
      if (token)
        recorded.push(
          renderExpr(token[1], {
            steps: Object.fromEntries(
              Object.entries(steps).map(([id, outputs]) => [id, { outputs }]),
            ),
          }),
        );
      else
        await m.revoke(recorder().core, {
          GITHUB_API_URL: r.gh.url,
          MINTED: r.first.outputs.minted,
          TOKEN: r.first.outputs.token,
          SECOND_TOKEN: r.second.outputs.token,
        });
    }
    const { post } = require(path.join(REVOKE_DIR, "post.cjs"));
    for (const token of recorded.reverse())
      await post({ STATE_token: token, GITHUB_API_URL: r.gh.url });
  });
  t.mock.restoreAll();
  return { ...r, alive: r.gh.live.size, recorded };
}

test("both tokens are dead after the job when the old one's revocation fails, or the job is cancelled after either mint", async (t) => {
  for (const repositories of ["", "runquota"]) {
    const failed = await aliveAfterJob(t, repositories, { failedRevokes: 3 });
    assert.equal(failed.error, "", "a failed revocation is only a warning");
    assert.ok(
      failed.lines.some(
        (l) => l.startsWith("::warning") && l.includes("HTTP 502"),
      ),
    );
    assert.deepEqual(
      [...failed.recorded].sort(),
      repositories
        ? []
        : [failed.first.outputs.token, failed.second.outputs.token].sort(),
    );
    assert.equal(failed.alive, 0);
    for (const cancelAfter of ["mint", "remint"]) {
      const r = await aliveAfterJob(t, repositories, {
        cancelAfter,
        failedRevokes: cancelAfter === "remint" ? 3 : 0,
      });
      assert.equal(r.gh.minted().length, cancelAfter === "mint" ? 1 : 2);
      assert.equal(
        r.alive,
        0,
        `${repositories} cancelled after ${cancelAfter}`,
      );
    }
  }
});

test("MUTANT: a registration without always(), or a failed revocation that fails the step, leaves a token alive", async (t) => {
  const without = (condition) => {
    const from = "${{ always() && " + condition;
    assert.ok(ACTION.includes(from), from);
    return ACTION.replace(from, "${{ " + condition);
  };
  const first = without("steps.action-token.outputs.compat == 'true'");
  const second = without("steps.second-token.outputs.token");
  const alive = async (options) => (await aliveAfterJob(t, "", options)).alive;
  assert.equal(await alive({ action: first, cancelAfter: "mint" }), 1);
  assert.equal(await alive({ action: second, cancelAfter: "remint" }), 1);
  const throws = mutant(t, [
    [
      ".revokeToken(api, env.TOKEN)\n    .catch(",
      ".revokeToken(api, env.TOKEN);\n  Array.of(",
    ],
  ]);
  assert.equal(await alive({ action: second, m: throws, failedRevokes: 3 }), 1);
});

test("MUTANT: a second mint that never happens, or leaves the first token alive, is caught", async (t) => {
  const never = mutant(t, [["age <= REMINT_AFTER_MINUTES", "true"]]);
  assert.deepEqual((await remintAfter(t, never, 90, "")).second.outputs, {});
  const leaves = mutant(t, [
    [
      "  await scoped\n    .revokeToken(api, env.TOKEN)\n    .catch(",
      "  Array.of(",
    ],
  ]);
  assert.equal((await remintAfter(t, leaves, 90, "")).gh.live.size, 2);
});

test("second mint end to end: later steps get the new token and no key, no process outlives the step, both tokens are revoked", async (t) => {
  const gh = await fakeGitHub(t);
  const r = await compatJob(t, gh, { late: true });
  assert.deepEqual(r.outlived, []);
  assert.ok(!r.verdicts.some((v) => /-has-key/.test(v)), r.verdicts.join("\n"));
  for (const want of ["git-uses-compat-token", "nix-uses-compat-token"])
    assert.ok(r.verdicts.includes(want), want);
  const both = gh.answers.map((a) => a.token);
  assert.equal(both.length, 2);
  assert.equal(r.token, both[1]);
  assert.ok(!r.jobEnv.includes(both[0]), "the first token is not handed on");
  // Each at the job's end; the first already when it was replaced.
  assert.deepEqual(gh.revoked(), [both[0], both[1], both[0]]);
  assert.equal(gh.live.size, 0);
});

test("MUTANT: a background process that outlives the second mint is caught, with or without the key, in the step's directory or not", async (t) => {
  for (const options of [
    "env: process.env",
    "env: {}",
    'env: process.env, cwd: "/"',
    'env: { STEP_MARKER: process.env.STEP_MARKER }, cwd: "/"',
  ]) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "remint-mutant-"));
    t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    fs.writeFileSync(path.join(dir, "compat-token.cjs"), compatTokenSource());
    const source = fs
      .readFileSync(MODULE, "utf8")
      .replace(
        'require("../refresh-build-auth/scoped-token.cjs")',
        `require(${JSON.stringify(path.join(HERE, "../refresh-build-auth/scoped-token.cjs"))})`,
      );
    const from = "  await scoped\n    .revokeToken(api, env.TOKEN)\n";
    assert.ok(source.includes(from));
    fs.writeFileSync(
      path.join(dir, "action-token.cjs"),
      source.replace(
        from,
        `  require("node:child_process").spawn(process.execPath, ["-e", "setTimeout(() => {}, 20000)"], { ${options}, detached: true, stdio: "ignore" }).unref();\n` +
          from,
      ),
    );
    const gh = await fakeGitHub(t);
    const r = await compatJob(t, gh, { moduleDir: dir, late: true });
    for (const pid of r.outlived) process.kill(pid);
    assert.equal(r.outlived.length, 1, options);
  }
});

test("the last step revokes both tokens", async (t) => {
  const gh = await fakeGitHub(t);
  for (const token of ["ghs_one", "ghs_two"]) gh.live.add(token);
  await load().revoke(
    recorder().core,
    env(gh, { MINTED: "true", TOKEN: "ghs_one", SECOND_TOKEN: "ghs_two" }),
  );
  assert.deepEqual(gh.revoked(), ["ghs_one", "ghs_two"]);
  assert.equal(gh.live.size, 0);
});

test("wiring: compatibility mode's steps, in order, and what each is handed", () => {
  const names = STEPS.map((s) => s.split("\n")[0]);
  const acquire = names.indexOf("Acquire this action's GitHub token");
  const register = names.indexOf(
    "Revoke the compatibility token when the job ends",
  );
  const check = names.indexOf(
    "Check that later steps get no GitHub credential",
  );
  const handOver = names.indexOf(
    "Hand the compatibility token to the job's later steps",
  );
  const last = names.indexOf("Revoke this action's GitHub token");
  // Revocation is registered right after the mint, before anything can fail.
  assert.equal(register, acquire + 1);
  assert.ok(check < handOver && handOver < last, names.join(" | "));
  const reg = stepNamed(names[register]);
  assert.match(
    reg,
    /\n {6}if: \$\{\{ always\(\) && steps\.action-token\.outputs\.compat == 'true' \}\}\n/,
  );
  assert.match(
    reg,
    /\n {6}uses: metacraft-labs\/metacraft-github-actions\/setup-dev-env\/compat-revoke@[0-9a-f]{40}\n/,
  );
  assert.match(
    reg,
    /\n {6}with:\n {8}token: \$\{\{ steps\.action-token\.outputs\.token \}\}\n?$/,
  );
  const hand = stepNamed(names[handOver]);
  assert.match(
    hand,
    /\n {6}if: \$\{\{ steps\.action-token\.outputs\.compat == 'true' \|\| steps\.action-token\.outputs\.compat == 'gh-token' \}\}\n/,
  );
  assert.deepEqual(Object.keys(stepEnv(names[handOver])).sort(), [
    "COMPAT_TOKEN_MODULE",
    "MCL_COMPAT_KIND",
    "MCL_COMPAT_TOKEN",
  ]);
  // The action's own last step leaves a compatibility token to compat-revoke.
  assert.match(
    stepNamed(names[last]),
    /if: \$\{\{ always\(\) && steps\.action-token\.outputs\.minted == 'true' && steps\.action-token\.outputs\.compat != 'true' \}\}/,
  );
  // The event facts come from the run's context, for both mints.
  const facts = stepEnv(names[acquire]);
  const again = stepEnv(REMINT);
  for (const name of Object.keys(facts).filter((n) =>
    /^MCL_(EVENT|REPOSITORY|REF|PULL)/.test(n),
  ))
    assert.equal(again[name], facts[name], name);
  assert.equal(facts.MCL_EVENT_NAME, "${{ github.event_name }}");
  assert.equal(facts.MCL_REPOSITORY, "${{ github.repository }}");
  assert.equal(
    facts.MCL_PULL_REQUEST,
    "${{ github.event.pull_request && 'true' || 'false' }}",
  );
  assert.equal(
    facts.MCL_PULL_REQUEST_HEAD_REPOSITORY,
    "${{ github.event.pull_request.head.repo.full_name }}",
  );
});

test("gh-token: a token that can write is refused (GitHub's per-repository permissions)", async (t) => {
  const repo = (name, permissions) => ({
    full_name: name,
    ...(permissions ? { permissions } : {}),
  });
  const gh = await fakeGitHub(t, {
    readable: {
      ghs_read: ["metacraft-labs/runquota"],
      ghs_push: [
        repo("metacraft-labs/runquota", {
          admin: false,
          maintain: false,
          push: true,
          triage: true,
          pull: true,
        }),
      ],
      ghs_admin: [
        repo("metacraft-labs/runquota", {
          admin: true,
          push: false,
          pull: true,
        }),
      ],
      ghs_unsaid: [repo("metacraft-labs/runquota")],
    },
  });
  const m = load();
  const r = recorder();
  await m.acquire(
    r.core,
    env(gh, { GH_TOKEN_INPUT: "ghs_read", REPOSITORIES: "runquota" }),
  );
  assert.equal(r.outputs.token, "ghs_read");
  for (const token of ["ghs_push", "ghs_admin", "ghs_unsaid"]) {
    const out = recorder();
    await assert.rejects(
      m.acquire(
        out.core,
        env(gh, { GH_TOKEN_INPUT: token, REPOSITORIES: "runquota" }),
      ),
      /a write-capable gh-token is refused/,
      token,
    );
    assert.equal(out.outputs.token, undefined, token);
  }
});

test("gh-token: a personal access token is refused, and named write-capable by its scopes", async (t) => {
  const gh = await fakeGitHub(t, {
    scopes: {
      ghp_repo: "repo, read:org",
      ghp_workflow: "workflow",
      ghp_readonly: "read:org, read:packages",
      github_pat_fine: null,
    },
  });
  const m = load();
  const refusal = async (token) => {
    try {
      await m.acquire(
        recorder().core,
        env(gh, { GH_TOKEN_INPUT: token, REPOSITORIES: "runquota" }),
      );
      return "";
    } catch (error) {
      return error.message;
    }
  };
  assert.match(
    await refusal("ghp_repo"),
    /personal access token whose scopes can write \(repo\); a write-capable gh-token is refused/,
  );
  assert.match(await refusal("ghp_workflow"), /scopes can write \(workflow\)/);
  assert.match(
    await refusal("ghp_readonly"),
    /is a personal access token; only an installation token is accepted/,
  );
  // A fine-grained token names no scopes: refused as not an installation token.
  assert.match(
    await refusal("github_pat_fine"),
    /answered HTTP 401; only an installation token/,
  );
  assert.deepEqual(gh.minted(), []);
});

test("gh-token: the write check reads GitHub's answer field by field", () => {
  const m = load();
  const r = (permissions) => ({ name: "o/r", permissions });
  assert.deepEqual(
    m.writableRepositories([r({ push: false, pull: true })]),
    [],
  );
  assert.deepEqual(m.writableRepositories([r({ push: true })]), ["o/r"]);
  assert.deepEqual(
    m.writableRepositories([r({ push: false, maintain: true })]),
    ["o/r"],
  );
  assert.deepEqual(m.writableRepositories([r({ push: false, admin: true })]), [
    "o/r",
  ]);
  assert.deepEqual(m.writableRepositories([r(undefined)]), ["o/r"]);
  assert.deepEqual(
    m.writableRepositories([r({ pull: true })]),
    ["o/r"],
    "push unsaid",
  );
  assert.ok(
    !m.READ_ONLY_SCOPES.has("repo") && !m.READ_ONLY_SCOPES.has("public_repo"),
  );
});
