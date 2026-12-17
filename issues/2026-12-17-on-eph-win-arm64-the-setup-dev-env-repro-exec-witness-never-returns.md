# On the Windows runners (arm64 and x64) the setup-dev-env `repro exec` witness never returns

|             |                                                                                                                                    |
| ----------- | ---------------------------------------------------------------------------------------------------------------------------------- |
| Status      | open                                                                                                                               |
| Recorded    | 2026-12-17                                                                                                                         |
| Observed in | metacraft-github-actions @ 0df1242e98 (dev), Reprobuild 0.2.38 (agents-commit 59bfc5b74e), source-built (arm64) and prebuilt (x64) |
| Area        | setup-dev-env (the `repro exec` witness step); reprobuild `repro exec` on Windows (arm64 and x64)                                  |
| Severity    | high: a Windows job, x64 or arm64, sits silently until its job timeout (18 h in agent-harbor's release workflow)                   |

## Observed

agent-harbor release dry runs on `pin/0.6.29`, job "Build Windows installers
(arm64)" (`runs-on: eph-win-arm64`, a garm Windows 11 arm64 VM). Twice in a
row, the job entered `setup-dev-env`'s step "Set up the Reprobuild dev
environment" and never left it:

- Run 49976735281 (runner `garm-fdvvv0ofsnlz`): `setup-reprobuild` found no
  pin prerelease for this platform and built repro 0.2.38 from source
  (04:43:57Z to 05:19:04Z). The setup step started at 05:19:41Z. Its last line
  is the start of the witness at 05:44:18Z:

  ```
  repro exec -- bash -c 'printf "%s\n" "setup-dev-env: repro exec witness v1"' \
      > "$witness_out" 2> "$witness_err"
  ```

  Nothing more was printed until the run was cancelled at 10:07:03Z, a silent
  4 h 23 min. At cleanup the runner terminated orphan processes `runquotad`
  (pid 1156) and `conhost`. The step's environment sets
  `REPRO_INTERFACE_COMPILE_TIMEOUT_SECONDS: 7200`, yet nothing ended after two
  hours.

- Run 50031836611 (runner `garm-b1wsnl6aknij`): the same step has been running
  since 11:16:23Z and was still running at 13:27Z. The live log is not
  available until the job ends.

This is not the earlier hang where `runquotad.exe` held the step's inherited
pipes open (2026-10-23, every win-hms job). The witness already captures to
files for that reason, so bash waits only for `repro exec` itself, and
`repro exec` is what does not return. The x64 Windows jobs pass this step on
the same action revision. The difference may be the arm64 image or the
source-built repro, since no prebuilt pin exists for this platform.

## Update (2026-12-17, later): x64 hangs the same way, with a prebuilt repro

Run 50031836611 (pin/0.6.29 348fbd64; cancelled 21:27Z) shows it on both
architectures:

- **Windows arm64** (`garm-b1wsnl6aknij`): repro 0.2.38 built from source
  (11:41:21Z). The witness started at 11:41:29Z, and nothing more was printed
  until the cancel at 21:22:58Z, a silent 9 h 41 min.
- **Windows x64** (`garm-fxjko5tjuqaz`, job 154231628055): this job installed the
  PINNED prebuilt Reprobuild 0.2.38 (agents-commit 59bfc5b74e; 19:29:02Z and
  19:36:34Z), not a source build. The witness started at 19:38:40Z, and nothing
  more was printed until the cancel at 21:24:33Z, a silent 1 h 46 min. Healthy x64
  runs of the whole step took 40 to 73 min (release dry runs 44977765846 and
  45950515513, 2026-11-22 and 11-27).

So the hang is not specific to arm64, the source build or one runner. It is
`repro exec`'s first use of the consumer environment on the Windows runners, with
this action revision (`dev` = 0df1242e98 when the runs started) and Reprobuild
0.2.38. The arm64 job of run 49976735281 (earlier the same day) hung in the same
place.

## Expected

Proposed: on every platform the action supports, the witness either returns
or fails within a bound. If `repro exec` cannot produce the dev environment, it
says why on stderr and exits non-zero, and setup-dev-env reports
`setup-dev-env: repro exec failed (exit N)`, as it does elsewhere. A job never
spends hours in this step with no output.

Two parts:

1. reprobuild: find why `repro exec` (0.2.38, source-built) does not return on
   Windows arm64. The first use of the consumer environment compiles
   `repro.nim` and materializes toolchains, so a long silent phase there needs
   progress output and a bound of its own.
2. This action: bound the witness, as a timeout on the step or inside the
   script, so that a hang fails the step in minutes with the witness's stderr
   so far, not at the caller's job timeout.

## Follow-ups outside this repository

- agent-harbor would also set a `timeout-minutes` on its own "Set up the
  Reprobuild dev environment" step in `release.yml`. That repository's
  `.github` is under a change freeze (SEC-787), so that edit waits for an
  exception.
- An issue for reprobuild should cite this one when the cause is narrowed down
  to `repro exec`.

## Evidence

- https://github.com/agent-harbor/agent-harbor/actions/runs/49976735281, job
  "Build Windows installers (arm64)": `setup-reprobuild: no pin prerelease
... for this platform; building repro from source`, `repro 0.2.38 built from
59bfc5b74e...`, the witness started at 05:44:18Z, then nothing until the
  cancel at 10:07:03Z.
- https://github.com/agent-harbor/agent-harbor/actions/runs/50031836611, job
  "Build Windows installers (arm64)" (id 154231628169): step 10 in progress
  since 11:16:23Z.
- `setup-dev-env/action.yml` (witness block, around line 1530): the comment on
  the file capture names the 2026-10-23 pipe hang that this is not.
