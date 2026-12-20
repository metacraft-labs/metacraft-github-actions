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
//     repository outside `repositories`, or when it is not an installation
//     token GitHub can answer for. The caller minted it, so the caller
//     revokes it (refresh-build-auth's output mode does, at the end of the
//     job).
//   * With neither, there is no token and the action's fetches are anonymous.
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

const scoped = require("../refresh-build-auth/scoped-token.cjs");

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

/** Every repository `token` can read, as lower-cased `owner/name`. */
async function readableRepositories(api, token) {
  const names = [];
  for (let page = 1; page <= 50; page++) {
    const r = await scoped.request(
      "GET",
      `${api}/installation/repositories?per_page=100&page=${page}`,
      token,
    );
    if (r.status !== 200 || !r.json || !Array.isArray(r.json.repositories))
      throw new Error(
        `gh-token: GET /installation/repositories answered HTTP ${r.status}; ` +
          "only an installation token limited to `repositories` is accepted " +
          "(mint it with `repositories:`, or pass app-id and app-private-key)",
      );
    for (const repo of r.json.repositories)
      names.push(String(repo.full_name).toLowerCase());
    const total = Number(r.json.total_count);
    if (r.json.repositories.length === 0 || names.length >= total) break;
  }
  return names;
}

async function acquire(core, env = process.env) {
  const owners = (env.TOKEN_OWNERS || "metacraft-labs")
    .split(/\s+/)
    .filter(Boolean);
  const appId = (env.APP_ID || "").trim();
  const key = env.APP_PRIVATE_KEY || "";
  const given = (env.GH_TOKEN_INPUT || "").trim();
  const api = scoped.apiBase(env);
  core.setOutput("minted", "false");
  if (!appId && !key && !given) {
    core.setOutput("token", "");
    console.log(
      "setup-dev-env: no gh-token and no app-id; this action's own fetches are anonymous",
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
  const readable = await readableRepositories(api, given);
  const wanted = new Set(repositories);
  const extra = readable.filter((r) => !wanted.has(r));
  if (extra.length)
    throw new Error(
      `gh-token can read ${extra.length} repositor${extra.length === 1 ? "y" : "ies"} outside \`repositories\` ` +
        `(${extra.slice(0, 10).join(", ")}${extra.length > 10 ? ", ..." : ""}); mint it with \`repositories:\` for exactly what this action reads`,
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
  acquire,
  revoke,
  qualifiedRepositories,
  readableRepositories,
};
