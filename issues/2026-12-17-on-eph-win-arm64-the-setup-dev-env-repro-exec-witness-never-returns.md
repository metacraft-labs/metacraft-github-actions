# On the Windows runners the setup-dev-env `repro exec` witness is slow on every run (from-scratch build), and on arm64 never returns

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

## Update (2026-12-18): x64 is slow on every run, not hung; the cause is a from-scratch build

A scan of every Windows x64 job in agent-harbor with a setup-dev-env step, from
2026-11-25 to 2026-12-17 (228 step records across Release, CI, "Windows updater"
and "Windows sandbox state hiding"), shows no change point and no intermittency:

| Window                                | Observation                                                                                                                                                                                              |
| ------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 2026-11-25..11-27, Release x64        | successful setups took 68, 73, 98, 100 and 117 min                                                                                                                                                       |
| 2026-11-28, CI                        | 75-90 min                                                                                                                                                                                                |
| 2026-11-27..12-17, "Windows updater"  | the setup hits that workflow's 75-min step timeout in essentially every run (12-04 9/9, 12-05 26/26, 12-06 20/20, 12-07 6/6, 12-08 4/5, 12-09 4/4, and on through 12-17); successes at 65, 69 and 71 min |
| 2026-12-17, Release x64 (50031836611) | cancelled by hand at 110 min, possibly still progressing                                                                                                                                                 |

Inside the step (run 48700762636, 2026-12-11, prebuilt Reprobuild 0.2.38): the
witness took 63.7 min, but repro reported "repro dev-env: ready in 1113.6s
(provider compiled, environment re-derived)". So about 45 minutes pass inside
`repro exec` with no output at all before "repro dev-env: preparing the
environment", and about 18 minutes are the preparation itself. On 2026-11-22 the
same split was about 25 + 11.5 min.

So on x64 this is not a hang that started on some date. Every job builds the
consumer's dev environment from scratch on an ephemeral Windows VM that has no
shared repro binary cache, and the silent pre-phase has grown. That is the
evidence for the operator's rule that CI toolchains come from Reprobuild packages
fetched from the shared repro binary cache. The arm64 runs, silent for 4 h 23 min
and 9 h 41 min, are far outside any of these times and remain unexplained hangs.

What follows for this action:

- The bounded witness proposed above still applies. It turns a stall into a
  failure with the output so far, and the heartbeat makes the slow phase visible.
- The durable fix is a warm, shared repro binary cache that the Windows runners
  read, so the first `repro exec` fetches instead of compiling.
- Consumers' step timeouts must sit above the real range. agent-harbor's release
  now gives the x64 setup step 180 min, and the arm64 one 120.

## Update (2026-12-28): both checks are bounded now

- The pin release's "One real repro exec from the archive" (pins run
  52137277058, job 161218761071, GitHub's `windows-11-arm`) ran 5 h 21 min
  under `tools/run-with-silence-limit.ps1`, whose limits were 15 minutes of
  silence and 60 in all. `repro exec`'s last line came at 17:07:34, while it
  compiled the interface extract runner; nothing followed, not even the
  limiter's own "is being ended" line. So the limiter itself was stuck.
  Shown on Linux: a followed file that grows without a line end, or faster
  than it is read, kept its read loop from returning, and the limits were
  never checked. It now reads at most 1 MiB of each file per poll, leaves out
  a line longer than 64 KiB, and prints a line of its own every 5 minutes
  with the names of the command's processes. Each phase step also has a
  `timeout-minutes` 10 minutes above the phase's own limit.
- This step (setup-dev-env's witness) names `repro`'s processes after an
  interval with nothing new, and after two hours with nothing new
  (`MCL_EXEC_SILENCE_SECONDS`) ends them and fails with exit 124.

Which part of `repro exec` stops on Windows ARM64 is still not known. The
next run of either check names its processes.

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
  Reprobuild dev environment" step in `release.yml`.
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
