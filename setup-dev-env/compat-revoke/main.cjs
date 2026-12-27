// main.cjs -- record the token setup-dev-env's compatibility mode minted, so
// that post.cjs can revoke it when the job ends. It starts no process and
// writes nothing but the action's own state file (GITHUB_STATE), which the
// runner hands to this action's post step only.
"use strict";

const fs = require("node:fs");
const crypto = require("node:crypto");

function main(env = process.env) {
  const token = (env.INPUT_TOKEN || "").trim();
  if (!token || /\s/.test(token))
    throw new Error("compat-revoke: no token to record");
  if (!env.GITHUB_STATE)
    throw new Error("compat-revoke: GITHUB_STATE is not set");
  process.stdout.write("::add-mask::" + token + "\n");
  const delimiter = "compat_revoke_" + crypto.randomUUID().replaceAll("-", "");
  fs.appendFileSync(
    env.GITHUB_STATE,
    `token<<${delimiter}\n${token}\n${delimiter}\n`,
    "utf8",
  );
  console.log(
    "setup-dev-env: the compatibility token is revoked when the job ends",
  );
}

module.exports = { main };
if (require.main === module) {
  try {
    main();
  } catch (error) {
    console.log("::error::" + error.message);
    process.exit(1);
  }
}
