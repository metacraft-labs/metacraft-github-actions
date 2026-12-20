// scoped-token.cjs -- the whole of refresh-build-auth: mint an App
// installation token that carries only the permissions and repositories a
// step asks for, hand it to that one step, and revoke it.
//
// WHAT IT NEVER DOES
// ------------------
// The token is never written where a later step can read it: not to
// GITHUB_ENV, not to a netrc, not to a Git config file, not to nix.conf,
// and not to any
// file in the workspace, HOME or RUNNER_TEMP. A later step of the same job
// runs the repository's own build code, which is not trusted with a
// credential minted for a different step.
//
// TWO WAYS TO USE IT
// ------------------
// * `run`: the action runs the command itself, with the token in that
//   command's process environment only: GH_TOKEN, a Git credential helper
//   that reads it from the environment (GIT_CONFIG_* entries, which come
//   after every file and earlier entry), and an `access-tokens` line
//   appended to NIX_CONFIG. The token is revoked as soon as the command
//   ends, whether it passed or failed.
// * no `run`: the token is the step output `token`, for the very next step
//   to pass on explicitly. It is revoked by this action's post step, which
//   runs at the end of the job whatever the job's outcome (`post-if:
//   always()`). The token is kept for that post step in the action's own
//   state (GITHUB_STATE), which the runner hands to the post step only.
//
// SCOPE
// -----
// `repositories` is required: a token for every repository the App can see
// is never handed out. `contents-permission` is read
// unless the caller asks for write, and `permissions` may name further
// `name:level` pairs. No level above read is granted to a pull_request,
// pull_request_target or merge_group run. The minted token's reported
// permissions and repositories are checked against the request; a token
// that carries anything more is revoked and the step fails.
"use strict";

const fs = require("node:fs");
const crypto = require("node:crypto");
const { spawn, spawnSync } = require("node:child_process");

function base64url(value) {
  return Buffer.from(value).toString("base64url");
}

/** The App's JWT: RS256, issued a minute ago, valid nine minutes. */
function appJwt(appId, privateKey, nowSeconds = Math.floor(Date.now() / 1000)) {
  const header = base64url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const payload = base64url(
    JSON.stringify({
      iat: nowSeconds - 60,
      exp: nowSeconds + 540,
      iss: String(appId),
    }),
  );
  const signature = crypto.sign(
    "RSA-SHA256",
    Buffer.from(header + "." + payload),
    privateKey,
  );
  return header + "." + payload + "." + base64url(signature);
}

const UNTRUSTED_EVENTS = new Set([
  "pull_request",
  "pull_request_target",
  "merge_group",
]);
const LEVELS = new Set(["read", "write"]);
const STATE_TOKEN = "scoped_token";
const STATE_API = "scoped_token_api";

function input(name, env = process.env) {
  // The runner exports `INPUT_<NAME>` with the name upper-cased and spaces
  // replaced; hyphens are kept.
  return (env["INPUT_" + name.replace(/ /g, "_").toUpperCase()] || "").trim();
}

/** Repository names from a whitespace- or comma-separated list. */
function parseRepositories(text, owner) {
  const names = [];
  for (const raw of text.split(/[\s,]+/).filter(Boolean)) {
    let name = raw;
    const slash = raw.indexOf("/");
    if (slash >= 0) {
      if (raw.slice(0, slash).toLowerCase() !== owner.toLowerCase())
        throw new Error(
          `repositories: '${raw}' is not under the owner '${owner}' this token is minted for`,
        );
      name = raw.slice(slash + 1);
    }
    if (!/^[A-Za-z0-9._-]+$/.test(name) || name === "." || name === "..")
      throw new Error(`repositories: '${raw}' is not a repository name`);
    if (!names.includes(name)) names.push(name);
  }
  if (names.length === 0)
    throw new Error(
      "repositories is required: name every repository the step reads (a token for all of the owner's repositories is refused)",
    );
  return names;
}

/** The permission map to request, from the action's inputs. */
function parsePermissions(contents, extra, eventName) {
  const permissions = {};
  const level = contents || "read";
  if (!LEVELS.has(level))
    throw new Error(
      `contents-permission must be read or write (got '${contents}')`,
    );
  permissions.contents = level;
  for (const item of (extra || "").split(/[\s,]+/).filter(Boolean)) {
    const m = /^([a-z][a-z0-9_-]*):(read|write)$/.exec(item);
    if (!m)
      throw new Error(
        `permissions: '${item}' is not a name:level pair (level read or write)`,
      );
    const name = m[1].replace(/-/g, "_");
    if (name === "contents")
      throw new Error(
        "permissions: set contents through contents-permission, not permissions",
      );
    permissions[name] = m[2];
  }
  if (UNTRUSTED_EVENTS.has(eventName)) {
    const writes = Object.entries(permissions)
      .filter(([, v]) => v !== "read")
      .map(([k, v]) => `${k}:${v}`);
    if (writes.length)
      throw new Error(
        `a ${eventName} run may not mint a token with ${writes.join(", ")}: it runs code the change under review controls`,
      );
  }
  return permissions;
}

const RANK = { read: 1, write: 2, admin: 3 };

/** What the minted token carries beyond the request, as strings. */
function excessGrant(requested, repositories, minted) {
  const problems = [];
  const granted = (minted && minted.permissions) || {};
  for (const [name, level] of Object.entries(granted)) {
    // GitHub adds metadata:read to every installation token.
    if (name === "metadata" && level === "read") continue;
    const want = requested[name];
    if (!want || (RANK[level] || 9) > RANK[want])
      problems.push(`permission ${name}:${level}`);
  }
  if (!minted || minted.repository_selection !== "selected")
    problems.push(
      `repository selection '${minted && minted.repository_selection}'`,
    );
  const wanted = new Set(repositories.map((r) => r.toLowerCase()));
  for (const repo of (minted && minted.repositories) || []) {
    if (!wanted.has(String(repo.name).toLowerCase()))
      problems.push(`repository ${repo.name}`);
  }
  return problems;
}

async function request(method, url, bearer, body) {
  const response = await fetch(url, {
    method,
    headers: {
      accept: "application/vnd.github+json",
      authorization: "Bearer " + bearer,
      "user-agent": "metacraft-labs-refresh-build-auth",
      "x-github-api-version": "2022-11-28",
      ...(body ? { "content-type": "application/json" } : {}),
    },
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(60 * 1000),
  });
  let json = null;
  try {
    json = await response.json();
  } catch {
    json = null;
  }
  return { status: response.status, json };
}

function apiBase(env = process.env) {
  return (env.GITHUB_API_URL || "https://api.github.com").replace(/\/+$/, "");
}

/** Mint a token for `repositories` with exactly `permissions`. */
async function mintScopedToken({
  api,
  appId,
  privateKey,
  owner,
  repositories,
  permissions,
}) {
  const jwt = appJwt(appId, privateKey);
  let installation = await request(
    "GET",
    `${api}/orgs/${encodeURIComponent(owner)}/installation`,
    jwt,
  );
  if (installation.status === 404)
    installation = await request(
      "GET",
      `${api}/users/${encodeURIComponent(owner)}/installation`,
      jwt,
    );
  if (
    installation.status !== 200 ||
    !installation.json ||
    !Number.isInteger(installation.json.id)
  )
    throw new Error(
      `looking up the App installation for ${owner} answered HTTP ${installation.status}`,
    );
  const minted = await request(
    "POST",
    `${api}/app/installations/${installation.json.id}/access_tokens`,
    jwt,
    { repositories, permissions },
  );
  const token = minted.json && minted.json.token;
  if (minted.status !== 201 || typeof token !== "string" || !token)
    throw new Error(
      `minting an installation token answered HTTP ${minted.status}`,
    );
  return { token, minted: minted.json };
}

/** Revoke `token`; true when GitHub confirms it (204) or it is already gone (401). */
async function revokeToken(api, token) {
  let last = "";
  for (let attempt = 1; attempt <= 3; attempt++) {
    try {
      const r = await request("DELETE", `${api}/installation/token`, token);
      if (r.status === 204 || r.status === 401) return true;
      last = `HTTP ${r.status}`;
    } catch (error) {
      last = error.message;
    }
    if (attempt < 3) await new Promise((ok) => setTimeout(ok, 2000 * attempt));
  }
  throw new Error(`revoking the installation token failed: ${last}`);
}

function escapeCommand(value) {
  return value
    .replaceAll("%", "%25")
    .replaceAll("\r", "%0D")
    .replaceAll("\n", "%0A");
}

function mask(value) {
  if (value) process.stdout.write("::add-mask::" + escapeCommand(value) + "\n");
}

function appendFileCommand(file, name, value) {
  const delimiter = "ghadelimiter_" + crypto.randomUUID();
  fs.appendFileSync(
    file,
    `${name}<<${delimiter}\n${value}\n${delimiter}\n`,
    "utf8",
  );
}

/** The Nix access-tokens map Nix would use, with GitHub's entries replaced. */
function nixAccessTokens(env, token, owner) {
  const result = spawnSync(
    "nix",
    ["--extra-experimental-features", "nix-command", "show-config", "--json"],
    { encoding: "utf8", env, maxBuffer: 16 * 1024 * 1024 },
  );
  if (result.error && result.error.code === "ENOENT") return null;
  // Never forward Nix's output: inherited configuration can hold credentials.
  if (result.error || result.status !== 0)
    throw new Error("Cannot read effective Nix authentication settings");
  let tokens;
  try {
    tokens = JSON.parse(result.stdout)["access-tokens"].value;
    if (!tokens || Array.isArray(tokens) || typeof tokens !== "object")
      throw new Error();
  } catch {
    throw new Error("Cannot decode effective Nix authentication settings");
  }
  for (const value of Object.values(tokens)) mask(String(value));
  const out = {};
  for (const [host, value] of Object.entries(tokens))
    if (host !== "github.com" && !host.startsWith("github.com/"))
      out[host] = value;
  out["github.com"] = token;
  out["github.com/" + owner] = token;
  return out;
}

const GIT_HELPER =
  '!f() { test "$1" = get || exit 0; echo username=x-access-token; echo "password=$MCL_STEP_GITHUB_TOKEN"; }; f';

/**
 * The environment for the one command that receives the token. Nothing here
 * is written to a file: it lives in the child process's environment and
 * ends with it.
 */
function stepEnvironment(base, token, owner) {
  const env = { ...base };
  // The command is an ordinary build step: it gets none of the action's own
  // inputs (the App key among them), none of the runtime credentials the
  // runner hands only to actions, and not the action's state file.
  for (const k of Object.keys(env))
    if (k.startsWith("INPUT_") || k.startsWith("STATE_")) delete env[k];
  for (const k of [
    "GITHUB_STATE",
    "ACTIONS_RUNTIME_TOKEN",
    "ACTIONS_RUNTIME_URL",
    "ACTIONS_RESULTS_URL",
    "ACTIONS_CACHE_URL",
  ])
    delete env[k];
  env.GH_TOKEN = token;
  env.MCL_STEP_GITHUB_TOKEN = token;
  // Git: earlier GIT_CONFIG_* entries and every config file come first; an
  // empty `credential.helper` clears every helper collected before it, so
  // the job's own (possibly expired) credential is not offered beside this one.
  let n = Number.parseInt(env.GIT_CONFIG_COUNT || "0", 10);
  if (!Number.isInteger(n) || n < 0) n = 0;
  const pairs = [
    ["credential.helper", ""],
    ["credential.https://github.com.helper", GIT_HELPER],
    ["credential.https://github.com.username", "x-access-token"],
  ];
  for (const [key, value] of pairs) {
    env[`GIT_CONFIG_KEY_${n}`] = key;
    env[`GIT_CONFIG_VALUE_${n}`] = value;
    n++;
  }
  env.GIT_CONFIG_COUNT = String(n);
  // Nix: a later `access-tokens` assignment replaces the whole map, so carry
  // every other host's entry over and append the line last.
  const tokens = nixAccessTokens(env, token, owner);
  if (tokens) {
    const line =
      "access-tokens = " +
      Object.keys(tokens)
        .sort()
        .map((host) => host + "=" + tokens[host])
        .join(" ");
    const config = (env.NIX_CONFIG || "").replace(/\n+$/, "");
    env.NIX_CONFIG = (config ? config + "\n" : "") + line + "\n";
  }
  return env;
}

function runCommand(command, env, cwd) {
  return new Promise((resolve) => {
    const child = spawn(
      "bash",
      ["--noprofile", "--norc", "-eo", "pipefail", "-c", command],
      { env, cwd: cwd || undefined, stdio: "inherit" },
    );
    child.on("error", (error) => {
      console.log(`::error::refresh-build-auth: ${error.message}`);
      resolve(1);
    });
    child.on("exit", (code, signal) => resolve(signal ? 1 : code));
  });
}

async function main(env = process.env) {
  const owner = input("owner", env) || "metacraft-labs";
  const repositories = parseRepositories(input("repositories", env), owner);
  const permissions = parsePermissions(
    input("contents-permission", env),
    input("permissions", env),
    env.GITHUB_EVENT_NAME || "",
  );
  const command = env["INPUT_RUN"] || "";
  const api = apiBase(env);
  const { token, minted } = await mintScopedToken({
    api,
    appId: input("app-id", env),
    privateKey: env["INPUT_PRIVATE-KEY"] || "",
    owner,
    repositories,
    permissions,
  });
  mask(token);
  const excess = excessGrant(permissions, repositories, minted);
  if (excess.length) {
    await revokeToken(api, token);
    throw new Error(
      `the minted token carries more than requested (${excess.join(", ")}); it has been revoked`,
    );
  }
  console.log(
    `Minted a token for ${repositories.map((r) => owner + "/" + r).join(", ")} with ` +
      Object.entries(permissions)
        .map(([k, v]) => `${k}:${v}`)
        .join(", "),
  );
  if (!command.trim()) {
    // Output mode: the token goes to the step output only, and the post step
    // revokes it at the end of the job.
    appendFileCommand(env.GITHUB_STATE, STATE_TOKEN, token);
    appendFileCommand(env.GITHUB_STATE, STATE_API, api);
    appendFileCommand(env.GITHUB_OUTPUT, "token", token);
    return 0;
  }
  let code = 1;
  try {
    const stepEnv = stepEnvironment(env, token, owner);
    code = await runCommand(
      command,
      stepEnv,
      input("working-directory", env) || undefined,
    );
  } finally {
    await revokeToken(api, token);
    console.log("Revoked the step's installation token");
  }
  return code;
}

async function post(env = process.env) {
  const token = env["STATE_" + STATE_TOKEN] || "";
  if (!token) {
    console.log("No token was handed out; nothing to revoke");
    return 0;
  }
  await revokeToken(env["STATE_" + STATE_API] || apiBase(env), token);
  console.log("Revoked the installation token at the end of the job");
  return 0;
}

module.exports = {
  appJwt,
  apiBase,
  request,
  mask,
  input,
  parseRepositories,
  parsePermissions,
  excessGrant,
  mintScopedToken,
  revokeToken,
  stepEnvironment,
  GIT_HELPER,
  main,
  post,
};

/** Entry point for main.cjs and post.cjs. */
function run(which) {
  which().then(
    (code) => process.exit(code),
    (error) => {
      console.log(`::error::refresh-build-auth: ${error.message}`);
      process.exit(1);
    },
  );
}

module.exports.run = run;
