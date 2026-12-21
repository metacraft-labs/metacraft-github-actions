// action-token.cjs -- the GitHub token setup-dev-env's own steps use (its
// sibling clones, the repro CLI install, sibling provisioning), and only
// those steps.
//
// `acquire(core)` runs in the action's first steps:
//
//   * With `app-id` and `app-private-key`, it mints an installation token
//     limited to `repositories` (under the first `token-owner`) and to
//     `contents: read`, checks that GitHub granted no more, and marks it for
//     revocation.
//   * With only `gh-token`, it asks GitHub which repositories that token can
//     read (GET /installation/repositories) and refuses it when that is any
//     repository outside `repositories`, when GitHub's answer does not show
//     it read-only in every one of them (`permissions.push` false, no
//     maintain or admin), or when it is not an installation token GitHub can
//     answer for. A personal access token is refused, and named
//     write-capable when its X-OAuth-Scopes include a scope that writes. The caller minted it, so the caller
//     revokes it (actions/create-github-app-token does, at the end of the
//     job).
//   * With neither, there is no token and the action's fetches are anonymous.
//   * COMPATIBILITY MODE, until 2027-02-01: with `app-id` and
//     `app-private-key` but no `repositories`, the way callers passed them
//     before `repositories` existed, it derives the repositories from the
//     consumer's checkout (`compatRepositories`), mints a token limited to
//     them with exactly `contents: read` and `metadata: read`, checks the
//     grant, and sets the output `compat=true`. action.yml then hands that
//     read-only token to the job's later steps and revokes it when the job
//     ends. Every use prints a `setup-dev-env-compat` warning naming the
//     caller. It is refused, with no anonymous fallback: on or after
//     2027-02-01 (UTC); for a pull request from a fork; for a pull request
//     event of a public repository; without the App key (gh-token alone,
//     or app-id whose secret is missing); and when no repository can be
//     derived. The date is read from `clock`, a parameter that action.yml
//     never passes: no input or environment variable moves it.
//
// The token is this step's output only. The action passes it by `env:` or
// `with:` to the steps of its own that fetch; a composite action's step
// outputs are not visible to the caller's steps. It is never written to
// GITHUB_ENV, a netrc, nix.conf, a Git configuration or a token file.
//
// `revoke(core)` runs as the action's last step, `if: always()`, and revokes
// a token `acquire` minted.
//
// Contract suite: ./action-token-test.cjs.
"use strict";

const fs = require("node:fs");
const path = require("node:path");
const scoped = require("../refresh-build-auth/scoped-token.cjs");

// Compatibility mode ends at this instant (2027-02-01T00:00:00Z).
const COMPAT_END = Date.UTC(2027, 1, 1);
const COMPAT_END_TEXT = "2027-02-01";
// The only permissions a compatibility token is asked for or may carry.
const COMPAT_PERMISSIONS = Object.freeze({
  contents: "read",
  metadata: "read",
});
// GitHub caps an installation token's repository list.
const MAX_REPOSITORIES = 500;
// Events whose code comes from a pull request's head.
const PULL_REQUEST_EVENTS = new Set([
  "pull_request",
  "pull_request_target",
  "pull_request_review",
  "pull_request_review_comment",
]);

/** The production clock. Tests pass their own `clock` to `acquire`. */
function systemClock() {
  return new Date();
}

/** `owner/name` (lower-cased) for each entry, under `owners[0]` by default. */
function qualifiedRepositories(text, owners) {
  const out = [];
  const allowed = new Set(owners.map((o) => o.toLowerCase()));
  for (const raw of (text || "").split(/[\s,]+/).filter(Boolean)) {
    const slash = raw.indexOf("/");
    const owner = slash >= 0 ? raw.slice(0, slash) : owners[0];
    const name = slash >= 0 ? raw.slice(slash + 1) : raw;
    if (!allowed.has(owner.toLowerCase()))
      throw new Error(
        `repositories: '${raw}' is not under token-owner (${owners.join(" ")})`,
      );
    if (!/^[A-Za-z0-9._-]+$/.test(name) || name === "." || name === "..")
      throw new Error(`repositories: '${raw}' is not a repository name`);
    const full = `${owner}/${name}`.toLowerCase();
    if (!out.includes(full)) out.push(full);
  }
  return out;
}

// What a personal access token's scopes let it do. Only these are read-only;
// any other scope (`repo`, `public_repo`, `workflow`, `write:*`, `admin:*`,
// ...) can write. A classic token that reads private repositories needs
// `repo`, which also writes.
const READ_ONLY_SCOPES = new Set([
  "read:org",
  "read:user",
  "user:email",
  "read:packages",
  "read:discussion",
  "read:public_key",
  "read:repo_hook",
  "read:gpg_key",
  "read:ssh_signing_key",
  "read:project",
  "read:audit_log",
  "read:enterprise",
]);

/** GET `url` with `token`; the status and the X-OAuth-Scopes header. */
async function scopesOf(api, token) {
  const response = await fetch(`${api}/rate_limit`, {
    headers: {
      accept: "application/vnd.github+json",
      authorization: "Bearer " + token,
      "user-agent": "metacraft-labs-setup-dev-env",
      "x-github-api-version": "2022-11-28",
    },
    signal: AbortSignal.timeout(60 * 1000),
  });
  return {
    status: response.status,
    scopes: response.headers.get("x-oauth-scopes"),
  };
}

/**
 * Why `gh-token` is not an installation token this action accepts, once
 * GET /installation/repositories refused it. A token GitHub answers with
 * X-OAuth-Scopes is a personal (or OAuth) token: named write-capable when a
 * scope can write. Every case is a refusal; only the reason differs.
 */
async function notAnInstallationToken(api, token, status) {
  let probe = { status: 0, scopes: null };
  try {
    probe = await scopesOf(api, token);
  } catch {
    // The refusal below stands on its own.
  }
  if (probe.status === 200 && probe.scopes !== null) {
    const scopes = probe.scopes
      .split(",")
      .map((x) => x.trim())
      .filter(Boolean);
    const writing = scopes.filter((x) => !READ_ONLY_SCOPES.has(x));
    return writing.length
      ? `gh-token is a personal access token whose scopes can write (${writing.join(", ")}); a write-capable gh-token is refused`
      : "gh-token is a personal access token; only an installation token is accepted";
  }
  return (
    `gh-token: GET /installation/repositories answered HTTP ${status}; ` +
    "only an installation token limited to `repositories` is accepted " +
    "(mint it with `repositories:`, or pass app-id and app-private-key)"
  );
}

/**
 * Every repository `token` can read, as lower-cased `owner/name`, with what
 * GitHub says the token may do there (`permissions`: pull, push, ...).
 */
async function readableRepositories(api, token) {
  const repos = [];
  for (let page = 1; page <= 50; page++) {
    const r = await scoped.request(
      "GET",
      `${api}/installation/repositories?per_page=100&page=${page}`,
      token,
    );
    if (r.status !== 200 || !r.json || !Array.isArray(r.json.repositories))
      throw new Error(await notAnInstallationToken(api, token, r.status));
    for (const repo of r.json.repositories)
      repos.push({
        name: String(repo.full_name).toLowerCase(),
        permissions: repo.permissions,
      });
    const total = Number(r.json.total_count);
    if (r.json.repositories.length === 0 || repos.length >= total) break;
  }
  return repos;
}

/** The repositories in which GitHub says `token` may write, or cannot say. */
function writableRepositories(repos) {
  return repos
    .filter(
      ({ permissions: p }) =>
        !p ||
        typeof p !== "object" ||
        p.push !== false ||
        p.maintain === true ||
        p.admin === true,
    )
    .map((r) => r.name);
}

/** Repository names under `owner` that `text` names as github.com URLs. */
function githubUrlNames(text, owner) {
  const names = [];
  const re =
    /github\.com[/:]([A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)\/([A-Za-z0-9._-]+?)(?:\.git)?(?=$|[/?#"'\s,}\]])/gm;
  for (const m of String(text).matchAll(re))
    if (m[1].toLowerCase() === owner.toLowerCase()) names.push(m[2]);
  return names;
}

/** Repository names under `owner` in a flake.lock's nodes. */
function flakeLockNames(text, owner) {
  let lock;
  try {
    lock = JSON.parse(text);
  } catch {
    throw new Error("flake.lock is not JSON");
  }
  const names = [];
  for (const node of Object.values((lock && lock.nodes) || {})) {
    for (const spec of [node && node.locked, node && node.original]) {
      if (!spec || typeof spec !== "object") continue;
      if (
        spec.type === "github" &&
        String(spec.owner || "").toLowerCase() === owner.toLowerCase() &&
        spec.repo
      )
        names.push(String(spec.repo));
      if (typeof spec.url === "string")
        names.push(...githubUrlNames(spec.url, owner));
    }
  }
  return names;
}

/** Names from a sibling list (`.github/sibling-repos` or `siblings:`). */
function siblingListNames(text, owner) {
  const names = [];
  for (const line of String(text).split("\n")) {
    for (const raw of line
      .replace(/#.*/, "")
      .split(/[\s,]+/)
      .filter(Boolean)) {
      const entry = raw.split("=")[0];
      const slash = entry.indexOf("/");
      if (slash < 0) names.push(entry);
      else if (entry.slice(0, slash).toLowerCase() === owner.toLowerCase())
        names.push(entry.slice(slash + 1));
    }
  }
  return names;
}

/**
 * The repositories a compatibility-mode job reads, derived from its checkout
 * the way the callers' migration lists were drafted: the repositories under
 * `owner` that the consumer's flake.lock and repro.lock name, and the
 * siblings it declares (`.github/sibling-repos`, or the `siblings` input).
 * Sorted, lower-cased, without duplicates. Never "all repositories": an
 * empty result is refused by the caller.
 */
function compatRepositories({ consumer, siblings, owner }) {
  const found = new Set();
  const read = (name) => {
    const file = path.join(consumer, name);
    return fs.existsSync(file) ? fs.readFileSync(file, "utf8") : null;
  };
  const flake = read("flake.lock");
  if (flake !== null)
    for (const n of flakeLockNames(flake, owner)) found.add(n);
  const repro = read("repro.lock");
  if (repro !== null)
    for (const n of githubUrlNames(repro, owner)) found.add(n);
  const list = (siblings || "").trim()
    ? siblings
    : read(".github/sibling-repos");
  if (list) for (const n of siblingListNames(list, owner)) found.add(n);
  const out = [];
  for (const n of found) {
    const name = n.toLowerCase();
    if (!/^[a-z0-9._-]+$/.test(name) || name === "." || name === "..") continue;
    if (!out.includes(name)) out.push(name);
  }
  return out.sort();
}

/** Escape a workflow command's message. */
function commandData(value) {
  return String(value)
    .replaceAll("%", "%25")
    .replaceAll("\r", "%0D")
    .replaceAll("\n", "%0A");
}

/**
 * The warning every compatibility-mode use prints. One line, in a fixed
 * shape, so that the callers still to migrate can be listed from run logs:
 *
 *   setup-dev-env-compat repository=<owner/repo> workflow=<workflow ref>
 *     job=<job id> step=<step> run=<run URL> ends=2027-02-01: ...
 */
function compatWarning(env, repositories) {
  const field = (v) => String(v || "-").replace(/\s+/g, "_");
  const run =
    env.GITHUB_SERVER_URL && env.GITHUB_REPOSITORY && env.GITHUB_RUN_ID
      ? `${env.GITHUB_SERVER_URL}/${env.GITHUB_REPOSITORY}/actions/runs/${env.GITHUB_RUN_ID}/attempts/${env.GITHUB_RUN_ATTEMPT || "1"}`
      : "";
  const where = [
    `repository=${field(env.GITHUB_REPOSITORY)}`,
    `workflow=${field(env.GITHUB_WORKFLOW_REF || env.GITHUB_WORKFLOW)}`,
    `job=${field(env.GITHUB_JOB)}`,
    `step=${field(env.GITHUB_ACTION)}`,
    `run=${field(run)}`,
    `ends=${COMPAT_END_TEXT}`,
  ].join(" ");
  return (
    "::warning title=setup-dev-env compatibility mode::" +
    commandData(
      `setup-dev-env-compat ${where}: deprecated: pass repositories:; compatibility ends ${COMPAT_END_TEXT}. ` +
        `This job's later steps get a contents:read token for ${repositories.length} ` +
        `repositor${repositories.length === 1 ? "y" : "ies"} derived from its checkout ` +
        `(${repositories.join(", ")}). Name them in repositories: and run each later ` +
        'step that fetches private repositories inside refresh-build-auth (setup-dev-env README, "Compatibility mode").',
    )
  );
}

/** Why compatibility mode is refused for this run, or "" when it is not. */
function compatRefusal(env, now) {
  if (!(now instanceof Date) || Number.isNaN(now.getTime()))
    return "the clock gave no time";
  if (now.getTime() >= COMPAT_END)
    return `compatibility mode ended on ${COMPAT_END_TEXT}`;
  const event = (env.MCL_EVENT_NAME || "").trim();
  const repository = (env.MCL_REPOSITORY || "").trim().toLowerCase();
  if (env.MCL_PULL_REQUEST === "true") {
    const head = (env.MCL_PULL_REQUEST_HEAD_REPOSITORY || "")
      .trim()
      .toLowerCase();
    if (!head || !repository || head !== repository)
      return `the pull request comes from ${head || "a deleted fork"}, not ${repository || "this repository"}`;
  }
  if (PULL_REQUEST_EVENTS.has(event)) {
    const visibility = (env.MCL_REPOSITORY_VISIBILITY || "")
      .trim()
      .toLowerCase();
    const isPrivate =
      env.MCL_REPOSITORY_PRIVATE === "true" ||
      visibility === "private" ||
      visibility === "internal";
    if (!isPrivate)
      return `a ${event} run of a public repository gets no compatibility token`;
  }
  return "";
}

/** Compatibility mode: see the header. `core` is github-script's. */
async function acquireCompat(core, env, owners, clock) {
  const appId = (env.APP_ID || "").trim();
  const key = env.APP_PRIVATE_KEY || "";
  const migrate =
    'pass repositories: naming every repository this job reads (setup-dev-env README, "Compatibility mode")';
  const refusal = compatRefusal(env, clock());
  if (refusal)
    throw new Error(
      `setup-dev-env compatibility mode (no repositories:) is refused: ${refusal}; ${migrate}`,
    );
  if (!appId || !key)
    throw new Error(
      "setup-dev-env compatibility mode (no repositories:) needs app-id and app-private-key, and " +
        (appId || key
          ? "one of them is empty (a secret this run cannot read)"
          : "only gh-token was given") +
        `; nothing is fetched anonymously in its place; ${migrate}`,
    );
  const owner = owners[0];
  const consumer = path.resolve(
    env.GITHUB_WORKSPACE || ".",
    env.MCL_CONSUMER_ROOT || ".",
  );
  const repositories = compatRepositories({
    consumer,
    siblings: env.SIBLINGS_INPUT || "",
    owner,
  });
  if (repositories.length === 0)
    throw new Error(
      `setup-dev-env compatibility mode found no ${owner} repository in ${consumer} ` +
        "(flake.lock, repro.lock, .github/sibling-repos, siblings:) and does not mint a token for every repository; " +
        migrate,
    );
  if (repositories.length > MAX_REPOSITORIES)
    throw new Error(
      `setup-dev-env compatibility mode derived ${repositories.length} repositories, over GitHub's ${MAX_REPOSITORIES}; ${migrate}`,
    );
  const permissions = { ...COMPAT_PERMISSIONS };
  const api = scoped.apiBase(env);
  const { token, minted } = await scoped.mintScopedToken({
    api,
    appId,
    privateKey: key,
    owner,
    repositories,
    permissions,
  });
  core.setSecret(token);
  const excess = scoped.excessGrant(permissions, repositories, minted);
  // Independent of the request: a compatibility token reads, and only the
  // repositories derived above.
  for (const [name, level] of Object.entries(
    (minted && minted.permissions) || {},
  ))
    if (!(name in COMPAT_PERMISSIONS) || level !== "read")
      excess.push(
        `permission ${name}:${level} (a compatibility token is read-only)`,
      );
  const granted = ((minted && minted.repositories) || []).map((r) =>
    String(r.name).toLowerCase(),
  );
  if (granted.length === 0) excess.push("no repository list in the grant");
  if (excess.length) {
    await scoped.revokeToken(api, token);
    throw new Error(
      `the minted token carries more than requested (${[...new Set(excess)].join(", ")}); it has been revoked`,
    );
  }
  core.setOutput("token", token);
  core.setOutput("minted", "true");
  core.setOutput("compat", "true");
  console.log(
    compatWarning(
      env,
      repositories.map((n) => `${owner}/${n}`),
    ),
  );
}

async function acquire(core, env = process.env, clock = systemClock) {
  const owners = (env.TOKEN_OWNERS || "metacraft-labs")
    .split(/\s+/)
    .filter(Boolean);
  const appId = (env.APP_ID || "").trim();
  const key = env.APP_PRIVATE_KEY || "";
  const given = (env.GH_TOKEN_INPUT || "").trim();
  const api = scoped.apiBase(env);
  core.setOutput("minted", "false");
  core.setOutput("compat", "false");
  if (!appId && !key && !given) {
    core.setOutput("token", "");
    console.log(
      "setup-dev-env: no gh-token and no app-id; this action's own fetches are anonymous",
    );
    return;
  }
  if (!(env.REPOSITORIES || "").split(/[\s,]+/).some(Boolean))
    return acquireCompat(core, env, owners, clock);
  if (Boolean(appId) !== Boolean(key))
    throw new Error(
      "app-id and app-private-key are given together or not at all",
    );
  const repositories = qualifiedRepositories(env.REPOSITORIES, owners);
  if (repositories.length === 0)
    throw new Error(
      "repositories is required with gh-token or app-id: name every repository this action reads (a token for all of an owner's repositories is refused)",
    );
  if (appId) {
    if (given)
      console.log(
        "setup-dev-env: app-id is given; gh-token is not used by this action",
      );
    const owner = owners[0];
    const names = repositories.map((full) => {
      const [o, n] = full.split("/");
      if (o !== owner.toLowerCase())
        throw new Error(
          `repositories: '${full}' is not under '${owner}', the owner a token minted from app-id is for`,
        );
      return n;
    });
    const permissions = { contents: "read" };
    const { token, minted } = await scoped.mintScopedToken({
      api,
      appId,
      privateKey: key,
      owner,
      repositories: names,
      permissions,
    });
    core.setSecret(token);
    const excess = scoped.excessGrant(permissions, names, minted);
    if (excess.length) {
      await scoped.revokeToken(api, token);
      throw new Error(
        `the minted token carries more than requested (${excess.join(", ")}); it has been revoked`,
      );
    }
    core.setOutput("token", token);
    core.setOutput("minted", "true");
    console.log(
      `setup-dev-env: minted a contents:read token for ${repositories.join(", ")}, for this action's own steps`,
    );
    return;
  }
  core.setSecret(given);
  const repos = await readableRepositories(api, given);
  const readable = repos.map((r) => r.name);
  const wanted = new Set(repositories);
  const extra = readable.filter((r) => !wanted.has(r));
  if (extra.length)
    throw new Error(
      `gh-token can read ${extra.length} repositor${extra.length === 1 ? "y" : "ies"} outside \`repositories\` ` +
        `(${extra.slice(0, 10).join(", ")}${extra.length > 10 ? ", ..." : ""}); mint it with \`repositories:\` for exactly what this action reads`,
    );
  // Read-only: GitHub's own answer for each repository must say the token
  // cannot push there (contents:write), maintain or administer it. An answer
  // without permissions is refused too: what cannot be shown read-only is
  // treated as able to write.
  const writable = writableRepositories(repos);
  if (writable.length)
    throw new Error(
      `gh-token can write, or GitHub does not say it cannot, in ${writable.slice(0, 10).join(", ")}` +
        `${writable.length > 10 ? ", ..." : ""}; a write-capable gh-token is refused: mint it with ` +
        "`permission-contents: read`, or pass app-id and app-private-key",
    );
  core.setOutput("token", given);
  console.log(
    `setup-dev-env: gh-token reads only ${readable.join(", ") || "no repository"}; used by this action's own steps`,
  );
}

async function revoke(core, env = process.env) {
  if (env.MINTED !== "true" || !env.TOKEN) {
    console.log(
      "setup-dev-env: no token minted by this action; nothing to revoke",
    );
    return;
  }
  await scoped.revokeToken(scoped.apiBase(env), env.TOKEN);
  console.log("setup-dev-env: revoked this action's token");
}

module.exports = {
  READ_ONLY_SCOPES,
  writableRepositories,
  COMPAT_END,
  COMPAT_PERMISSIONS,
  acquire,
  revoke,
  compatRepositories,
  compatRefusal,
  compatWarning,
  qualifiedRepositories,
  readableRepositories,
};
