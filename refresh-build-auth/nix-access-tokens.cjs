// nix-access-tokens.cjs -- Nix's effective `access-tokens` map, read as JSON.
//
// `nix config show --json` (`show-config --json` on a Nix before 2.20) is
// Nix's own structured answer: a map of host (or host/owner) to token, after
// every nix.conf, NIX_CONFIG and `extra-` setting is applied. A later
// `access-tokens` assignment replaces the whole map, so a step that sets a
// GitHub token reads this first and carries every other host's entry over.
//
// Used by refresh-build-auth's "Read the job's Nix access tokens" step
// (`carried`, which hands the command step the other hosts' entries) and by
// setup-dev-env's compatibility hand-over (compat-token.cjs).
//
// Nix's output and errors are never printed: inherited configuration can
// hold credentials, including in a malformed setting's diagnostic.
//
// Contract suite: ./scoped-token-test.cjs.
"use strict";

const { spawnSync } = require("node:child_process");

/** The map, or null when there is no `nix` on PATH. */
function effectiveAccessTokens(run = spawnSync) {
  for (const args of [
    [
      "--extra-experimental-features",
      "nix-command",
      "config",
      "show",
      "--json",
    ],
    ["--extra-experimental-features", "nix-command", "show-config", "--json"],
  ]) {
    const result = run("nix", args, {
      encoding: "utf8",
      maxBuffer: 16 * 1024 * 1024,
    });
    if (result.error && result.error.code === "ENOENT") return null;
    if (result.error || result.status !== 0) continue;
    let value;
    try {
      value = JSON.parse(result.stdout)["access-tokens"].value;
    } catch {
      throw new Error("cannot decode Nix's effective configuration");
    }
    if (
      !value ||
      typeof value !== "object" ||
      Array.isArray(value) ||
      Object.entries(value).some(
        ([k, v]) => typeof v !== "string" || /[\s=]/.test(k) || /\s/.test(v),
      )
    )
      throw new Error("Nix's access-tokens setting is not a map of tokens");
    return value;
  }
  throw new Error("cannot read Nix's effective configuration");
}

/** Every entry but github.com's, as `host=token` pairs. */
function otherHosts(tokens) {
  return Object.entries(tokens || {})
    .filter(
      ([host]) => host !== "github.com" && !host.startsWith("github.com/"),
    )
    .map(([host, value]) => `${host}=${value}`);
}

/**
 * The refresh-build-auth step (github-script's `core`): output `carried`,
 * the other hosts' pairs, each value masked. Empty without Nix.
 */
function carried(core, run = spawnSync) {
  const tokens = effectiveAccessTokens(run);
  for (const value of Object.values(tokens || {})) core.setSecret(value);
  core.setOutput("carried", otherHosts(tokens).join(" "));
}

module.exports = { effectiveAccessTokens, otherHosts, carried };
