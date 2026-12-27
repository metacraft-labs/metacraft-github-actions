// action-token.cjs -- the GitHub token setup-dev-env's own steps use (its
// sibling clones, the repro CLI install, sibling provisioning), and only
// those steps.
//
// `acquire(core)` runs in the action's first steps:
//
//   * With `app-id` and `app-private-key`, it mints an installation token
//     limited to `repositories` (under the first `token-owner`) and to
//     `contents: read`, checks that GitHub granted no more, and marks it for
//     revocation. It mints only in a run whose head is shown to be in this
//     repository (scoped-token.cjs, laterMintDenied), as every later mint
//     does; any other run goes on without a token, with a warning. The
//     runner checks the same before it hands the step the key.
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
//   * COMPATIBILITY MODE, until 2027-02-01: without `repositories`, the way
//     callers passed a token before `repositories` existed, the call keeps
//     working and prints a `setup-dev-env-compat` warning that names the
//     caller and the repositories to pass. Which repositories such a job reads
//     cannot be told from its checkout (its siblings' own locks name more), so
//     nothing is limited to a guess:
//       - with `app-id` and `app-private-key`, it mints a token with exactly
//         `contents: read` and `metadata: read` for the App's installation on
//         the first `token-owner`, checks the grant, and sets `compat=true`.
//         `gh-token` is then not used.
//       - with `gh-token` only, that token is used as given: nobody here can
//         narrow it. `compat=gh-token`; it is the caller's to revoke.
//       - with neither (`app-id` whose secret the run cannot read), in any run
//         for a pull request from another repository, and in runs of any
//         event not in ALLOWED_EVENTS, there is no token: this action adds
//         no credential to what the job had.
//     action.yml hands the token to the job's later steps (compat-token.cjs)
//     and revokes a minted one when the job ends. After a long CLI install
//     remint() replaces it once, in a run whose head is shown to be in this
//     repository; an hour after the last mint it is dead. The
//     date is read from `clock`, a parameter that action.yml never passes: no
//     input or environment variable moves it.
//     refresh-build-auth's compatibility mode calls `acquire` the same way.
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
// Repositories renamed since the locks that still name them were written. The
// old name keeps working for fetches; `repositories:` must use the new one.
const RENAMED = Object.freeze({
  "nixos-modules": "devops-modules",
  demovideoscript: "uxs",
});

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
 * The repositories a compatibility-mode caller should name in
 * `repositories:`, as far as its checkout tells: those under `owner` that
 * flake.lock and repro.lock name, and the siblings it declares
 * (`.github/sibling-repos`, or the `siblings` input). Sorted, lower-cased,
 * without duplicates, a renamed repository under its new name. For the
 * warning only: no token is limited to it.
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
  const names = [...found]
    .filter((n) => /^[A-Za-z0-9._-]+$/.test(n) && n !== "." && n !== "..")
    .map((n) => n.toLowerCase())
    .map((n) => (Object.hasOwn(RENAMED, n) ? RENAMED[n] : n));
  return [...new Set(names)].sort();
}

/** Escape a workflow command's message. */
function commandData(value) {
  return String(value)
    .replaceAll("%", "%25")
    .replaceAll("\r", "%0D")
    .replaceAll("\n", "%0A");
}

// What a compatibility-mode run got, for its warning.
const COMPAT_GOT = Object.freeze({
  minted:
    "This job's later steps get a contents:read token for every repository of the App's installation",
  given:
    "This job's later steps get gh-token as its caller minted it, with every permission and repository that gives it",
  fork: "No token is used: this pull request comes from another repository",
  event:
    "No token is used: compatibility mode gives none to a run of this event",
  payload:
    "No token is used: this is a pull request event, but its payload names no pull request to check",
  none: "No token is used: app-id came without its key, and there is no gh-token",
  later:
    "No new token is minted: this run does not show that its head is in this repository (a merge queue run never does)",
});
const COMPAT_GOT_NONE = new Set(["fork", "event", "payload", "none", "later"]);

/**
 * The warning every compatibility-mode use prints. One line, in a fixed
 * shape, so that the callers still to migrate can be listed from run logs:
 *
 *   setup-dev-env-compat repository=<owner/repo> workflow=<workflow ref>
 *     job=<job id> step=<step> run=<run URL> ends=2027-02-01: ...
 *
 * `refresh-build-auth-compat` when that action is the caller.
 */
function compatWarning(env, repositories, got) {
  const field = (v) => String(v || "-").replace(/\s+/g, "_");
  const run =
    env.GITHUB_SERVER_URL && env.GITHUB_REPOSITORY && env.GITHUB_RUN_ID
      ? `${env.GITHUB_SERVER_URL}/${env.GITHUB_REPOSITORY}/actions/runs/${env.GITHUB_RUN_ID}/attempts/${env.GITHUB_RUN_ATTEMPT || "1"}`
      : "";
  const refresh = env.MCL_COMPAT_ACTION === "refresh-build-auth";
  const action = refresh ? "refresh-build-auth" : "setup-dev-env";
  const where = [
    `repository=${field(env.GITHUB_REPOSITORY)}`,
    `workflow=${field(env.GITHUB_WORKFLOW_REF || env.GITHUB_WORKFLOW)}`,
    `job=${field(env.GITHUB_JOB)}`,
    `step=${field(env.GITHUB_ACTION)}`,
    `run=${field(run)}`,
    `ends=${COMPAT_END_TEXT}`,
  ].join(" ");
  const rest = !COMPAT_GOT_NONE.has(got)
    ? ""
    : refresh || got === "later"
      ? ". Later steps have only the credential an earlier step gave them"
      : ". This action adds no credential: its fetches and the later steps have only the one an earlier step gave them";
  const once = got === "minted" && scoped.laterMintDenied(env);
  const last = once
    ? `. No second one is minted in this run (${once}): fetch everything within an hour`
    : "";
  const names = repositories.length
    ? `The checkout names: ${repositories.join(", ")}`
    : "The checkout names none";
  return (
    `::warning title=${action} compatibility mode::` +
    commandData(
      `${action}-compat ${where}: deprecated: pass ${refresh ? "run: and " : ""}repositories:; compatibility ends ${COMPAT_END_TEXT}. ` +
        `${COMPAT_GOT[got]}${rest}${last}. Next step for this repository: ` +
        (refresh
          ? "put the command that needs the token in run:, and the repositories it reads in repositories:. "
          : "name the repositories this action reads in repositories:, and run each later step that fetches private repositories inside refresh-build-auth. ") +
        `${names} (setup-dev-env README, "Compatibility mode").`,
    )
  );
}

/** Why compatibility mode is over, or "" while it runs. */
function compatRefusal(now) {
  if (!(now instanceof Date) || Number.isNaN(now.getTime()))
    return "the clock gave no time";
  if (now.getTime() >= COMPAT_END)
    return `compatibility mode ended on ${COMPAT_END_TEXT}`;
  return "";
}

// A token lives 60 minutes, and preparing the environment has taken 54.
const REMINT_AFTER_MINUTES = 5;

// The only events whose runs get a compatibility token: those its callers run
// under. A pull request's head repository is checked as well. Any other event
// gets none, `workflow_run` and `issue_comment` among them: a fork can set
// those off, and their payload names no pull request to check.
const ALLOWED_EVENTS = new Set([
  "merge_group",
  "pull_request",
  "pull_request_target",
  "push",
  "repository_dispatch",
  "schedule",
  "workflow_dispatch",
]);

/** Why this run gets no compatibility token (a key of COMPAT_GOT), or "". */
function compatDenied(env) {
  const event = scoped.eventName(env);
  if (!ALLOWED_EVENTS.has(event)) return "event";
  if (event.startsWith("pull_request") && env.MCL_PULL_REQUEST !== "true")
    return "payload";
  if (env.MCL_PULL_REQUEST !== "true") return "";
  const repository = (env.MCL_REPOSITORY || "").trim().toLowerCase();
  // Empty when the fork has been deleted.
  const head = (env.MCL_PULL_REQUEST_HEAD_REPOSITORY || "")
    .trim()
    .toLowerCase();
  return head && repository && head === repository ? "" : "fork";
}

/** Mint a contents:read token for exactly `repositories`, all `owner`'s. */
async function mintScoped(core, api, owner, appId, key, repositories) {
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
  return token;
}

/** Mint compatibility mode's read-only token, and check what GitHub granted. */
async function mintCompatToken(core, api, owner, appId, key) {
  const permissions = { ...COMPAT_PERMISSIONS };
  // No `repositories`: the App's whole installation, read-only.
  const { token, minted } = await scoped.mintScopedToken({
    api,
    appId,
    privateKey: key,
    owner,
    permissions,
  });
  core.setSecret(token);
  const granted = Object.entries((minted && minted.permissions) || {});
  const excess = granted
    .filter(
      ([name, level]) => !(name in COMPAT_PERMISSIONS) || level !== "read",
    )
    .map(
      ([name, level]) =>
        `permission ${name}:${level} (a compatibility token is read-only)`,
    );
  if (granted.length === 0) excess.push("no permissions in the grant");
  if (excess.length) {
    await scoped.revokeToken(api, token);
    throw new Error(
      `the minted token carries more than requested (${excess.join(", ")}); it has been revoked`,
    );
  }
  return token;
}

/** Compatibility mode: see the header. `core` is github-script's. */
async function acquireCompat(core, env, owners, clock) {
  const refusal = compatRefusal(clock());
  if (refusal)
    throw new Error(
      `compatibility mode (no repositories:) is refused: ${refusal}; ` +
        'pass repositories: naming every repository this job reads (setup-dev-env README, "Compatibility mode")',
    );
  const appId = (env.APP_ID || "").trim();
  const key = env.APP_PRIVATE_KEY || "";
  const given = (env.GH_TOKEN_INPUT || "").trim();
  const owner = owners[0];
  let got = compatDenied(env);
  if (
    !got &&
    env.MCL_COMPAT_ACTION === "refresh-build-auth" &&
    scoped.laterMintDenied(env)
  )
    got = "later";
  if (!got) got = appId && key ? "minted" : given ? "given" : "none";
  if (given) core.setSecret(given);
  let token = "";
  if (got === "minted") {
    token = await mintCompatToken(core, scoped.apiBase(env), owner, appId, key);
    core.setOutput("minted", "true");
    core.setOutput("minted-at", clock().toISOString());
    core.setOutput("compat", "true");
  } else if (got === "given") {
    token = given;
    core.setOutput("compat", "gh-token");
  }
  core.setOutput("token", token);
  let names = [];
  try {
    names = compatRepositories({
      consumer: path.resolve(
        env.GITHUB_WORKSPACE || ".",
        env.MCL_CONSUMER_ROOT || ".",
      ),
      siblings: env.SIBLINGS_INPUT || "",
      owner,
    });
  } catch (error) {
    // The list only advises; the step that reads the lock reports it.
    console.log(`setup-dev-env: no repository list: ${error.message}`);
  }
  console.log(
    compatWarning(
      env,
      names.map((n) => `${owner}/${n}`),
      got,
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
  if (key) core.setSecret(key);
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
  // Before the key is looked at: the runner withholds it from such a run.
  const denied = (appId || key) && scoped.laterMintDenied(env);
  if (denied) {
    core.setOutput("token", "");
    console.log(
      "::warning title=setup-dev-env::" +
        commandData(
          `no token is minted: ${denied}. This action adds no credential: a private repository it reads cannot be fetched without the one an earlier step gave the job` +
            (given
              ? ". gh-token is not used beside app-id; without app-id it is"
              : ""),
        ),
    );
    return;
  }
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
    const token = await mintScoped(
      core,
      api,
      owners[0],
      appId,
      key,
      repositories,
    );
    core.setOutput("token", token);
    core.setOutput("minted", "true");
    core.setOutput("minted-at", clock().toISOString());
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

/**
 * refresh-build-auth's step before its mint, without the App key, for a
 * compatibility call: sets `mint` to "true" when acquire() would mint.
 * Otherwise acquire() says why not: it warns, or fails after the mode's end.
 */
async function compatMayMint(core, env, clock = systemClock) {
  if (
    compatRefusal(clock()) ||
    compatDenied(env) ||
    scoped.laterMintDenied(env)
  )
    return acquire(core, env, clock);
  core.setOutput("mint", "true");
}

/** Is the token acquire() minted at MINTED_AT more than recent? */
function pastRecent(env, clock) {
  const age = (clock().getTime() - Date.parse(env.MINTED_AT)) / 60000;
  return !(age <= REMINT_AFTER_MINUTES);
}

/**
 * After the repro CLI install, which can take hours when it builds from
 * source: replace a token acquire() minted more than REMINT_AFTER_MINUTES ago
 * (TOKEN, MINTED_AT, COMPAT are its outputs) by a new one of the same grant,
 * and revoke the old one. A younger token is kept, and `token` stays unset.
 * action.yml runs this step only after a source build, in a run whose head is
 * shown to be in this repository. That and compatibility mode's own conditions
 * are checked again here, before the key is used.
 *
 * The new token exists from the mint on, so nothing after it may fail the
 * step: a revocation that fails is a warning. The old token is revoked again
 * at the end, by revoke() or by the job's first compat-revoke.
 */
async function remint(core, env = process.env, clock = systemClock) {
  if (!pastRecent(env, clock)) {
    console.log("setup-dev-env: the token is recent; no second one is minted");
    return;
  }
  const owners = (env.TOKEN_OWNERS || "metacraft-labs")
    .split(/\s+/)
    .filter(Boolean);
  const appId = env.APP_ID.trim();
  const key = env.APP_PRIVATE_KEY;
  const api = scoped.apiBase(env);
  core.setSecret(key);
  const compat = env.COMPAT === "true";
  if (compat) {
    const refusal = compatRefusal(clock());
    if (refusal) {
      // It ended while the CLI was built: the first token stays in use.
      console.log(
        "::warning title=setup-dev-env::" +
          commandData(
            `no second token is minted: ${refusal}. The first one lives one hour from its mint; a fetch after that is refused`,
          ),
      );
      return;
    }
    const denied = compatDenied(env);
    if (denied)
      throw new Error(`no second compatibility token: ${COMPAT_GOT[denied]}`);
  }
  const denied = scoped.laterMintDenied(env);
  if (denied) throw new Error(`no second token: ${denied}`);
  const token = compat
    ? await mintCompatToken(core, api, owners[0], appId, key)
    : await mintScoped(
        core,
        api,
        owners[0],
        appId,
        key,
        qualifiedRepositories(env.REPOSITORIES, owners),
      );
  core.setOutput("token", token);
  console.log(
    "setup-dev-env: the install took long; minted a second token of the same grant",
  );
  await scoped
    .revokeToken(api, env.TOKEN)
    .catch((error) =>
      console.log(
        "::warning title=setup-dev-env::" +
          commandData(
            `the replaced token is still alive (${error.message}); it is revoked again when ${compat ? "the job" : "this action"} ends`,
          ),
      ),
    );
}

async function revoke(core, env = process.env) {
  if (env.MINTED !== "true" || !env.TOKEN) {
    console.log(
      "setup-dev-env: no token minted by this action; nothing to revoke",
    );
    return;
  }
  let failed;
  for (const token of [env.TOKEN, env.SECOND_TOKEN].filter(Boolean))
    await scoped
      .revokeToken(scoped.apiBase(env), token)
      .catch((error) => (failed = error));
  if (failed) throw failed;
  console.log("setup-dev-env: revoked this action's token");
}

module.exports = {
  READ_ONLY_SCOPES,
  ALLOWED_EVENTS,
  writableRepositories,
  COMPAT_END,
  COMPAT_PERMISSIONS,
  acquire,
  compatMayMint,
  remint,
  revoke,
  compatRepositories,
  compatRefusal,
  compatWarning,
  qualifiedRepositories,
  readableRepositories,
};
