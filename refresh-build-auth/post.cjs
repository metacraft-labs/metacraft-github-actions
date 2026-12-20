// refresh-build-auth post step: revoke the token handed out as a step output.
"use strict";
const scoped = require("./scoped-token.cjs");
scoped.run(() => scoped.post());
