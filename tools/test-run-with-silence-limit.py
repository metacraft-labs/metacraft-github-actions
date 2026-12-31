#!/usr/bin/env python3
"""tools/run-with-silence-limit.ps1, run with real processes.

Every limit is a few seconds here. The cases that must be ended run commands
that would last minutes, so a limit that does not work shows as a test that
takes too long and fails on its own bound.
"""

import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

HERE = pathlib.Path(__file__).resolve().parent
SCRIPT = HERE / "run-with-silence-limit.ps1"
PWSH = shutil.which("pwsh")


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    # An ended process that nobody has waited for yet still has an id.
    try:
        state = pathlib.Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0]
    except (OSError, IndexError):
        return True
    return state != "Z"


@unittest.skipIf(PWSH is None and os.environ.get("REQUIRE_PWSH") != "1", "no pwsh")
@unittest.skipIf(sys.platform == "win32", "the stand-in commands are POSIX shell scripts")
class SilenceLimit(unittest.TestCase):
    script = SCRIPT

    def setUp(self):
        self.dir = pathlib.Path(tempfile.mkdtemp(prefix="silence-limit-"))
        self.addCleanup(shutil.rmtree, self.dir, True)

    def run_it(self, body, silence=0.05, total=5.0, show="", folders=(), more="", bound=60):
        command = self.dir / "command.sh"
        command.write_text(body)
        quoted = ", ".join(f"'{folder}'" for folder in folders)
        call = (f"& '{self.script}' -Name case -SilenceMinutes {silence} -TotalMinutes {total}"
                f" -PollSeconds 0.2 -EvidenceDirectory '{self.dir}/evidence' -FilePath bash"
                f" -ArgumentList '{command}', '{self.dir}'"
                + (f" -ShowFiles '{show}'" if show else "")
                + (f" -Folders @({quoted})" if folders else "")
                + f" {more}; exit $LASTEXITCODE")
        env = {k: os.environ[k] for k in ("PATH", "HOME", "TMPDIR", "LANG") if k in os.environ}
        env["MUST_NOT_SHOW"] = "value-of-the-environment"
        started = time.monotonic()
        done = subprocess.run([PWSH or "pwsh", "-NoProfile", "-NonInteractive", "-Command", call],
                              capture_output=True, text=True, timeout=bound, env=env)
        self.seconds = time.monotonic() - started
        return done.returncode, done.stdout + done.stderr

    def test_output_and_exit_code_pass_through(self):
        code, out = self.run_it("echo to-stdout\necho to-stderr >&2\nprintf no-newline\nexit 7\n")
        self.assertEqual(code, 7, out)
        for text in ("to-stdout", "to-stderr", "no-newline", "exit code 7"):
            self.assertIn(text, out)
        self.assertFalse((self.dir / "evidence/case.evidence.txt").exists())

    def blocked(self, stuck, bound=30):
        """Nobody reads the script's output, so its loop stands still in a write."""
        (self.dir / "command.sh").write_text(
            f"echo $$ > {self.dir}/pid\nyes 'a line of compiler output' | head -n 20000\nexec sleep 300\n")
        call = (f"& '{self.script}' -Name case -SilenceMinutes 0.05 -TotalMinutes 0.05 -StuckMinutes {stuck}"
                f" -PollSeconds 0.2 -EvidenceDirectory '{self.dir}/evidence' -FilePath bash"
                f" -ArgumentList '{self.dir}/command.sh'; exit $LASTEXITCODE")
        running = subprocess.Popen([PWSH or "pwsh", "-NoProfile", "-NonInteractive", "-Command", call],
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.addCleanup(running.stdout.close)
        try:
            return running.wait(bound)
        except subprocess.TimeoutExpired:
            running.kill()
            running.wait()
            return None

    def test_a_loop_that_stands_still_is_ended_by_the_guard(self):
        code = self.blocked(stuck=0.1)
        self.assertIsNotNone(code, "neither limit nor guard ended it")
        self.assertNotEqual(code, 0)
        saved = (self.dir / "evidence/case.evidence.txt").read_text()
        self.assertIn("the limit's own loop stands still", saved)
        self.assertIn("reading and printing", saved)
        self.assertIn("case.out.log: ", saved)
        self.assertFalse(alive(int((self.dir / "pid").read_text())), "the command lives on")

    def test_control_without_the_guard_a_loop_that_stands_still_is_never_ended(self):
        self.assertIsNone(self.blocked(stuck=1000))
        self.assertFalse((self.dir / "evidence/case.evidence.txt").exists())
        os.kill(int((self.dir / "pid").read_text()), 15)

    def test_output_that_keeps_coming_outlasts_the_silence_limit(self):
        code, out = self.run_it("for i in 1 2 3 4 5 6 7 8 9; do echo line-$i; sleep 1; done\n")
        self.assertEqual(code, 0, out)
        self.assertIn("line-9", out)
        self.assertGreater(self.seconds, 0.05 * 60 + 3)

    def test_silence_ends_it_with_evidence_and_no_second_run(self):
        code, out = self.run_it(
            'echo started >> "$1/runs"\necho "clang -c first.c"\necho "clang -c last-one.c -o x.o"\n'
            'echo plain\nsleep 300 & echo $! > "$1/child"\nwait\n', folders=[self.dir])
        self.assertEqual(code, 124, out)
        saved = (self.dir / "evidence/case.evidence.txt").read_text()
        for text in ("no output for 0.05 minutes", "last-one.c", "sleep (", "bash (",
                      f"size of {self.dir}: ", "free on the disk of"):
            self.assertIn(text, saved)
            self.assertIn(text, out)
        self.assertNotIn("first.c", saved)
        self.assertIn("::error::case: no output", out)
        self.assertEqual((self.dir / "runs").read_text(), "started\n")
        self.assertFalse(alive(int((self.dir / "child").read_text())), "a process below the command lives on")

    def test_the_total_limit_ends_a_command_that_keeps_talking(self):
        code, out = self.run_it("while :; do echo tick; sleep 0.5; done\n", silence=1, total=0.08)
        self.assertEqual(code, 124, out)
        self.assertIn("not finished after 0.08 minutes", out)

    def test_a_followed_file_is_shown_and_is_a_sign_of_life(self):
        body = ('mkdir "$1/work-1"\nfor i in 1 2 3 4 5 6 7 8; do echo file-line-$i >> "$1/work-1/x.log"; '
                "sleep 1; done\n")
        code, out = self.run_it(body, show=f"{self.dir}/work-*/*.log")
        self.assertEqual(code, 0, out)
        self.assertIn("file-line-8", out)
        # Without following the file the same command is silent.
        shutil.rmtree(self.dir / "work-1")
        code, out = self.run_it(body)
        self.assertEqual(code, 124, out)
        self.assertNotIn("file-line-1", out)

    def test_a_heartbeat_is_shown_and_is_no_sign_of_life(self):
        body = ('while :; do printf "repro: sti" >> "$1/x.log"; sleep 0.4; echo "ll compiling" >> "$1/x.log"; '
                'printf "50%%\\rrepro: still linking\\r\\n" >> "$1/x.log"; sleep 0.4; done\n')
        code, out = self.run_it(body, show=f"{self.dir}/x.log", more="-Heartbeat 'repro: still '", total=0.4)
        self.assertEqual(code, 124, out)
        self.assertIn("repro: still compiling", out)
        self.assertIn("no output for 0.05 minutes", out)

    def test_progress_dots_without_a_line_end_are_a_sign_of_life(self):
        # In a followed file: outside Windows PowerShell copies a command's
        # own output into its file line by line.
        code, out = self.run_it('for i in 1 2 3 4 5 6 7 8; do printf . >> "$1/nim.log"; sleep 1; done\n',
                                show=f"{self.dir}/nim.log", more="-Heartbeat 'repro: still '")
        self.assertEqual(code, 0, out)
        self.assertIn("........", out)

    def test_a_file_that_grows_without_a_line_end_does_not_hold_the_limits(self):
        # Read to its end in one go, a long unfinished line kept the checks
        # below from running at all: the limits never ended the command.
        code, out = self.run_it('head -c 20000000 /dev/zero | tr "\\0" x >> "$1/w.log"\nsleep 120\n',
                                silence=1, total=0.08, show=f"{self.dir}/w.log", bound=40)
        self.assertEqual(code, 124, out[-500:])
        self.assertIn("not finished after 0.08 minutes", out)
        self.assertIn(f"characters of one line in {self.dir}/w.log are not shown", out)
        self.assertNotIn("x" * 70000, out)

    def test_a_file_that_grows_faster_than_it_is_read_does_not_hold_the_limits(self):
        code, out = self.run_it('timeout 30 yes line | head -c 200000000 >> "$1/w.log" &\nsleep 120\n',
                                silence=1, total=0.08, show=f"{self.dir}/w.log", bound=40)
        self.assertEqual(code, 124, out[-300:])
        self.assertIn("not finished after 0.08 minutes", out)

    def test_the_last_lines_are_shown_after_a_burst_when_it_is_ended(self):
        # More than a poll's 1 MiB is still unread when the limit ends it.
        code, out = self.run_it('yes "a line of a burst" | head -n 300000 >> "$1/w.log"\n'
                                'echo LAST-LINE-OF-OUTPUT >> "$1/w.log"\nsleep 120\n',
                                silence=1, total=0.1, show=f"{self.dir}/w.log", bound=90)
        self.assertEqual(code, 124, out[-300:])
        self.assertIn("LAST-LINE-OF-OUTPUT", out)

    def test_a_status_line_names_its_own_processes_while_it_runs(self):
        # Outside Windows the names come from a walk over every process, which
        # takes seconds on a busy host: the command outlasts it.
        code, out = self.run_it("sleep 20\necho done\n", silence=1, more="-ReportMinutes 0.02")
        self.assertEqual(code, 0, out)
        self.assertRegex(out, r"case: running for [0-9.]+ minutes, last output [0-9.]+ minutes ago; "
                              r"its own processes: .*sleep \(")

    def test_the_end_of_the_job_ends_it(self):
        code, out = self.run_it("while :; do echo tick; sleep 0.5; done\n", silence=1,
                                more=f"-NotAfter {int(time.time()) + 6}")
        self.assertEqual(code, 124, out)
        self.assertIn("the time of the whole job is used up", out)

    def test_the_evidence_is_saved_when_the_command_cannot_be_ended(self):
        text = SCRIPT.read_text()
        old = "$process.Kill($true)"
        self.assertEqual(text.count(old), 1)
        self.script = self.dir / "mutant.ps1"
        self.script.write_text(text.replace(old, "throw 'access denied'"))
        code, out = self.run_it('echo $$ > "$1/left"\nexec sleep 60\n')
        os.kill(int((self.dir / "left").read_text()), 15)
        self.assertEqual(code, 124, out)
        saved = (self.dir / "evidence/case.evidence.txt").read_text()
        self.assertIn("its own running processes: sleep (", saved)
        self.assertIn("ending it failed: access denied", saved)

    def test_a_progress_line_that_is_rewritten_is_a_sign_of_life(self):
        code, out = self.run_it('for i in 1 2 3 4 5 6 7 8; do printf "Downloading $i%%\\r" >> "$1/get.log"; sleep 1; done\n',
                                show=f"{self.dir}/get.log", more="-Heartbeat 'repro: still '")
        self.assertEqual(code, 0, out)

    def test_evidence_that_cannot_be_saved_does_not_keep_the_command_alive(self):
        (self.dir / "evidence/case.evidence.txt").mkdir(parents=True)
        code, out = self.run_it('echo $$ > "$1/pid"\nexec sleep 60\n')
        self.assertEqual(code, 124, out)
        self.assertIn("(not saved: ", out)
        self.assertIn("its own running processes: sleep (", out)
        self.assertFalse(alive(int((self.dir / "pid").read_text())))

    def test_hidden_files_count_in_the_size_of_a_folder(self):
        (self.dir / ".hidden").mkdir()
        (self.dir / ".hidden/.file").write_bytes(b"x" * (6 << 20))
        _, out = self.run_it("sleep 60\n", folders=[self.dir])
        self.assertIn(f"size of {self.dir}: 6 MiB", out)

    def test_the_windows_job_type_compiles(self):
        text = SCRIPT.read_text()
        source = text[text.index("$jobType = @'"):text.index("\n'@\n") + 4]
        done = subprocess.run([PWSH or "pwsh", "-NoProfile", "-Command",
                                source + "Add-Type -TypeDefinition $jobType; [CommandJob].FullName"],
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(done.stdout.strip(), "CommandJob", done.stderr)

    def test_the_guard_leaves_a_finished_script_alone(self):
        (self.dir / "command.sh").write_text("echo done\n")
        done = subprocess.run([PWSH or "pwsh", "-NoProfile", "-NonInteractive", "-Command",
                                f"& '{self.script}' -Name case -SilenceMinutes 1 -TotalMinutes 1 -StuckMinutes 0.02"
                                f" -PollSeconds 0.2 -EvidenceDirectory '{self.dir}/evidence' -FilePath bash"
                                f" -ArgumentList '{self.dir}/command.sh'; Start-Sleep 4; 'the caller goes on'"],
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("the caller goes on", done.stdout)

    def test_a_helper_that_outlives_the_command_does_not_hold_it(self):
        code, out = self.run_it('sleep 40 &\necho $! > "$1/helper"\necho done\n', bound=30)
        self.addCleanup(lambda: os.kill(int((self.dir / "helper").read_text()), 15))
        self.assertEqual(code, 0, out)
        self.assertLess(self.seconds, 25)

    def test_neither_command_lines_nor_the_environment_are_in_the_evidence(self):
        _, out = self.run_it("sleep 301\n")
        self.assertNotIn("value-of-the-environment", out)
        self.assertIn("sleep (", out)
        self.assertNotIn("sleep 301", (self.dir / "evidence/case.evidence.txt").read_text())

    def test_an_argument_with_a_space_arrives_whole(self):
        script = self.dir / "a folder" / "show.sh"
        script.parent.mkdir()
        script.write_text('printf "<%s>" "$@"\n')
        for last, ok in (("b c", True), ('d"e', False)):
            done = subprocess.run([PWSH or "pwsh", "-NoProfile", "-Command",
                                    f"& '{self.script}' -Name case -SilenceMinutes 1 -TotalMinutes 1"
                                    f" -EvidenceDirectory '{self.dir}/e' -FilePath bash -ArgumentList '{script}', '{last}'"],
                                  capture_output=True, text=True, timeout=60)
            out = done.stdout + done.stderr
            self.assertEqual(done.returncode == 0, ok, out)
            self.assertIn("<b c>" if ok else "not supported", out)

    def test_a_folder_that_grows_is_a_sign_of_life(self):
        body = 'for i in 1 2 3 4 5 6 7 8; do echo more >> "$1/unpacked"; sleep 1; done\n'
        code, out = self.run_it(body, more=f"-GrowingFolders '{self.dir}'")
        self.assertEqual(code, 0, out)
        (self.dir / "still").mkdir()
        code, out = self.run_it(body, more=f"-GrowingFolders '{self.dir}/still'")
        self.assertEqual(code, 124, out)

    def test_after_an_error_the_command_is_ended_and_the_caller_goes_on(self):
        text = SCRIPT.read_text()
        old = "$script:guard.Turn('waiting for the command')"
        self.assertEqual(text.count(old), 1)
        self.script = self.dir / "mutant.ps1"
        self.script.write_text(text.replace(old, "Start-Sleep 1; throw 'an error of its own'"))
        (self.dir / "command.sh").write_text(f"echo $$ > {self.dir}/pid\nexec sleep 60\n")
        done = subprocess.run([PWSH or "pwsh", "-NoProfile", "-NonInteractive", "-Command",
                                f"try {{ & '{self.script}' -Name case -SilenceMinutes 1 -TotalMinutes 1 -StuckMinutes 0.02"
                                f" -EvidenceDirectory '{self.dir}/evidence' -FilePath bash"
                                f" -ArgumentList '{self.dir}/command.sh' }} catch {{ \"caught: $_\" }}; Start-Sleep 4; 'the caller goes on'"],
                              capture_output=True, text=True, timeout=60)
        self.assertIn("caught: an error of its own", done.stdout, done.stderr)
        self.assertIn("the caller goes on", done.stdout)
        self.assertFalse(alive(int((self.dir / "pid").read_text())), "the command runs on without its limits")

    def test_the_guard_ends_it_when_the_evidence_file_does_not_answer(self):
        (self.dir / "evidence").mkdir()
        os.mkfifo(self.dir / "evidence/case.evidence.txt")   # a write waits for a reader
        code = self.blocked(stuck=0.05, bound=90)
        self.assertIsNotNone(code, "the guard waited for the file")
        self.assertFalse(alive(int((self.dir / "pid").read_text())), "the command lives on")

    def test_control_without_the_silence_check_the_command_runs_on(self):
        text = SCRIPT.read_text()
        old = "-ge $SilenceMinutes"
        self.assertEqual(text.count(old), 1)
        self.script = self.dir / "mutant.ps1"
        self.script.write_text(text.replace(old, "-ge 1e9"))
        code, out = self.run_it("sleep 8\necho survived\n")
        self.assertEqual(code, 0, out)
        self.assertIn("survived", out)


if __name__ == "__main__":
    unittest.main()
