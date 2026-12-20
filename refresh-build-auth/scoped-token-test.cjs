// Contract suite for refresh-build-auth (scoped-token.cjs), run the way the
// runner runs a node action: main.cjs and post.cjs as child processes with
// INPUT_*, GITHUB_ENV, GITHUB_OUTPUT and GITHUB_STATE. GitHub's App endpoints
// are a loopback stand-in that verifies the App JWT, records every request
// and answers the way api.github.com documents; real Git and bash are used.
// Every check that the token is absent somewhere has a negative control that
// plants it there first, so a scan that finds nothing is known to look.
"use strict";

const test = require("node:test");
const assert = require("node:assert/strict");
const crypto = require("node:crypto");
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");
const { spawn, spawnSync } = require("node:child_process");
const scoped = require("./scoped-token.cjs");

const HERE = __dirname;
const { publicKey, privateKey } = crypto.generateKeyPairSync("rsa", {
  modulusLength: 2048,
  publicKeyEncoding: { type: "spki", format: "pem" },
  privateKeyEncoding: { type: "pkcs8", format: "pem" },
});
const OLD = "old-job-token-sentinel";

/** Loopback stand-in for the App endpoints refresh-build-auth calls. */
function fakeGitHub(t, { grant } = {}) {
  const seen = [];
  const live = new Set();
  let counter = 0;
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
        return reply(200, { id: 4242 });
      if (
        req.method === "POST" &&
        req.url === "/app/installations/4242/access_tokens"
      ) {
        const asked = JSON.parse(body || "{}");
        counter += 1;
        const token = `ghs_scoped_sentinel_${counter}_${crypto.randomUUID()}`;
        live.add(token);
        const answer = {
          token,
          expires_at: new Date(Date.now() + 3600e3).toISOString(),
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

/** A fresh runner-shaped job: temp HOME, RUNNER_TEMP, workspace, file commands, fake nix. */
function job(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "scoped-token-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const dirs = {};
  for (const d of ["home", "runner-temp", "workspace", "bin", "cmd"]) {
    dirs[d] = path.join(root, d);
    fs.mkdirSync(dirs[d]);
  }
  for (const f of ["env", "output", "state", "path"])
    fs.writeFileSync(path.join(dirs.cmd, f), "");
  // A Nix that reports the job's current access-tokens map. The job's own
  // (older) GitHub token is in it, as setup-nix leaves it.
  fs.writeFileSync(
    path.join(dirs.bin, "nix"),
    `#!/bin/sh\nprintf '%s' '{"access-tokens":{"value":{"github.com":"${OLD}","github.com/metacraft-labs":"${OLD}","gitlab.com":"keep-gitlab-sentinel"}}}'\n`,
    { mode: 0o755 },
  );
  return { root, ...dirs };
}

function baseEnv(j, gh, inputs) {
  const env = {
    PATH: j.bin + path.delimiter + process.env.PATH,
    HOME: j.home,
    RUNNER_TEMP: j["runner-temp"],
    GITHUB_WORKSPACE: j.workspace,
    GITHUB_ENV: path.join(j.cmd, "env"),
    GITHUB_OUTPUT: path.join(j.cmd, "output"),
    GITHUB_STATE: path.join(j.cmd, "state"),
    GITHUB_PATH: path.join(j.cmd, "path"),
    GITHUB_API_URL: gh.url,
    GITHUB_EVENT_NAME: "push",
    GIT_CONFIG_NOSYSTEM: "1",
    GIT_TERMINAL_PROMPT: "0",
    ACTIONS_RUNTIME_TOKEN: "runtime-token-sentinel",
    // The job's existing scoped Git credential, as scoped-git-auth installs
    // it, answering with the job's older token.
    GIT_CONFIG_COUNT: "2",
    GIT_CONFIG_KEY_0: "credential.https://github.com/metacraft-labs/.helper",
    GIT_CONFIG_VALUE_0: "",
    GIT_CONFIG_KEY_1: "credential.https://github.com/metacraft-labs/.helper",
    GIT_CONFIG_VALUE_1: `!f() { echo username=x-access-token; echo password=${OLD}; }; f`,
    NIX_CONFIG: "experimental-features = nix-command flakes\n",
    "INPUT_APP-ID": "12345",
    "INPUT_PRIVATE-KEY": privateKey,
    INPUT_OWNER: "metacraft-labs",
    INPUT_REPOSITORIES: "codetracer-pm metacraft-labs/repo-workspaces",
    "INPUT_CONTENTS-PERMISSION": "read",
    INPUT_PERMISSIONS: "",
    INPUT_RUN: "",
    "INPUT_WORKING-DIRECTORY": "",
  };
  for (const [k, v] of Object.entries(inputs || {})) {
    if (v === undefined) delete env[k];
    else env[k] = v;
  }
  return env;
}

function runNode(script, env, cwd) {
  return new Promise((resolve) => {
    const child = spawn(process.execPath, [path.join(HERE, script)], {
      env,
      cwd,
    });
    let out = "";
    child.stdout.on("data", (d) => (out += d));
    child.stderr.on("data", (d) => (out += d));
    child.on("exit", (code) => resolve({ code, out }));
  });
}

/** Every file under `dir` whose bytes contain `needle`. */
function filesContaining(dir, needle) {
  const hits = [];
  const walk = (d) => {
    for (const e of fs.readdirSync(d, { withFileTypes: true })) {
      const p = path.join(d, e.name);
      if (e.isDirectory()) walk(p);
      else if (e.isFile() && fs.readFileSync(p).includes(needle)) hits.push(p);
    }
  };
  walk(dir);
  return hits;
}

/** Where a later step could find `token`: file commands, HOME, temp, workspace. */
function leaks(j, token, { outputAllowed = false } = {}) {
  const hits = filesContaining(j.root, token).filter(
    (p) => !(outputAllowed && p === path.join(j.cmd, "output")),
  );
  // Git configuration a later step would see (global and system).
  const git = spawnSync("git", ["config", "--global", "--list"], {
    env: { PATH: process.env.PATH, HOME: j.home, GIT_CONFIG_NOSYSTEM: "1" },
    encoding: "utf8",
  });
  if ((git.stdout || "").includes(token)) hits.push("git config --global");
  for (const f of [".netrc", "_netrc", ".config/nix/nix.conf", ".gitconfig"])
    if (
      fs.existsSync(path.join(j.home, f)) &&
      fs.readFileSync(path.join(j.home, f), "utf8").includes(token)
    )
      hits.push("~/" + f);
  return hits;
}

const CHECK_STEP = [
  "set -u",
  'out="$RESULTS"',
  // The token reaches the command.
  'test -n "${GH_TOKEN:-}" && echo gh-token-set >> "$out"',
  // Git hands it out for an owner repository, over the job's older helper.
  'pw="$(printf "url=https://github.com/metacraft-labs/codetracer-pm.git\\n\\n" | git credential fill | sed -n "s/^password=//p")"',
  'test "$pw" = "$GH_TOKEN" && echo git-uses-step-token >> "$out"',
  // Nix: the appended access-tokens line names it and keeps other hosts.
  'last="$(printf "%s" "$NIX_CONFIG" | tail -n 1)"',
  'case "$last" in "access-tokens = "*"github.com=$GH_TOKEN"*) echo nix-uses-step-token >> "$out";; esac',
  'case "$last" in *"gitlab.com=keep-gitlab-sentinel"*) echo nix-keeps-other-hosts >> "$out";; esac',
  // None of the action's inputs, its state file or the runtime token.
  'env | grep -q "^INPUT_" || echo no-inputs >> "$out"',
  'test -z "${GITHUB_STATE:-}" && test -z "${ACTIONS_RUNTIME_TOKEN:-}" && echo no-action-secrets >> "$out"',
].join("\n");

test("negative control: the job's own Git helper answers with its older token", () => {
  const env = {
    PATH: process.env.PATH,
    HOME: os.tmpdir(),
    GIT_CONFIG_NOSYSTEM: "1",
    GIT_TERMINAL_PROMPT: "0",
    GIT_CONFIG_COUNT: "2",
    GIT_CONFIG_KEY_0: "credential.https://github.com/metacraft-labs/.helper",
    GIT_CONFIG_VALUE_0: "",
    GIT_CONFIG_KEY_1: "credential.https://github.com/metacraft-labs/.helper",
    GIT_CONFIG_VALUE_1: `!f() { echo username=x-access-token; echo password=${OLD}; }; f`,
  };
  const fill = spawnSync("git", ["credential", "fill"], {
    env,
    input: "url=https://github.com/metacraft-labs/codetracer-pm.git\n\n",
    encoding: "utf8",
  });
  assert.match(fill.stdout, new RegExp(`password=${OLD}`));
});

test("run mode: the command gets the token, nothing later can find it, and it is revoked", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  const results = path.join(j.root, "results");
  const env = baseEnv(j, gh, { INPUT_RUN: CHECK_STEP });
  env.RESULTS = results;
  const r = await runNode("main.cjs", env, j.workspace);
  assert.equal(r.code, 0, r.out);
  assert.deepEqual(gh.minted(), [
    {
      repositories: ["codetracer-pm", "repo-workspaces"],
      permissions: { contents: "read" },
    },
  ]);
  const [token] = gh.seen
    .filter((s) => s.method === "DELETE")
    .map((s) => s.auth);
  assert.ok(token, "the token was not revoked");
  assert.equal(gh.live.size, 0, "a minted token is still live");
  assert.deepEqual(fs.readFileSync(results, "utf8").trim().split("\n"), [
    "gh-token-set",
    "git-uses-step-token",
    "nix-uses-step-token",
    "nix-keeps-other-hosts",
    "no-inputs",
    "no-action-secrets",
  ]);
  assert.deepEqual(leaks(j, token), []);
  assert.ok(r.out.includes("::add-mask::" + token), "the token was not masked");
  assert.ok(!r.out.replace("::add-mask::" + token, "").includes(token));
});

test("negative control: the leak scan finds a token planted where a later step reads", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  const planted = "ghs_planted_sentinel";
  fs.appendFileSync(path.join(j.cmd, "env"), `GH_TOKEN=${planted}\n`);
  fs.writeFileSync(
    path.join(j.home, ".netrc"),
    `machine github.com password ${planted}\n`,
  );
  fs.mkdirSync(path.join(j["runner-temp"], "creds"));
  fs.writeFileSync(
    path.join(j["runner-temp"], "creds", "nix-access-tokens.conf"),
    `access-tokens = github.com=${planted}\n`,
  );
  spawnSync("git", ["config", "--global", "http.extraHeader", planted], {
    env: { PATH: process.env.PATH, HOME: j.home },
  });
  const hits = leaks(j, planted);
  for (const want of [
    path.join(j.cmd, "env"),
    path.join(j.home, ".netrc"),
    path.join(j["runner-temp"], "creds", "nix-access-tokens.conf"),
    "git config --global",
  ])
    assert.ok(hits.includes(want), `scan missed ${want}: ${hits}`);
  assert.equal(gh.seen.length, 0);
});

test("run mode: a failing command still revokes the token, and the step fails", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  const r = await runNode(
    "main.cjs",
    baseEnv(j, gh, { INPUT_RUN: "echo building; exit 3" }),
    j.workspace,
  );
  assert.equal(r.code, 3, r.out);
  assert.equal(gh.revoked().length, 1);
  assert.equal(gh.live.size, 0);
});

test("output mode: the token is the step output only, and the post step revokes it", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  const env = baseEnv(j, gh);
  const r = await runNode("main.cjs", env, j.workspace);
  assert.equal(r.code, 0, r.out);
  const output = fs.readFileSync(env.GITHUB_OUTPUT, "utf8");
  const token = /^ghs_scoped_sentinel_\S+$/m.exec(output)[0];
  assert.match(output, /^token<</m);
  // Only the step output (and the action's own state, which the runner hands
  // to the post step and deletes) holds it.
  const state = fs.readFileSync(env.GITHUB_STATE, "utf8");
  assert.ok(state.includes(token));
  fs.writeFileSync(env.GITHUB_STATE, "");
  assert.deepEqual(leaks(j, token, { outputAllowed: true }), []);
  assert.equal(gh.revoked().length, 0);
  // The post step, as the runner starts it: STATE_<name> from GITHUB_STATE.
  const postEnv = { PATH: process.env.PATH, HOME: j.home };
  for (const m of state.matchAll(/^(\w+)<<(\S+)\n([\s\S]*?)\n\2$/gm))
    postEnv["STATE_" + m[1]] = m[3];
  const p = await runNode("post.cjs", postEnv, j.workspace);
  assert.equal(p.code, 0, p.out);
  assert.deepEqual(gh.revoked(), [token]);
  assert.equal(gh.live.size, 0);
});

test("post step with nothing handed out does nothing", async (t) => {
  const gh = await fakeGitHub(t);
  const p = await runNode("post.cjs", { PATH: process.env.PATH }, os.tmpdir());
  assert.equal(p.code, 0, p.out);
  assert.equal(gh.seen.length, 0);
});

test("the action revokes in a post step that runs whatever the job's outcome", () => {
  const action = fs.readFileSync(path.join(HERE, "action.yml"), "utf8");
  assert.match(action, /^ {2}using: node24$/m);
  assert.match(action, /^ {2}main: main\.cjs$/m);
  assert.match(action, /^ {2}post: post\.cjs$/m);
  assert.match(action, /^ {2}post-if: always\(\)$/m);
  // Nothing in the action writes to the job's environment or credential files.
  const src = fs.readFileSync(path.join(HERE, "scoped-token.cjs"), "utf8");
  for (const banned of [
    "GITHUB_ENV",
    "netrc",
    "writeAccessTokens",
    "rotateNetrc",
    "writeGitToken",
    "nix.conf",
    "--global",
  ])
    assert.ok(
      !src.replace(/^\s*\/\/.*$/gm, "").includes(banned),
      `scoped-token.cjs uses ${banned}`,
    );
});

test("negative control: no repositories is refused before any request", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  for (const repos of ["", "  ,  "]) {
    const r = await runNode(
      "main.cjs",
      baseEnv(j, gh, { INPUT_REPOSITORIES: repos }),
      j.workspace,
    );
    assert.equal(r.code, 1);
    assert.match(r.out, /repositories is required/);
  }
  assert.equal(gh.seen.length, 0);
});

test("negative control: write is refused in pull_request, pull_request_target and merge_group runs", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  for (const event of ["pull_request", "pull_request_target", "merge_group"]) {
    for (const inputs of [
      { "INPUT_CONTENTS-PERMISSION": "write" },
      { INPUT_PERMISSIONS: "pull-requests:write" },
    ]) {
      const env = baseEnv(j, gh, inputs);
      env.GITHUB_EVENT_NAME = event;
      const r = await runNode("main.cjs", env, j.workspace);
      assert.equal(r.code, 1, `${event} ${JSON.stringify(inputs)}`);
      assert.match(r.out, /may not mint a token with/);
    }
  }
  assert.equal(gh.seen.length, 0);
  // The same write request on a push mints, with exactly that request.
  const r = await runNode(
    "main.cjs",
    baseEnv(j, gh, {
      "INPUT_CONTENTS-PERMISSION": "write",
      INPUT_REPOSITORIES: "metacraft-desktop-packages",
    }),
    j.workspace,
  );
  assert.equal(r.code, 0, r.out);
  assert.deepEqual(gh.minted(), [
    {
      repositories: ["metacraft-desktop-packages"],
      permissions: { contents: "write" },
    },
  ]);
});

test("negative control: a token that carries more than requested is revoked and the step fails", async (t) => {
  for (const [what, grant] of [
    [
      "a wider permission",
      (a) => ({ ...a, permissions: { ...a.permissions, contents: "write" } }),
    ],
    [
      "an extra permission",
      (a) => ({
        ...a,
        permissions: {
          ...a.permissions,
          organization_self_hosted_runners: "write",
        },
      }),
    ],
    ["every repository", (a) => ({ ...a, repository_selection: "all" })],
    [
      "an extra repository",
      (a) => ({ ...a, repositories: [...a.repositories, { name: "infra" }] }),
    ],
  ]) {
    const gh = await fakeGitHub(t, { grant });
    const j = job(t);
    const r = await runNode(
      "main.cjs",
      baseEnv(j, gh, { INPUT_RUN: "echo must-not-run" }),
      j.workspace,
    );
    assert.equal(r.code, 1, what);
    assert.match(r.out, /carries more than requested/, what);
    assert.ok(!r.out.includes("must-not-run"), what);
    assert.equal(gh.revoked().length, 1, what);
    assert.equal(gh.live.size, 0, what);
  }
});

test("input parsing", () => {
  assert.deepEqual(
    scoped.parseRepositories("a, b\nmetacraft-labs/c a", "metacraft-labs"),
    ["a", "b", "c"],
  );
  assert.throws(
    () => scoped.parseRepositories("other/a", "metacraft-labs"),
    /not under the owner/,
  );
  assert.throws(
    () => scoped.parseRepositories("a/../b", "metacraft-labs"),
    /not/,
  );
  assert.deepEqual(scoped.parsePermissions("", "", "push"), {
    contents: "read",
  });
  assert.deepEqual(
    scoped.parsePermissions("read", "pull-requests:read", "pull_request"),
    {
      contents: "read",
      pull_requests: "read",
    },
  );
  assert.throws(
    () => scoped.parsePermissions("admin", "", "push"),
    /read or write/,
  );
  assert.throws(
    () => scoped.parsePermissions("read", "contents:write", "push"),
    /contents-permission/,
  );
  assert.throws(
    () => scoped.parsePermissions("read", "actions", "push"),
    /name:level/,
  );
});
