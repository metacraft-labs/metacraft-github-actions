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
function fakeGitHub(t, { grant, readable = {} } = {}) {
  const seen = [];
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
        return reply(200, {
          total_count: repos.length,
          repositories: slice.map((full_name) => ({ full_name })),
        });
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
        return reply(201, grant ? grant(answer) : answer);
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
  return { GITHUB_API_URL: gh.url, TOKEN_OWNERS: "metacraft-labs", ...extra };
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

test("repositories is required, and stays under token-owner", async (t) => {
  const gh = await fakeGitHub(t);
  const m = load();
  await assert.rejects(
    m.acquire(
      recorder().core,
      env(gh, { APP_ID: "1", APP_PRIVATE_KEY: privateKey }),
    ),
    /repositories is required/,
  );
  await assert.rejects(
    m.acquire(
      recorder().core,
      env(gh, { GH_TOKEN_INPUT: "x", REPOSITORIES: " " }),
    ),
    /repositories is required/,
  );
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
    .replace(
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
    /if: \$\{\{ always\(\) && steps\.action-token\.outputs\.minted == 'true' \}\}/,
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

test("wiring: the key and gh-token reach the acquiring step only", () => {
  const acquire = stepNamed("Acquire this action's GitHub token");
  for (const input of [
    "inputs.app-private-key",
    "inputs.gh-token }}",
    "inputs.app-id }}",
  ]) {
    const holders = STEPS.filter((s) => s.includes(input));
    assert.deepEqual(holders, [acquire], input);
  }
});

test("wiring: the token is handed by env: or with: to the action's own steps, never to a file command", () => {
  const uses = ACTION.split("\n").filter((l) =>
    l.includes("steps.action-token.outputs.token"),
  );
  assert.ok(uses.length >= 5, "the action's fetching steps use it");
  for (const line of uses)
    assert.match(
      line,
      /^ {8}(GH_TOKEN|STEP_GITHUB_TOKEN|TOKEN|gh-token): \$\{\{ steps\.action-token\.outputs\.token \}\}$/,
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
