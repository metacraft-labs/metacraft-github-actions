// Contract suite for refresh-build-auth, run the way the runner runs it.
//
// The action is driven from its own action.yml: a small composite runner
// below reads the steps, evaluates the `${{ }}` expressions they use, gives
// each step the job's environment plus its own `env:`, runs `shell: bash`
// steps with the runner's bash flags and actions/github-script steps as
// github-script runs its script (an async function of `require` and `core`),
// skips a step after a failure unless its `if:` says always(), and reads each
// step's GITHUB_OUTPUT. An action.yml that is a node action is run the way the
// runner runs those instead (main with INPUT_*, then post with STATE_*), so
// the same checks judge either shape.
//
// GitHub's App endpoints are a loopback stand-in that verifies the App JWT,
// records every request and answers the way api.github.com documents; real
// Git and bash are used. Every check that something is absent has a negative
// control that plants it first, so a scan that finds nothing is known to look.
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
const ACTION = path.join(HERE, "action.yml");
const { publicKey, privateKey } = crypto.generateKeyPairSync("rsa", {
  modulusLength: 2048,
  publicKeyEncoding: { type: "spki", format: "pem" },
  privateKeyEncoding: { type: "pkcs8", format: "pem" },
});
// A line of the key's body: what a process that can read the key would find.
const KEY_NEEDLE = privateKey.split("\n")[1];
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
function job(t, { textTokens } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "scoped-token-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const dirs = {};
  for (const d of ["home", "runner-temp", "workspace", "bin", "cmd", "probe"]) {
    dirs[d] = path.join(root, d);
    fs.mkdirSync(dirs[d]);
  }
  for (const f of ["env", "state", "path"])
    fs.writeFileSync(path.join(dirs.cmd, f), "");
  // A Nix that reports the job's current access-tokens map, the way
  // `nix config show` prints it (or as JSON, for `--json`). The job's own
  // (older) GitHub token is in it, as setup-nix used to leave it.
  const tokens = `github.com=${OLD} github.com/metacraft-labs=${OLD} gitlab.com=keep-gitlab-sentinel`;
  const json = JSON.stringify({
    "access-tokens": {
      value: Object.fromEntries(tokens.split(" ").map((p) => p.split("="))),
    },
  });
  // `textTokens`: what the text form says instead, so a reader of the text
  // and a reader of the JSON can be told apart.
  fs.writeFileSync(
    path.join(dirs.bin, "nix"),
    "#!/bin/sh\n" +
      `case " $* " in *" --json "*) printf '%s' '${json}'; exit 0 ;; esac\n` +
      `printf '%s\\n' 'experimental-features = nix-command flakes' 'access-tokens = ${textTokens || tokens}'\n`,
    { mode: 0o755 },
  );
  return { root, ...dirs };
}

/** The job's environment, which every step starts from. No action inputs. */
function jobEnv(j, gh) {
  return {
    PATH: j.bin + path.delimiter + process.env.PATH,
    HOME: j.home,
    RUNNER_TEMP: j["runner-temp"],
    GITHUB_WORKSPACE: j.workspace,
    GITHUB_ENV: path.join(j.cmd, "env"),
    GITHUB_STATE: path.join(j.cmd, "state"),
    GITHUB_PATH: path.join(j.cmd, "path"),
    GITHUB_API_URL: gh.url,
    GITHUB_EVENT_NAME: "push",
    GIT_CONFIG_NOSYSTEM: "1",
    GIT_TERMINAL_PROMPT: "0",
    // The job's existing scoped Git credential, as scoped-git-auth installed
    // it, answering with the job's older token.
    GIT_CONFIG_COUNT: "2",
    GIT_CONFIG_KEY_0: "credential.https://github.com/metacraft-labs/.helper",
    GIT_CONFIG_VALUE_0: "",
    GIT_CONFIG_KEY_1: "credential.https://github.com/metacraft-labs/.helper",
    GIT_CONFIG_VALUE_1: `!f() { echo username=x-access-token; echo password=${OLD}; }; f`,
    NIX_CONFIG: "experimental-features = nix-command flakes\n",
  };
}

function baseInputs(inputs) {
  const all = {
    "app-id": "12345",
    "private-key": privateKey,
    owner: "metacraft-labs",
    repositories: "codetracer-pm metacraft-labs/repo-workspaces",
    "contents-permission": "read",
    permissions: "",
    run: "",
    "working-directory": "",
  };
  for (const [k, v] of Object.entries(inputs || {})) {
    if (v === undefined) delete all[k];
    else all[k] = v;
  }
  return all;
}

// ---------------------------------------------------------------------------
// A composite runner for this action.yml.

const indent = (l) => l.length - l.trimStart().length;
const unquote = (v) => {
  const t = v.trim();
  return /^["']/.test(t)
    ? t.replace(/^(["'])(.*)\1$/, "$2")
    : t.replace(/\s+#.*$/, "");
};

/** The manifest: `using`, input defaults, and the composite steps. */
function readAction(file = ACTION) {
  const lines = fs.readFileSync(file, "utf8").split("\n");
  const using = (/^ {2}using:\s*(\S+)/m.exec(lines.join("\n")) || [])[1];
  const defaults = {};
  let input = null;
  let section = "";
  for (const l of lines) {
    if (/^\S/.test(l)) section = l.replace(/:.*/, "");
    if (section !== "inputs") continue;
    let m = /^ {2}([A-Za-z0-9_-]+):\s*$/.exec(l);
    if (m) input = m[1];
    m = /^ {4}default:\s*(.*)$/.exec(l);
    if (m && input) defaults[input] = unquote(m[1]);
  }
  const steps = [];
  const start = lines.findIndex((l) => /^ {2}steps:\s*$/.test(l));
  for (let i = start + 1; start >= 0 && i < lines.length; i++) {
    const l = lines[i];
    if (l.trim() === "" || l.trimStart().startsWith("#")) continue;
    if (indent(l) < 4) break;
    if (/^ {4}- /.test(l)) steps.push({ env: {}, with: {} });
    const step = steps[steps.length - 1];
    const m = /^ {4}(?:- | {2})([A-Za-z0-9_-]+):\s*(.*)$/.exec(l);
    if (!m) continue;
    const [, key, rest] = m;
    if (key === "env" || key === "with") {
      for (i++; i < lines.length; i++) {
        const e = /^ {8}([A-Za-z0-9_-]+):\s*(.*)$/.exec(lines[i]);
        if (!e) {
          if (lines[i].trim() === "" || indent(lines[i]) > 8) continue;
          i--;
          break;
        }
        if (e[2].trim() === "|") {
          const body = [];
          while (
            i + 1 < lines.length &&
            (lines[i + 1].trim() === "" || indent(lines[i + 1]) >= 10)
          )
            body.push(lines[++i].slice(10));
          step[key][e[1]] = body.join("\n").trim() + "\n";
        } else step[key][e[1]] = unquote(e[2]);
      }
    } else if (rest.trim() === "|") {
      const body = [];
      while (
        i + 1 < lines.length &&
        (lines[i + 1].trim() === "" || indent(lines[i + 1]) >= 8)
      )
        body.push(lines[++i].slice(8));
      step[key] = body.join("\n").trim() + "\n";
    } else step[key] = unquote(rest);
  }
  return { using, defaults, steps };
}

/**
 * The `${{ }}` expressions this action uses: references, literals, ==, !=,
 * &&, ||, !, always() and three functions. Text compares without regard to
 * case, as on the runner.
 */
function evaluate(expr, ctx) {
  const tokens =
    expr.match(
      /'[^']*'|==|!=|&&|\|\||!|\(|\)|,|[A-Za-z_][A-Za-z0-9_.-]*(?:\(\))?/g,
    ) || [];
  let pos = 0;
  const peek = () => tokens[pos];
  const truthy = (v) =>
    v !== "" && v !== false && v !== null && v !== undefined;
  const primary = () => {
    const t = tokens[pos++];
    if (t === "(") {
      const v = or();
      pos++;
      return v;
    }
    if (t === "!") return !truthy(primary());
    if (t.startsWith("'")) return t.slice(1, -1);
    if (t === "always()") return true;
    if (peek() === "(") {
      const args = [];
      do {
        pos++;
        args.push(String(or()).toLowerCase());
      } while (peek() === ",");
      pos++;
      if (t === "startsWith") return args[0].startsWith(args[1]);
      if (t === "contains") return args[0].includes(args[1]);
      if (t === "format") return args[0].replace("{0}", args[1]);
      throw new Error(`the runner here has no function ${t}`);
    }
    if (t === "true" || t === "false") return t === "true";
    const parts = t.split(".");
    let v = ctx;
    for (const p of parts) v = v == null ? undefined : v[p];
    return v === undefined ? "" : v;
  };
  const cmp = () => {
    let v = primary();
    while (peek() === "==" || peek() === "!=") {
      const op = tokens[pos++];
      const w = primary();
      const same = String(v).toLowerCase() === String(w).toLowerCase();
      v = op === "==" ? same : !same;
    }
    return v;
  };
  const and = () => {
    let v = cmp();
    while (peek() === "&&") {
      pos++;
      const w = cmp();
      v = truthy(v) ? w : v;
    }
    return v;
  };
  const or = () => {
    let v = and();
    while (peek() === "||") {
      pos++;
      const w = and();
      v = truthy(v) ? v : w;
    }
    return v;
  };
  return or();
}

function render(value, ctx) {
  return String(value).replace(/\$\{\{([\s\S]*?)\}\}/g, (_, e) => {
    const v = evaluate(e, ctx);
    return typeof v === "boolean" ? String(v) : String(v ?? "");
  });
}

function readOutputs(file) {
  const out = {};
  const text = fs.existsSync(file) ? fs.readFileSync(file, "utf8") : "";
  const re = /^([^=\n<]+)<<(\S+)\n([\s\S]*?)\n\2$|^([^=\n<]+)=(.*)$/gm;
  for (const m of text.matchAll(re)) {
    if (m[1]) out[m[1]] = m[3];
    else out[m[4]] = m[5];
  }
  return out;
}

function spawnStep(argv, env, cwd) {
  return new Promise((resolve) => {
    const child = spawn(argv[0], argv.slice(1), { env, cwd });
    let out = "";
    child.stdout.on("data", (d) => (out += d));
    child.stderr.on("data", (d) => (out += d));
    child.on("error", (e) => resolve({ code: 127, out: out + e.message }));
    child.on("exit", (code, signal) =>
      resolve({ code: signal ? 1 : code, out }),
    );
  });
}

// actions/github-script: the script is the body of an async function of
// `require` and `core`; a throw fails the step. Its own inputs are in its
// environment, as the runner hands them to any node action.
const GITHUB_SCRIPT_HARNESS = `
const fs = require("node:fs");
const crypto = require("node:crypto");
const core = {
  setOutput(name, value) {
    const d = "ghadelimiter_" + crypto.randomUUID();
    fs.appendFileSync(process.env.GITHUB_OUTPUT, name + "<<" + d + "\\n" + value + "\\n" + d + "\\n");
  },
  setSecret(value) { process.stdout.write("::add-mask::" + value + "\\n"); },
  exportVariable() { throw new Error("exportVariable reaches later steps"); },
  addPath() { throw new Error("addPath reaches later steps"); },
};
const AsyncFunction = (async () => {}).constructor;
new AsyncFunction("require", "core", process.env["INPUT_SCRIPT"])(require, core).then(
  () => process.exit(0),
  (error) => { console.log("::error::" + error.message); process.exit(1); },
);
`;

/** Run the action at `actionFile` with `inputs`; the steps' log and the outcome. */
async function runAction(
  j,
  gh,
  inputs,
  { actionFile = ACTION, env: extra = {}, github = {} } = {},
) {
  const action = readAction(actionFile);
  const dir = path.dirname(actionFile);
  const all = baseInputs(inputs);
  const base = { ...jobEnv(j, gh), ...extra };
  if (/^node/.test(action.using || "")) return runNodeAction(j, dir, all, base);
  assert.equal(
    action.using,
    "composite",
    "action.yml is neither node nor composite",
  );
  const inputsCtx = { ...action.defaults, ...all };
  const ctx = {
    inputs: inputsCtx,
    steps: {},
    github: {
      workspace: j.workspace,
      event_name: "push",
      repository: "metacraft-labs/consumer",
      ref: "refs/heads/agents",
      ...github,
    },
  };
  const keyed = [];
  let failed = false;
  let out = "";
  let n = 0;
  for (const step of action.steps) {
    const cond = step.if
      ? evaluate(step.if.replace(/^\$\{\{|\}\}$/g, ""), {
          ...ctx,
          always: true,
        })
      : !failed;
    const runIt = step.if
      ? cond && (!failed || /always\(\)/.test(step.if))
      : !failed;
    if (!runIt) continue;
    const output = path.join(j.cmd, `output.${++n}`);
    fs.writeFileSync(output, "");
    const env = { ...base, GITHUB_OUTPUT: output, GITHUB_ACTION_PATH: dir };
    for (const [k, v] of Object.entries(step.env)) env[k] = render(v, ctx);
    if (Object.values(env).some((v) => String(v).includes(KEY_NEEDLE)))
      keyed.push(step.id || step.name);
    const cwd = step["working-directory"]
      ? render(step["working-directory"], ctx)
      : j.workspace;
    let r;
    if (step.run !== undefined) {
      assert.equal(step.shell, "bash", `step ${step.name}: shell`);
      const script = path.join(j.cmd, `step.${n}.sh`);
      fs.writeFileSync(script, render(step.run, ctx));
      r = await spawnStep(
        ["bash", "--noprofile", "--norc", "-eo", "pipefail", script],
        env,
        cwd,
      );
    } else if (/^actions\/github-script@[0-9a-f]{40}$/.test(step.uses || "")) {
      env.INPUT_SCRIPT = render(step.with.script, ctx);
      env["INPUT_GITHUB-TOKEN"] = "github-script-job-token-sentinel";
      r = await spawnStep(
        [process.execPath, "-e", GITHUB_SCRIPT_HARNESS],
        env,
        cwd,
      );
    } else if (/\/setup-dev-env\/compat-revoke@[0-9a-f]{40}$/.test(step.uses)) {
      env.INPUT_TOKEN = render(step.with.token, ctx);
      const main = path.join(HERE, "../setup-dev-env/compat-revoke/main.cjs");
      r = await spawnStep([process.execPath, main], env, cwd);
    } else
      throw new Error(
        `step ${step.name}: the runner here cannot run ${step.uses}`,
      );
    out += r.out;
    if (step.id) ctx.steps[step.id] = { outputs: readOutputs(output) };
    if (r.code !== 0) failed = true;
  }
  return { code: failed ? 1 : 0, out, keyed };
}

/** How the runner starts a node action: main with INPUT_*, then post with STATE_*. */
async function runNodeAction(j, dir, inputs, base) {
  const env = { ...base, GITHUB_OUTPUT: path.join(j.cmd, "output.node") };
  for (const [k, v] of Object.entries(inputs))
    env["INPUT_" + k.toUpperCase()] = v;
  const main = await spawnStep(
    [process.execPath, path.join(dir, "main.cjs")],
    env,
    j.workspace,
  );
  const state = fs.readFileSync(env.GITHUB_STATE, "utf8");
  const postEnv = {
    PATH: process.env.PATH,
    HOME: j.home,
    GITHUB_API_URL: base.GITHUB_API_URL,
  };
  for (const m of state.matchAll(/^(\w+)<<(\S+)\n([\s\S]*?)\n\2$/gm))
    postEnv["STATE_" + m[1]] = m[3];
  const post = await spawnStep(
    [process.execPath, path.join(dir, "post.cjs")],
    postEnv,
    j.workspace,
  );
  return { code: main.code || post.code, out: main.out + post.out };
}

// ---------------------------------------------------------------------------
// Where a later step, or a process beside the command, could find a secret.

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
function leaks(j, token) {
  // The runner reads each step's GITHUB_OUTPUT into that step's outputs and
  // deletes the file; a composite step's outputs reach only the action's own
  // later steps.
  const hits = filesContaining(j.root, token).filter(
    (p) => !/[/\\]output\.\d+$/.test(p),
  );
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

// The command a caller's `run:` would be, looking for the key the way any
// process of the job's user can: its own environment, and every ancestor's
// and every other process's environment as the kernel recorded it at exec
// (/proc/<pid>/environ on Linux, `ps -E` on macOS). It reads the needle from
// a file, so neither the key nor a piece of it is in any command line or
// environment of its own. It never prints an environment, only verdicts. It
// runs under the `-e` the action's bash gives a command.
const PROBE = `
set -u
res="$PROBE_OUT"
needle="$PROBE_NEEDLE"
look() { # look PID: 0 found, 1 not found, 2 unreadable
  if [ -d /proc/self ]; then
    grep -qF -f "$needle" "/proc/$1/environ" 2>/dev/null; return $?
  fi
  e="$(ps -wwE -p "$1" -o command= 2>/dev/null)" || return 2
  [ -n "$e" ] || return 2
  printf '%s\\n' "$e" | grep -qF -f "$needle" && return 0
  return 1
}
parent_of() {
  if [ -d /proc/self ]; then sed -n 's/^PPid:[[:space:]]*//p' "/proc/$1/status" 2>/dev/null
  else ps -o ppid= -p "$1" 2>/dev/null | tr -d '[:space:]'; fi
}
pid=$$
while [ -n "$pid" ] && [ "$pid" -gt 1 ]; do
  rc=0
  look "$pid" || rc=$?
  case $rc in
  0) echo "ancestor-has-key $pid" >>"$res" ;;
  1) echo "ancestor-clean $pid" >>"$res" ;;
  *) echo "ancestor-unreadable $pid" >>"$res" ;;
  esac
  pid="$(parent_of "$pid")"
done
if [ -d /proc/self ]; then
  for f in /proc/[0-9]*/environ; do
    grep -qF -f "$needle" "$f" 2>/dev/null && echo "process-has-key \${f%/environ}" >>"$res"
  done
else
  ps -wwEax -o pid=,command= 2>/dev/null | grep -F -f "$needle" | awk '{print "process-has-key " $1}' >>"$res"
fi
test -n "\${GH_TOKEN:-}" && echo "command-has-token" >>"$res"
true
`;

function probeFiles(j, needle) {
  const needleFile = path.join(j.probe, "needle");
  fs.writeFileSync(needleFile, needle + "\n");
  const res = path.join(j.probe, "result");
  return { needleFile, res, env: { PROBE_OUT: res, PROBE_NEEDLE: needleFile } };
}

function probeVerdicts(res) {
  return fs.existsSync(res)
    ? fs.readFileSync(res, "utf8").trim().split("\n")
    : [];
}

// ---------------------------------------------------------------------------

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
  'case "$last" in *"github.com=' +
    OLD +
    '"*) ;; *) echo nix-drops-old-github-token >> "$out";; esac',
  // None of the action's inputs or its own variables.
  'env | grep -q "^INPUT_" || echo no-inputs >> "$out"',
  'env | grep -q "^MCL_STEP_TOKEN=\\|^MCL_STEP_COMMAND=\\|^MCL_APP_PRIVATE_KEY=" || echo no-action-variables >> "$out"',
  'test "$PWD" = "$EXPECT_PWD" && echo runs-in-working-directory >> "$out"',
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

test("the command gets the token, nothing later can find it, and it is revoked", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  const results = path.join(j.root, "results");
  const sub = path.join(j.workspace, "sub");
  fs.mkdirSync(sub);
  const r = await runAction(
    j,
    gh,
    { run: CHECK_STEP, "working-directory": sub },
    { env: { RESULTS: results, EXPECT_PWD: sub } },
  );
  assert.equal(r.code, 0, r.out);
  assert.deepEqual(gh.minted(), [
    {
      repositories: ["codetracer-pm", "repo-workspaces"],
      permissions: { contents: "read" },
    },
  ]);
  const [token] = gh.revoked();
  assert.ok(token, "the token was not revoked");
  assert.equal(gh.live.size, 0, "a minted token is still live");
  assert.deepEqual(fs.readFileSync(results, "utf8").trim().split("\n"), [
    "gh-token-set",
    "git-uses-step-token",
    "nix-uses-step-token",
    "nix-keeps-other-hosts",
    "nix-drops-old-github-token",
    "no-inputs",
    "no-action-variables",
    "runs-in-working-directory",
  ]);
  assert.deepEqual(leaks(j, token), []);
  assert.ok(r.out.includes("::add-mask::" + token), "the token was not masked");
  assert.ok(
    !r.out
      .split("\n")
      .some((l) => l.includes(token) && !l.startsWith("::add-mask::")),
  );
});

test("the command can read the App key from no process: not its own environment, an ancestor's, or any other", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  const probe = probeFiles(j, KEY_NEEDLE);
  const r = await runAction(j, gh, { run: PROBE }, { env: probe.env });
  assert.equal(r.code, 0, r.out);
  const verdicts = probeVerdicts(probe.res);
  assert.ok(verdicts.includes("command-has-token"), verdicts.join("\n"));
  // The probe read at least its own and its parent's environment, so a clean
  // verdict is a reading, not a failure to read.
  assert.ok(
    verdicts.filter((v) => v.startsWith("ancestor-clean")).length >= 2,
    `the probe could not read its ancestors' environments:\n${verdicts.join("\n")}`,
  );
  const found = verdicts.filter((v) => /-has-key /.test(v));
  assert.deepEqual(found, [], "the command could read the App private key");
  assert.equal(gh.live.size, 0);
});

test("negative control: the probe finds a key its parent holds, though the child's own environment was scrubbed", async (t) => {
  // The shape refresh-build-auth used to have: a node process with the key in
  // its environment starts the command with that variable deleted.
  const j = job(t);
  const probe = probeFiles(j, KEY_NEEDLE);
  const parent = `
    const { spawn } = require("node:child_process");
    const env = { ...process.env };
    delete env["INPUT_PRIVATE-KEY"];
    spawn("bash", ["--noprofile", "--norc", "-c", process.env.PROBE_SCRIPT], { env, stdio: "inherit" })
      .on("exit", (code) => process.exit(code));
  `;
  const r = await spawnStep(
    [process.execPath, "-e", parent],
    {
      PATH: process.env.PATH,
      "INPUT_PRIVATE-KEY": privateKey,
      PROBE_SCRIPT: PROBE,
      ...probe.env,
    },
    j.workspace,
  );
  assert.equal(r.code, 0, r.out);
  const verdicts = probeVerdicts(probe.res);
  assert.ok(
    verdicts.some((v) => v.startsWith("ancestor-has-key")),
    `the probe did not find the key in its parent's environment:\n${verdicts.join("\n")}`,
  );
  // The child's own environment was clean: the parent is where it found it.
  assert.ok(verdicts[0].startsWith("ancestor-clean"), verdicts.join("\n"));
});

test("MUTANT: an action.yml that hands the key to the command's step is caught", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  const dir = fs.mkdtempSync(
    path.join(os.tmpdir(), "refresh-build-auth-mutant-"),
  );
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  for (const f of [
    "scoped-token.cjs",
    "run-step.sh",
    "step-token-env.sh",
    "nix-access-tokens.cjs",
  ])
    fs.copyFileSync(path.join(HERE, f), path.join(dir, f));
  const text = fs.readFileSync(ACTION, "utf8");
  const mutated = text.replace(
    "        MCL_STEP_COMMAND: ${{ inputs.run }}\n",
    "        MCL_STEP_COMMAND: ${{ inputs.run }}\n        MCL_KEY_FOR_LATER: ${{ inputs.private-key }}\n",
  );
  assert.notEqual(mutated, text, "the mutation applied");
  fs.writeFileSync(path.join(dir, "action.yml"), mutated);
  const probe = probeFiles(j, KEY_NEEDLE);
  const r = await runAction(
    j,
    gh,
    { run: PROBE },
    { actionFile: path.join(dir, "action.yml"), env: probe.env },
  );
  assert.equal(r.code, 0, r.out);
  assert.ok(
    probeVerdicts(probe.res).some((v) => /-has-key /.test(v)),
    "the key in the command's step went unnoticed",
  );
});

test("the action's shape: mint, command, revoke; the key reaches the mint step only", () => {
  const action = readAction();
  assert.equal(action.using, "composite");
  const names = action.steps.map((s) => s.id || s.name);
  const mint = action.steps.findIndex((s) => s.id === "mint");
  const command = action.steps.findIndex(
    (s) => s.run && /run-step\.sh/.test(s.run),
  );
  const revoke = action.steps.findIndex((s) =>
    /revokeStep/.test((s.with || {}).script || ""),
  );
  assert.ok(mint >= 0 && command > mint && revoke > command, names.join(", "));
  assert.equal(revoke, action.steps.length - 1, "revoke is the last step");
  assert.match(action.steps[revoke].if, /always\(\)/);
  assert.match(
    action.steps[mint].uses,
    /^actions\/github-script@[0-9a-f]{40}$/,
  );
  assert.match(action.steps[mint].with.script, /mintStep\(core\)/);
  // Exactly one place names the key, and it is the mint step's env.
  const raw = fs.readFileSync(ACTION, "utf8");
  assert.equal(raw.match(/inputs\.private-key/g).length, 1);
  assert.equal(
    action.steps[mint].env.MCL_APP_PRIVATE_KEY,
    "${{ inputs.private-key }}",
  );
  for (const [i, s] of action.steps.entries()) {
    if (i === mint) continue;
    assert.ok(
      !JSON.stringify(s).includes("private-key"),
      `step ${s.name} names the key`,
    );
  }
  // The command's step reads the token, the owner and the command, nothing else of the action's.
  assert.deepEqual(Object.keys(action.steps[command].env).sort(), [
    "MCL_STEP_CARRIED_TOKENS",
    "MCL_STEP_COMMAND",
    "MCL_STEP_OWNER",
    "MCL_STEP_TOKEN",
  ]);
  // Nix is read, as JSON, before the mint and by a step without the key.
  const nixTokens = action.steps.findIndex((s) => s.id === "nix-tokens");
  assert.ok(nixTokens >= 0 && nixTokens < mint, names.join(", "));
  assert.match(action.steps[nixTokens].with.script, /\.carried\(core\)/);
  assert.equal(
    action.steps[command].env.MCL_STEP_CARRIED_TOKENS,
    "${{ steps.nix-tokens.outputs.carried }}",
  );
  // The node steps start no process, and nothing writes the token where a
  // later step reads it.
  const src = fs
    .readFileSync(path.join(HERE, "scoped-token.cjs"), "utf8")
    .replace(/^\s*\/\/.*$/gm, "");
  for (const banned of [
    "child_process",
    "spawn",
    "execFile",
    "GITHUB_ENV",
    "GITHUB_STATE",
    "netrc",
    "nix.conf",
    "--global",
    "exportVariable",
  ])
    assert.ok(!src.includes(banned), `scoped-token.cjs uses ${banned}`);
  assert.ok(
    !fs.existsSync(path.join(HERE, "main.cjs")) &&
      !fs.existsSync(path.join(HERE, "post.cjs")),
  );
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

test("a failing command still revokes the token, and the action fails", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  const r = await runAction(j, gh, { run: "echo building; exit 3" });
  assert.equal(r.code, 1, r.out);
  assert.match(r.out, /building/);
  assert.equal(gh.revoked().length, 1);
  assert.equal(gh.live.size, 0);
});

test("negative control: without run nothing is minted", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  for (const run of ["", undefined]) {
    const r = await runAction(j, gh, { run });
    assert.equal(r.code, 1, r.out);
    assert.match(r.out, /run is required/);
  }
  assert.equal(gh.seen.length, 0);
});

test("compatibility mode: neither run nor repositories hands later steps a read-only token until the job ends", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  const r = await runAction(j, gh, { run: "", repositories: "" });
  assert.equal(r.code, 0, r.out);
  assert.match(
    r.out,
    /^::warning title=refresh-build-auth compatibility mode::refresh-build-auth-compat .*ends=2027-02-01/m,
  );
  const asked = gh.seen
    .filter((q) => q.method === "POST")
    .map((q) => JSON.parse(q.body));
  assert.deepEqual(asked, [
    { permissions: { contents: "read", metadata: "read" } },
  ]);
  // The later steps have it, the key reached none of them, and it is live.
  const [token] = [...gh.live];
  const handed = fs.readFileSync(path.join(j.cmd, "env"), "utf8");
  assert.ok(handed.includes(token));
  assert.ok(!handed.includes(privateKey.split("\n")[1]));
  assert.equal(gh.live.size, 1);
  // The job ends: compat-revoke's post step.
  const state = readOutputs(path.join(j.cmd, "state"));
  const post = path.join(HERE, "../setup-dev-env/compat-revoke/post.cjs");
  const end = await spawnStep(
    [process.execPath, post],
    {
      PATH: process.env.PATH,
      STATE_token: state.token,
      GITHUB_API_URL: gh.url,
    },
    j.workspace,
  );
  assert.equal(end.code, 0, end.out);
  assert.equal(gh.live.size, 0);
});

/** The run's context for a pull request event with its head in `head`. */
const pullRequest = (event_name, head) => ({
  event_name,
  event: { pull_request: { head: { repo: head && { full_name: head } } } },
});
const QUEUE_REF = "refs/heads/gh-readonly-queue/main/pr-7-0123456789abcdef";
const NOT_OUR_HEAD = {
  "a fork's pull request": pullRequest("pull_request", "someone/consumer"),
  "a fork's pull_request_target": pullRequest(
    "pull_request_target",
    "someone/consumer",
  ),
  "a deleted fork's": pullRequest("pull_request_target", null),
  "no payload": { event_name: "pull_request" },
  "a merge group": { event_name: "merge_group", ref: QUEUE_REF },
  "a push to a merge queue's branch": { event_name: "push", ref: QUEUE_REF },
  "a manual run on a merge queue's branch": {
    event_name: "workflow_dispatch",
    ref: QUEUE_REF,
  },
  "a queue branch in other letter case": {
    event_name: "push",
    ref: QUEUE_REF.replace("gh-readonly-queue", "GH-Readonly-Queue"),
  },
  "a workflow_run": { event_name: "workflow_run" },
};
const OUR_HEAD = {
  "a push": { event_name: "push" },
  "a schedule": { event_name: "schedule" },
  "our own pull request": pullRequest(
    "pull_request",
    "Metacraft-Labs/Consumer",
  ),
};
// Allowed with `repositories`; compatibility mode serves no such event.
const NAMED_ONLY = {
  "a release": { event_name: "release", ref: "refs/tags/v1" },
  "our own pull request's review": pullRequest(
    "pull_request_review",
    "metacraft-labs/consumer",
  ),
};

test("a run whose head is not shown to be in this repository: the key reaches no step and nothing is minted", async (t) => {
  for (const [name, github] of Object.entries(NOT_OUR_HEAD)) {
    // A call that names repositories fails, and its command never runs.
    const gh = await fakeGitHub(t);
    const named = await runAction(
      job(t),
      gh,
      { run: "echo must-not-run" },
      { github },
    );
    assert.equal(named.code, 1, name);
    assert.match(named.out, /mints no token in this run: /, name);
    assert.doesNotMatch(named.out, /^must-not-run/m, name);
    assert.deepEqual(named.keyed, [], name);
    // A compatibility call goes on, with a warning, and hands on nothing.
    const j = job(t);
    const compat = await runAction(
      j,
      gh,
      { run: "", repositories: "" },
      { github },
    );
    assert.equal(compat.code, 0, compat.out);
    assert.deepEqual(compat.keyed, [], name);
    assert.match(compat.out, /^::warning title=refresh-build-auth /m, name);
    // What the job had before stays: this action takes nothing away.
    assert.match(compat.out, /credential an earlier step gave them\. /, name);
    assert.doesNotMatch(compat.out, /anonymous/, name);
    assert.equal(fs.readFileSync(path.join(j.cmd, "env"), "utf8"), "", name);
    assert.deepEqual(gh.seen, [], name);
  }
});

test("a run compatibility mode serves no token: the key reaches the mint step only when repositories are named", async (t) => {
  for (const [name, github] of Object.entries(NAMED_ONLY)) {
    const gh = await fakeGitHub(t);
    const named = await runAction(job(t), gh, { run: "true" }, { github });
    assert.equal(named.code, 0, named.out);
    assert.deepEqual(named.keyed, ["mint"], name);
    const compat = await runAction(
      job(t),
      gh,
      { run: "", repositories: "" },
      { github },
    );
    assert.equal(compat.code, 0, compat.out);
    assert.deepEqual(compat.keyed, [], name);
    assert.match(compat.out, /a run of this event/, name);
    assert.equal(gh.minted().length, 1, name);
  }
});

test("compatibility mode: the job's own REPOSITORIES and GH_TOKEN_INPUT variables change nothing", async (t) => {
  const env = { REPOSITORIES: "io-mon", GH_TOKEN_INPUT: "someone-elses" };
  const inputs = { run: "", repositories: "" };
  const gh = await fakeGitHub(t);
  const github = NOT_OUR_HEAD["a merge group"];
  const refused = await runAction(job(t), gh, inputs, { github, env });
  assert.equal(refused.code, 0, refused.out);
  assert.match(refused.out, /No new token is minted/);
  assert.deepEqual(gh.seen, []);
  const minted = await runAction(job(t), gh, inputs, { env });
  assert.equal(minted.code, 0, minted.out);
  assert.deepEqual(gh.minted(), [
    { permissions: { contents: "read", metadata: "read" } },
  ]);
});

test("a run whose head is in this repository: the key reaches the mint step alone", async (t) => {
  for (const [name, github] of Object.entries(OUR_HEAD))
    for (const inputs of [{ run: "true" }, { run: "", repositories: "" }]) {
      const gh = await fakeGitHub(t);
      const r = await runAction(job(t), gh, inputs, { github });
      assert.equal(r.code, 0, r.out);
      assert.deepEqual(r.keyed, ["mint"], name);
      assert.equal(gh.minted().length, 1, name);
    }
});

/** A copy of the two actions' files, and of action.yml without `removed`. */
function changedAction(t, { module, removed }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "refresh-head-mutant-"));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const copy = path.join(dir, "refresh-build-auth");
  fs.mkdirSync(copy);
  for (const f of fs.readdirSync(HERE))
    fs.copyFileSync(path.join(HERE, f), path.join(copy, f));
  fs.mkdirSync(path.join(dir, "setup-dev-env"));
  for (const f of ["action-token.cjs", "compat-token.cjs"])
    fs.copyFileSync(
      path.join(HERE, "../setup-dev-env", f),
      path.join(dir, "setup-dev-env", f),
    );
  for (const [file, from, to] of [
    module && ["scoped-token.cjs", ...module],
    removed && ["action.yml", removed, ""],
  ].filter(Boolean)) {
    const text = fs.readFileSync(path.join(copy, file), "utf8");
    assert.equal(text.split(from).length, 2, from);
    fs.writeFileSync(
      path.join(copy, file),
      text.replace(from, () => to),
    );
  }
  return path.join(copy, "action.yml");
}

// The part of the mint step's `if:` that the runner evaluates by itself.
const [, RUNNER_HEAD_CHECK = ""] =
  /steps\.head\.outputs\.mint == 'true'( && !startsWith\(.*\)) \}\}\n/.exec(
    fs.readFileSync(ACTION, "utf8"),
  ) || [];

test("a head check switched off in the module on disk: the key still reaches no step", async (t) => {
  const module = [
    "function laterMintDenied(env) {\n",
    'function laterMintDenied(env) {\n  return "";\n',
  ];
  const off = changedAction(t, { module });
  const both = changedAction(t, { module, removed: RUNNER_HEAD_CHECK });
  for (const [name, github] of Object.entries(NOT_OUR_HEAD))
    for (const inputs of [{ run: "true" }, { run: "", repositories: "" }]) {
      const gh = await fakeGitHub(t);
      const r = await runAction(job(t), gh, inputs, {
        actionFile: off,
        github,
      });
      assert.deepEqual(r.keyed, [], name);
      assert.deepEqual(gh.seen, [], name);
    }
  // Without the runner's half the same change hands the key over.
  const gh = await fakeGitHub(t);
  const github = NOT_OUR_HEAD["a fork's pull_request_target"];
  const r = await runAction(
    job(t),
    gh,
    { run: "true" },
    { actionFile: both, github },
  );
  assert.deepEqual(r.keyed, ["mint"], "the control saw the key");
});

test("setup-dev-env's two mints have the same condition for the runner", () => {
  assert.notEqual(RUNNER_HEAD_CHECK, "");
  const other = fs.readFileSync(
    path.join(HERE, "../setup-dev-env/action.yml"),
    "utf8",
  );
  assert.ok(
    other.includes(
      `\n      if: \${{ steps.action-token.outputs.minted == 'true' && steps.repro-cli.outputs.install-source == 'source'${RUNNER_HEAD_CHECK} }}\n`,
    ),
  );
  assert.ok(
    other.includes(
      `\n        APP_PRIVATE_KEY: \${{ (${RUNNER_HEAD_CHECK.slice(" && ".length)} || inputs.repositories == '' && `,
    ),
  );
});

test("MUTANT: a mint step without its condition gets the key, and still mints nothing", async (t) => {
  const condition = `      if: \${{ steps.head.outputs.mint == 'true'${RUNNER_HEAD_CHECK} }}\n`;
  const actionFile = changedAction(t, { removed: condition });
  const gh = await fakeGitHub(t);
  const r = await runAction(
    job(t),
    gh,
    { run: "", repositories: "" },
    { actionFile, github: NOT_OUR_HEAD["a merge group"] },
  );
  assert.deepEqual(r.keyed, ["mint"], "the key was seen in the step");
  assert.deepEqual(gh.seen, [], "the module's own check still refuses");
});

test("compatibility mode: the token is registered for revocation even when the job is cancelled right after the mint", () => {
  const register = readAction(ACTION).steps.filter((s) =>
    /\/compat-revoke@/.test(s.uses || ""),
  );
  assert.equal(register.length, 1);
  assert.equal(
    register[0].if,
    "${{ always() && steps.mint.outputs.compat == 'true' }}",
  );
});

test("negative control: the command step refuses a token-less run and action inputs in its environment", async (t) => {
  const j = job(t);
  const step = (env) =>
    spawnStep(
      ["bash", "--noprofile", "--norc", path.join(HERE, "run-step.sh")],
      { PATH: j.bin + path.delimiter + process.env.PATH, HOME: j.home, ...env },
      j.workspace,
    );
  let r = await step({ MCL_STEP_COMMAND: "echo must-not-run" });
  assert.equal(r.code, 1);
  assert.match(r.out, /handed out no token/);
  r = await step({
    MCL_STEP_TOKEN: "t",
    MCL_STEP_COMMAND: "echo must-not-run",
    "INPUT_PRIVATE-KEY": "k",
  });
  assert.equal(r.code, 1);
  assert.match(r.out, /received action inputs/);
  // GH_TOKEN from the job is not taken for the step's token.
  r = await step({
    GH_TOKEN: "job-token",
    MCL_STEP_COMMAND: "echo must-not-run",
  });
  assert.equal(r.code, 1);
  assert.ok(!r.out.includes("must-not-run"));
  r = await step({ MCL_STEP_TOKEN: "t", MCL_STEP_COMMAND: "echo ran" });
  assert.equal(r.code, 0, r.out);
  assert.match(r.out, /^ran$/m);
});

test("negative control: no repositories is refused before any request", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  for (const repositories of ["", "  ,  "]) {
    const r = await runAction(j, gh, {
      repositories,
      run: "echo must-not-run",
    });
    assert.equal(r.code, 1);
    assert.match(r.out, /repositories is required/);
    assert.ok(!r.out.includes("must-not-run"));
  }
  assert.equal(gh.seen.length, 0);
});

test("negative control: write is refused in pull_request, pull_request_target and merge_group runs", async (t) => {
  const gh = await fakeGitHub(t);
  const j = job(t);
  for (const event of ["pull_request", "pull_request_target", "merge_group"]) {
    for (const inputs of [
      { "contents-permission": "write" },
      { permissions: "pull-requests:write" },
    ]) {
      const r = await runAction(
        j,
        gh,
        { ...inputs, run: "echo must-not-run" },
        { env: { GITHUB_EVENT_NAME: event } },
      );
      assert.equal(r.code, 1, `${event} ${JSON.stringify(inputs)}`);
      assert.match(r.out, /may not mint a token with/);
    }
  }
  assert.equal(gh.seen.length, 0);
  // The same write request on a push mints, with exactly that request.
  const r = await runAction(j, gh, {
    "contents-permission": "write",
    repositories: "metacraft-desktop-packages",
    run: "true",
  });
  assert.equal(r.code, 0, r.out);
  assert.deepEqual(gh.minted(), [
    {
      repositories: ["metacraft-desktop-packages"],
      permissions: { contents: "write" },
    },
  ]);
  assert.equal(gh.live.size, 0);
});

test("negative control: a token that carries more than requested is revoked and the command never runs", async (t) => {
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
    const r = await runAction(j, gh, { run: "echo must-not-run" });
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

test("the other hosts' Nix tokens come from Nix's JSON configuration, not its text", async (t) => {
  const gh = await fakeGitHub(t);
  // The text form disagrees with the JSON: a text parse carries the wrong
  // gitlab.com token and keeps the job's old GitHub token in the map.
  const j = job(t, {
    textTokens: `github.com=${OLD} gitlab.com=text-parse-sentinel`,
  });
  const results = path.join(j.root, "results");
  const r = await runAction(
    j,
    gh,
    {
      run: [
        'last="$(printf "%s" "$NIX_CONFIG" | tail -n 1)"',
        'case "$last" in *"gitlab.com=keep-gitlab-sentinel"*) echo json-value >> "$RESULTS";; esac',
        'case "$last" in *"text-parse-sentinel"*) echo text-value >> "$RESULTS";; esac',
      ].join("\n"),
    },
    { env: { RESULTS: results } },
  );
  assert.equal(r.code, 0, r.out);
  assert.deepEqual(fs.readFileSync(results, "utf8").trim().split("\n"), [
    "json-value",
  ]);
  assert.ok(r.out.includes("::add-mask::keep-gitlab-sentinel"), "masked");
});

test("nix-access-tokens: the JSON map, the older spelling, no Nix, and malformed answers", () => {
  const nat = require("./nix-access-tokens.cjs");
  const json = JSON.stringify({
    "access-tokens": {
      value: { "github.com": "g", "github.com/o": "h", "gitlab.com": "l" },
    },
  });
  const run = (answers) => (cmd, args) =>
    answers[args.join(" ")] || { status: 1, stdout: "" };
  const current =
    "--extra-experimental-features nix-command config show --json";
  const older = "--extra-experimental-features nix-command show-config --json";
  const map = nat.effectiveAccessTokens(
    run({ [current]: { status: 0, stdout: json } }),
  );
  assert.deepEqual(map, {
    "github.com": "g",
    "github.com/o": "h",
    "gitlab.com": "l",
  });
  assert.deepEqual(
    nat.effectiveAccessTokens(run({ [older]: { status: 0, stdout: json } })),
    map,
  );
  assert.deepEqual(nat.otherHosts(map), ["gitlab.com=l"]);
  assert.equal(
    nat.effectiveAccessTokens(() => ({ error: { code: "ENOENT" } })),
    null,
  );
  assert.throws(() => nat.effectiveAccessTokens(run({})), /cannot read/);
  for (const bad of [
    "not json",
    '{"access-tokens":{"value":["a"]}}',
    '{"access-tokens":{"value":{"h":1}}}',
    '{"access-tokens":{"value":{"h":"a b"}}}',
    '{"access-tokens":{"value":{"a b":"t"}}}',
  ])
    assert.throws(
      () =>
        nat.effectiveAccessTokens(
          run({ [current]: { status: 0, stdout: bad } }),
        ),
      /Nix/,
      bad,
    );
  const out = {};
  const secrets = [];
  nat.carried(
    { setOutput: (k, v) => (out[k] = v), setSecret: (v) => secrets.push(v) },
    run({ [current]: { status: 0, stdout: json } }),
  );
  assert.deepEqual(out, { carried: "gitlab.com=l" });
  assert.deepEqual(secrets.sort(), ["g", "h", "l"]);
});

test("negative control: the command step refuses a carried token that names github.com or is not host=token", async (t) => {
  const j = job(t);
  for (const carried of ["github.com=x", "github.com/o=x", "garbage", "=x"]) {
    const r = await spawnStep(
      ["bash", "--noprofile", "--norc", path.join(HERE, "run-step.sh")],
      {
        PATH: j.bin + path.delimiter + process.env.PATH,
        HOME: j.home,
        MCL_STEP_TOKEN: "t",
        MCL_STEP_COMMAND: "echo must-not-run",
        MCL_STEP_CARRIED_TOKENS: carried,
      },
      j.workspace,
    );
    assert.equal(r.code, 1, carried);
    assert.ok(!r.out.includes("must-not-run"), carried);
  }
});
