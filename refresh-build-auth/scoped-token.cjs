// scoped-token.cjs -- refresh-build-auth's two node steps: mint an App
// installation token that carries only the permissions and repositories a
// step asks for, and revoke it. The command between them runs in a step of
// its own (run-step.sh), with the token and nothing else of the action's.
//
// WHY THREE STEPS
// ---------------
// A process's environment, as the kernel recorded it at exec, stays readable
// by every process of the same user for as long as it lives:
// /proc/<pid>/environ needs only PTRACE_MODE_READ, which Yama's default scope
// does not restrict, and `ps -E` shows it on macOS. Deleting a variable from
// a child's environment does not delete it from the parent's. So the App
// private key may not be in the environment of any process that is an
// ancestor of the command, or alive beside it, while the command runs. The
// runner hands the key to the mint step only (that step's `env:`), the mint
// step starts no process and has exited before the command's step starts,
// and the command's step receives the minted token alone. The revoke step
// needs only the token.
//
// Before the mint step, one more step decides without the key whether this
// run may have a token at all (laterMintDenied below). If not, the key enters
// no step.
//
// WHAT IT NEVER DOES
// ------------------
// The token is never written where a later step can read it: not to
// GITHUB_ENV, not to a netrc, not to a Git config file, not to nix.conf,
// and not to any file in the workspace, HOME or RUNNER_TEMP. A later step of
// the same job runs the repository's own build code, which is not trusted
// with a credential minted for a different step. The mint step's output is a
// composite action's step output: the runner masks it and only this action's
// own later steps can read it.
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

const crypto = require("node:crypto");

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

// Events whose payload names no pull request, and whose runs start from a
// commit of the repository itself. What a workflow then checks out (a commit
// named in its inputs or its dispatch payload, or one another merge tool
// pushed here) no payload shows: that is for the workflow to refuse.
const OWN_HEAD_EVENTS = new Set([
  "push",
  "release",
  "repository_dispatch",
  "schedule",
  "workflow_dispatch",
]);

/**
 * The run's event, in lower case: the runner compares text without regard to
 * case in the conditions that state these rules, so the modules do too.
 */
function eventName(env) {
  return (env.MCL_EVENT_NAME || "").trim().toLowerCase();
}

/**
 * Why no token may be minted in this run, or "". A job may run code of the
 * head it builds, so the App key enters a step only when the run's own payload shows that head to be in this repository.
 * What cannot be shown is refused. The MCL_* facts come from the run's
 * context, in the step's own `env:`.
 *
 * The `if:` of each step that gets the key states the same rule, for the
 * runner to evaluate: a file a job can write to does not decide it alone.
 */
function laterMintDenied(env) {
  const event = eventName(env);
  if (
    event === "merge_group" ||
    // Compared as the runner compares it: without regard to case.
    (env.MCL_REF || "")
      .toLowerCase()
      .startsWith("refs/heads/gh-readonly-queue/")
  )
    return "a merge queue run does not name the repositories its pull requests come from";
  if (env.MCL_PULL_REQUEST !== "true") {
    if (OWN_HEAD_EVENTS.has(event)) return "";
    return event.startsWith("pull_request")
      ? "the event's payload names no pull request"
      : "a run of this event does not show which repository its head is in";
  }
  const repository = (env.MCL_REPOSITORY || "").trim().toLowerCase();
  // Empty when the fork has been deleted.
  const head = (env.MCL_PULL_REQUEST_HEAD_REPOSITORY || "")
    .trim()
    .toLowerCase();
  return head && repository && head === repository
    ? ""
    : "the pull request's head is not in this repository";
}

/**
 * The step before the mint, without the key, for a call that names
 * `repositories`: sets `mint=true`, or fails when this run may have no token.
 */
function mayMint(core, env = process.env) {
  const denied = laterMintDenied(env);
  if (denied)
    throw new Error(`refresh-build-auth mints no token in this run: ${denied}`);
  core.setOutput("mint", "true");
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
  if (UNTRUSTED_EVENTS.has(eventName.toLowerCase())) {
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

/** The step's inputs, from the `MCL_*` variables action.yml's mint step sets. */
function stepInputs(env) {
  const owner = (env.MCL_OWNER || "").trim() || "metacraft-labs";
  return {
    owner,
    appId: (env.MCL_APP_ID || "").trim(),
    privateKey: env.MCL_APP_PRIVATE_KEY || "",
    repositories: parseRepositories(env.MCL_REPOSITORIES || "", owner),
    permissions: parsePermissions(
      (env.MCL_CONTENTS_PERMISSION || "").trim(),
      env.MCL_PERMISSIONS || "",
      env.GITHUB_EVENT_NAME || "",
    ),
  };
}

/**
 * The mint step (actions/github-script, `core` its toolkit). It mints, checks
 * the grant, and hands the token to this action's later steps as the step
 * output `token`, with `minted=true` for the revoke step. It starts no
 * process: the key is in this step's environment, and nothing may inherit it.
 */
async function mintStep(core, env = process.env) {
  const { owner, appId, privateKey, repositories, permissions } =
    stepInputs(env);
  if (!appId || !privateKey)
    throw new Error("app-id and private-key are required");
  const denied = laterMintDenied(env);
  if (denied)
    throw new Error(`refresh-build-auth mints no token in this run: ${denied}`);
  const api = apiBase(env);
  const { token, minted } = await mintScopedToken({
    api,
    appId,
    privateKey,
    owner,
    repositories,
    permissions,
  });
  core.setSecret(token);
  const excess = excessGrant(permissions, repositories, minted);
  if (excess.length) {
    await revokeToken(api, token);
    throw new Error(
      `the minted token carries more than requested (${excess.join(", ")}); it has been revoked`,
    );
  }
  core.setOutput("token", token);
  core.setOutput("minted", "true");
  console.log(
    `Minted a token for ${repositories.map((r) => owner + "/" + r).join(", ")} with ` +
      Object.entries(permissions)
        .map(([k, v]) => `${k}:${v}`)
        .join(", "),
  );
}

/** The revoke step, `if: always()`: revoke the token the mint step handed out. */
async function revokeStep(core, env = process.env) {
  const token = env.MCL_STEP_TOKEN || "";
  if (env.MCL_MINTED !== "true" || !token) {
    console.log("No token was minted; nothing to revoke");
    return;
  }
  core.setSecret(token);
  await revokeToken(apiBase(env), token);
  console.log("Revoked the step's installation token");
}

module.exports = {
  appJwt,
  apiBase,
  request,
  parseRepositories,
  parsePermissions,
  excessGrant,
  mintScopedToken,
  revokeToken,
  eventName,
  laterMintDenied,
  mayMint,
  mintStep,
  revokeStep,
};
