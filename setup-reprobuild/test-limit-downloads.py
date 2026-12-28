#!/usr/bin/env python3
"""setup-reprobuild/limit-downloads.ps1 and prepare-windows-toolchain.ps1.

Real PowerShell and a real local server. The stand-in is env.ps1, which here
downloads one file as Reprobuild's does: the real one installs a Windows
toolchain.
"""

import http.server
import os
import pathlib
import shutil
import subprocess
import tempfile
import threading
import time
import unittest

HERE = pathlib.Path(__file__).resolve().parent
PWSH = shutil.which("pwsh")


class Server(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/silent"):
            self.server.released.wait(60)
            return
        self.send_response(200)
        self.send_header("Content-Length", "10")
        self.end_headers()
        self.wfile.write(b"01234")
        self.wfile.flush()
        if self.path.startswith("/stalls"):
            self.server.released.wait(60)
            return
        self.wfile.write(b"56789")

    def log_message(self, *_):
        pass


@unittest.skipIf(PWSH is None and os.environ.get("REQUIRE_PWSH") != "1", "no pwsh")
class LimitDownloads(unittest.TestCase):
    def setUp(self):
        self.dir = pathlib.Path(tempfile.mkdtemp(prefix="limit-downloads-"))
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Server)
        self.server.daemon_threads = True
        self.server.released = threading.Event()
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.addCleanup(self.server.released.set)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"

    def fetch(self, path, limited=True, bound=30):
        (self.dir / "env.ps1").write_text(
            "Set-StrictMode -Version Latest\n"
            f"Invoke-WebRequest -Uri '{self.url}{path}' -OutFile ./got -UseBasicParsing\n")
        load = f". '{HERE}/limit-downloads.ps1' -StallSeconds 3; " if limited else ""
        started = time.monotonic()
        try:
            done = subprocess.run([PWSH or "pwsh", "-NoProfile", "-NonInteractive", "-Command",
                                    f"$ErrorActionPreference = 'Stop'; {load}. ./env.ps1"],
                                  cwd=self.dir, capture_output=True, text=True, timeout=bound)
        except subprocess.TimeoutExpired:
            return None, ""
        self.seconds = time.monotonic() - started
        return done.returncode, done.stdout + done.stderr

    def test_a_download_is_named_without_its_query_and_arrives(self):
        code, out = self.fetch("/tool.zip?sig=not-for-the-log")
        self.assertEqual(code, 0, out)
        self.assertIn(f"downloading {self.url}/tool.zip\n", out)
        self.assertNotIn("not-for-the-log", out)
        self.assertEqual((self.dir / "got").read_bytes(), b"0123456789")

    def test_a_server_that_never_answers_is_given_up(self):
        code, out = self.fetch("/silent/nim.zip")
        self.assertIsNotNone(code, "the request was never ended")
        self.assertNotEqual(code, 0, out)
        self.assertIn(f"downloading {self.url}/silent/nim.zip", out)

    def test_a_download_that_stops_half_way_is_given_up(self):
        code, out = self.fetch("/stalls/nim.zip")
        self.assertIsNotNone(code, "the request was never ended")
        self.assertNotEqual(code, 0, out)

    def test_control_without_the_limit_a_stalled_download_waits_on(self):
        self.assertIsNone(self.fetch("/stalls/nim.zip", limited=False, bound=15)[0])

    def test_the_toolchain_script_runs_env_ps1_of_the_working_directory(self):
        (self.dir / "env.ps1").write_text(f"Invoke-WebRequest -Uri '{self.url}/a.zip' -OutFile ./got\n")
        done = subprocess.run([PWSH or "pwsh", "-NoProfile", "-NonInteractive", "-File",
                                str(HERE / "prepare-windows-toolchain.ps1")],
                              cwd=self.dir, capture_output=True, text=True, timeout=60)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"downloading {self.url}/a.zip", done.stdout)
        self.assertTrue((self.dir / "got").exists())


if __name__ == "__main__":
    unittest.main()
