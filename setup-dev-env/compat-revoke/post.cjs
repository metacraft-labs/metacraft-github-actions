// post.cjs -- revoke the token main.cjs recorded. The runner runs it when the
// job ends (`post-if: always()`), after every step of the job, whatever their
// outcome. A token already revoked or expired answers 401, which counts as
// revoked.
"use strict";

const scoped = require("../../refresh-build-auth/scoped-token.cjs");

async function post(env = process.env) {
  const token = (env.STATE_token || "").trim();
  if (!token) {
    console.log("setup-dev-env: no compatibility token was recorded");
    return;
  }
  process.stdout.write("::add-mask::" + token + "\n");
  await scoped.revokeToken(scoped.apiBase(env), token);
  console.log("setup-dev-env: revoked the compatibility token");
}

module.exports = { post };
if (require.main === module) {
  post().then(
    () => process.exit(0),
    (error) => {
      console.log("::error::" + error.message);
      process.exit(1);
    },
  );
}
