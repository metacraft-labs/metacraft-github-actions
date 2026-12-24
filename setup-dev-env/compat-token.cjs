// compat-token.cjs -- hand setup-dev-env's compatibility-mode token to the
// job's later steps (action.yml, "Hand the compatibility token to the job's
// later steps"). Only in compatibility mode: a caller that names
// `repositories` gets no credential for later steps.
//
// The token is the one action-token.cjs minted in its own step from the App
// key: `contents: read` and `metadata: read` for the App's installation,
// checked against GitHub's answer. The key never reaches this step.
// compat-revoke's post step revokes the token when the job ends. A caller that
// passed only `gh-token` gets that token handed on as it is
// (MCL_COMPAT_KIND=gh-token), and revokes it itself.
//
// It is handed out the way the job credential was before `repositories`
// existed, through the job environment (GITHUB_ENV) and nothing else:
//
//   GIT_CONFIG_*            appended: for https://github.com, a reset of the
//                           helpers collected before it, then a helper that
//                           answers with MCL_COMPAT_GITHUB_TOKEN.
//   MCL_COMPAT_GITHUB_TOKEN the token, for that helper.
//   NIX_CONFIG              the job's NIX_CONFIG with its access-tokens
//                           lines replaced by one: every other host's entry
//                           from Nix's effective configuration, read as JSON
//                           (`nix config show --json`, through
//                           refresh-build-auth/nix-access-tokens.cjs), and
//                           github.com.
//
// No file is written: no netrc, no Git or Nix configuration file, no token
// file. A job without Nix gets the Git helper only.
//
// Contract suite: ./action-token-test.cjs.
"use strict";

const fs = require("node:fs");
const crypto = require("node:crypto");
const { spawnSync } = require("node:child_process");
const {
  effectiveAccessTokens,
  otherHosts,
} = require("../refresh-build-auth/nix-access-tokens.cjs");

const HELPER =
  '!f() { test "$1" = get || exit 0; echo username=x-access-token; echo "password=$MCL_COMPAT_GITHUB_TOKEN"; }; f';

function mask(value) {
  if (value)
    process.stdout.write(
      "::add-mask::" +
        String(value)
          .replaceAll("%", "%25")
          .replaceAll("\r", "%0D")
          .replaceAll("\n", "%0A") +
        "\n",
    );
}

/** The GITHUB_ENV text that hands `token` to the job's later steps. */
function jobEnvironment(token, env, tokens) {
  const lines = [];
  const add = (name, value) => {
    const d = "compat_" + crypto.randomUUID().replaceAll("-", "");
    lines.push(`${name}<<${d}`, value, d);
  };
  add("MCL_COMPAT_GITHUB_TOKEN", token);
  let n = Number.parseInt(env.GIT_CONFIG_COUNT || "0", 10);
  if (!Number.isInteger(n) || n < 0) n = 0;
  for (const [key, value] of [
    ["credential.https://github.com.helper", ""],
    ["credential.https://github.com.helper", HELPER],
    ["credential.https://github.com.username", "x-access-token"],
  ]) {
    add(`GIT_CONFIG_KEY_${n}`, key);
    add(`GIT_CONFIG_VALUE_${n}`, value);
    n += 1;
  }
  add("GIT_CONFIG_COUNT", String(n));
  if (tokens) {
    const kept = otherHosts(tokens);
    const config = (env.NIX_CONFIG || "")
      .split("\n")
      .filter((l) => !/^\s*(extra-)?access-tokens\s*=/.test(l))
      .join("\n")
      .replace(/\n+$/, "");
    add(
      "NIX_CONFIG",
      (config ? config + "\n" : "") +
        `access-tokens = ${[...kept, `github.com=${token}`].join(" ")}`,
    );
  }
  return lines.join("\n") + "\n";
}

/** The step: github-script's `core`, the job's environment. */
function install(core, env = process.env, run = spawnSync) {
  const token = (env.MCL_COMPAT_TOKEN || "").trim();
  if (!token || /\s/.test(token))
    throw new Error("no compatibility token to hand to later steps");
  if (!env.GITHUB_ENV) throw new Error("GITHUB_ENV is not set");
  core.setSecret(token);
  const tokens = effectiveAccessTokens(run);
  for (const value of Object.values(tokens || {})) mask(value);
  fs.appendFileSync(env.GITHUB_ENV, jobEnvironment(token, env, tokens), "utf8");
  console.log(
    "compatibility mode: the job's later steps get " +
      (env.MCL_COMPAT_KIND === "gh-token"
        ? "the caller's gh-token "
        : "the read-only token ") +
      (tokens ? "(Git and Nix)" : "(Git; no Nix on PATH)") +
      (env.MCL_COMPAT_KIND === "gh-token"
        ? "; its caller revokes it"
        : "; it is revoked when the job ends"),
  );
}

module.exports = { install, jobEnvironment, effectiveAccessTokens, HELPER };
