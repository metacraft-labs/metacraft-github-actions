#!/usr/bin/env python3
"""setup-reprobuild/install-windows-nim.ps1, alone and before env.ps1.

Real PowerShell, a real local server, and the Windows scripts of the Reprobuild
that pins/reprobuild.json names, read from GitHub (or from the checkout
REPROBUILD_CHECKOUT names). So a pin whose scripts this no longer fits fails
here.

Stand-ins, and why:
- the archive: a small zip with a PE header for nim.exe, whose checksum is
  written into the copy of the pin file. The version stays the pinned one.
- Get-NimCompilerVersion, which starts nim.exe: it reads the version from that
  file instead, so that the test runs on Linux too.
- ConvertTo-InstallRelativePath, outside Windows: it only knows paths with
  backslashes.
- the release's address, in a copy of the script: the local server. Another
  test holds the address in the real one.
- env.ps1: it calls the real Ensure-Nim, with a download that only leaves a
  note. A note means that env.ps1 had to go its own way.
"""

import hashlib
import http.server
import io
import json
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.request
import zipfile

HERE = pathlib.Path(__file__).resolve().parent
PWSH = shutil.which("pwsh")
RELEASE = "https://github.com/nim-lang/website/releases/download/downloads"
FILES = ("toolchain-utils.ps1", "ensure-nim.ps1", "toolchain-versions.env")
X64, ARM64 = 0x8664, 0xAA64


def pinned_scripts():
    checkout = os.environ.get("REPROBUILD_CHECKOUT")
    if checkout:
        return {f: (pathlib.Path(checkout) / "windows" / f).read_text(encoding="utf-8") for f in FILES}
    pin = json.loads((HERE.parent / "pins/reprobuild.json").read_text())
    base = f"https://raw.githubusercontent.com/{pin['owner']}/{pin['repo']}/{pin['rev']}/windows"
    result = {}
    for name in FILES:
        for attempt in range(3):
            try:
                with urllib.request.urlopen(f"{base}/{name}", timeout=30) as answer:
                    result[name] = answer.read().decode("utf-8")
                break
            except OSError:
                if attempt == 2:
                    raise
                time.sleep(3)
    return result


def nim_zip(version, machine=X64, says=None):
    exe = bytearray(0x100)
    exe[0:2] = b"MZ"
    exe[0x3C] = 0x80
    exe[0x80:0x84] = b"PE\0\0"
    exe[0x84:0x86] = machine.to_bytes(2, "little")
    exe += f"nim-version={says or version}\n".encode()
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as z:
        z.writestr(f"nim-{version}/bin/nim.exe", bytes(exe))
        z.writestr(f"nim-{version}/lib/system.nim", "")
    return data.getvalue()


class Server(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.asked.append(self.path)
        body = self.server.files.get(self.path)
        if body is None:
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.server.stalls and self.path.endswith(".zip"):
            self.wfile.write(body[:10])
            self.wfile.flush()
            self.server.released.wait(60)
            return
        self.wfile.write(body)

    def log_message(self, *_):
        pass


@unittest.skipIf(PWSH is None and os.environ.get("REQUIRE_PWSH") != "1", "no pwsh")
class InstallWindowsNim(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.scripts = pinned_scripts()
        cls.version = re.search(r"^NIM_VERSION=(\S+)", cls.scripts["toolchain-versions.env"], re.M)[1]

    def setUp(self):
        self.dir = pathlib.Path(tempfile.mkdtemp(prefix="install-windows-nim-"))
        self.addCleanup(shutil.rmtree, self.dir, True)
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Server)
        self.server.daemon_threads = True
        self.server.released = threading.Event()
        self.server.asked, self.server.files, self.server.stalls = [], {}, False
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.addCleanup(self.server.released.set)
        self.asset = f"nim-{self.version}_x64.zip"
        self.root = self.dir / "toolchains"
        self.prebuilt = self.root / "nim" / self.version / "prebuilt"
        self.nim = self.prebuilt / f"nim-{self.version}" / "bin/nim.exe"
        self.note = self.dir / "env-went-its-own-way"
        (self.dir / "temp").mkdir()
        self.action = self.dir / "action"
        self.action.mkdir()
        for name in ("prepare-windows-toolchain.ps1", "limit-downloads.ps1", "install-windows-nim.ps1"):
            shutil.copy(HERE / name, self.action / name)
        self.replace(self.action / "install-windows-nim.ps1", RELEASE,
                    f"http://127.0.0.1:{self.server.server_address[1]}")
        self.checkout = self.dir / "reprobuild"
        (self.checkout / "windows").mkdir(parents=True)
        for name, text in self.scripts.items():
            (self.checkout / "windows" / name).write_text(text, encoding="utf-8")
        with (self.checkout / "windows/ensure-nim.ps1").open("a", encoding="utf-8") as f:
            f.write("\nfunction Get-NimCompilerVersion { param([string]$NimExe)\n"
                    "  if ([IO.File]::ReadAllText($NimExe) -match 'nim-version=(\\S+)') { return $Matches[1] }\n"
                    "  throw 'no version' }\n")
            if os.name != "nt":
                f.write("function ConvertTo-InstallRelativePath { param([string]$AbsolutePath, [string]$Root)\n"
                        "  return [IO.Path]::GetRelativePath($Root, $AbsolutePath) }\n")
        (self.checkout / "env.ps1").write_text(
            ". ./windows/toolchain-utils.ps1\n. ./windows/ensure-nim.ps1\n"
            f"function Download-File {{ Set-Content -LiteralPath '{self.note}' -Value $args; throw 'its own way' }}\n"
            "$env:NIM_WINDOWS_SOURCE_MODE = 'prebuilt'\n"
            "try { Ensure-Nim -Root $env:WINDOWS_DIY_INSTALL_ROOT -Arch x64 "
            "-Toolchain (Read-KeyValueFile -Path ./windows/toolchain-versions.env) } "
            "catch { Write-Host \"env.ps1: $($_.Exception.Message)\" }\n", encoding="utf-8")
        self.serve(nim_zip(self.version))

    def replace(self, path, old, new):
        text = path.read_text(encoding="utf-8")
        self.assertEqual(text.count(old), 1, old)
        path.write_text(text.replace(old, new), encoding="utf-8")

    def serve(self, archive, pinned=None):
        """The server's archive, and the one the pin file names."""
        self.sha = hashlib.sha256(pinned or archive).hexdigest()
        self.server.files = {f"/{self.asset}": archive,
                            f"/{self.asset}.sha256": f"{self.sha}  {self.asset}\n".encode()}
        env = self.checkout / "windows/toolchain-versions.env"
        text, count = re.subn(r"(?m)^NIM_WIN_X64_SHA256=\S+", f"NIM_WIN_X64_SHA256={self.sha}",
                              env.read_text(encoding="utf-8"))
        self.assertEqual(count, 1)
        env.write_text(text, encoding="utf-8")

    def run_script(self, *command, **extra):
        self.server.asked.clear()
        env = {k: v for k, v in os.environ.items()
              if not k.upper().startswith(("WINDOWS_DIY_", "NIM_WINDOWS_"))}
        env.update(WINDOWS_DIY_ARCH_OVERRIDE="x64", TEMP=str(self.dir / "temp"), TMP=str(self.dir / "temp"))
        env.update(extra)
        done = subprocess.run([PWSH or "pwsh", "-NoProfile", "-NonInteractive", *command], env=env,
                              cwd=self.checkout, capture_output=True, text=True, timeout=120)
        self.out = done.stdout + done.stderr
        self.assertEqual(done.returncode, 0, self.out)
        return self.out

    def prepare(self, **extra):
        """As the action does it: this script, then env.ps1."""
        return self.run_script("-File", str(self.action / "prepare-windows-toolchain.ps1"),
                               **{"WINDOWS_DIY_INSTALL_ROOT": str(self.root), **extra})

    def assert_refused(self, why, unpacked=False):
        """Nothing installed, one line that says why, and env.ps1's own way."""
        self.assertNotIn("Installed Nim", self.out)
        self.assertFalse((self.prebuilt / "nim.source").exists(), self.out)
        self.assertEqual(self.prebuilt.exists() and any(self.prebuilt.rglob("*")), unpacked, self.out)
        lines = [l for l in self.out.splitlines() if "Installing Nim from its GitHub release did not finish" in l]
        self.assertEqual(len(lines), 1, self.out)
        self.assertRegex(lines[0], why)
        self.assertNotIn("WARNING", self.out.split(lines[0])[0].replace("WINDOWS_DIY_ARCH_OVERRIDE", ""))
        self.assertTrue(self.note.exists(), self.out)
        self.assertEqual(list((self.dir / "temp").glob("*.zip*")), [])

    def forget_the_install_files(self):
        left = list((self.root / "nim" / self.version).glob("nim.install.*"))
        self.assertEqual(len(left), 2, self.out)
        for path in left:
            path.unlink()

    def test_a_missing_nim_is_installed_and_env_ps1_accepts_it(self):
        self.prepare()
        self.assertTrue(self.nim.exists(), self.out)
        self.assertEqual((self.prebuilt / "nim.version").read_text().strip(), self.version)
        self.assertEqual((self.prebuilt / "nim.archive.sha256").read_text().strip(), self.sha)
        self.assertEqual((self.prebuilt / "nim.source").read_text().strip(),
                        f"prebuilt|asset={self.asset}|sha256={self.sha}")
        self.assertEqual(self.server.asked, [f"/{self.asset}", f"/{self.asset}.sha256"])
        self.assertNotIn("did not finish", self.out)
        self.assertTrue((self.root / "nim" / self.version / "nim.install.meta").exists(), self.out)
        self.assertFalse(self.note.exists(), self.out)
        self.assertEqual(list((self.dir / "temp").glob("*.zip*")), [])

    def test_the_three_files_alone_are_enough_for_env_ps1(self):
        self.prepare()
        self.forget_the_install_files()
        self.prepare()
        self.assertEqual(self.server.asked, [])
        self.assertNotIn("did not finish", self.out)
        self.assertFalse(self.note.exists(), self.out)

    def test_a_fitting_installation_is_left_alone(self):
        self.prepare()
        before = {p: p.stat().st_mtime_ns for p in self.root.rglob("*") if p.is_file()}
        self.prepare()
        self.assertEqual(self.server.asked, [])
        after = {p: p.stat().st_mtime_ns for p in self.prebuilt.rglob("*") if p.is_file()}
        self.assertEqual(after, {p: t for p, t in before.items() if p in after})
        self.assertGreaterEqual(len(after), 5)

    def test_an_installation_that_does_not_fit_is_replaced(self):
        self.prepare()
        (self.prebuilt / "nim.archive.sha256").write_text("0" * 64 + "\n")
        self.forget_the_install_files()
        self.prepare()
        self.assertEqual((self.prebuilt / "nim.archive.sha256").read_text().strip(), self.sha)
        self.assertEqual(self.server.asked[0], f"/{self.asset}")

    def test_a_wrong_checksum_installs_nothing(self):
        self.serve(nim_zip(self.version, says="9.9.9"), pinned=nim_zip(self.version))
        self.prepare()
        self.assert_refused("Checksum mismatch")

    def test_an_address_that_has_no_such_file(self):
        self.server.files.clear()
        self.prepare()
        self.assert_refused("404")

    def test_a_server_that_stops_half_way_is_given_up(self):
        self.server.stalls = True
        self.replace(self.action / "install-windows-nim.ps1", "-TimeoutSeconds 180", "-TimeoutSeconds 2")
        started = time.monotonic()
        self.prepare()
        self.assertLess(time.monotonic() - started, 50)
        self.assert_refused("deadline exceeded after 2 seconds")

    def test_a_failed_download_leaves_another_jobs_unpacking_alone(self):
        self.nim.parent.mkdir(parents=True)
        self.nim.write_text("half")
        self.server.files.clear()
        self.prepare()
        self.assertIn("did not finish", self.out)
        self.assertEqual(self.nim.read_text(), "half")

    def test_a_failure_after_the_download_leaves_another_jobs_unpacking_alone(self):
        self.nim.parent.mkdir(parents=True)
        self.nim.write_text("half")
        del self.server.files[f"/{self.asset}.sha256"]
        self.prepare()
        self.assertEqual(self.server.asked, [f"/{self.asset}", f"/{self.asset}.sha256"])
        self.assertIn("did not finish", self.out)
        self.assertEqual(self.nim.read_text(), "half")

    def test_a_program_for_another_machine_is_refused_and_replaced_later(self):
        self.serve(nim_zip(self.version, machine=ARM64))
        self.prepare()
        self.assert_refused("machine 0xAA64", unpacked=True)
        left = self.prebuilt / "left-by-the-first-run"
        left.write_text("")
        self.serve(nim_zip(self.version))
        self.note.unlink()
        self.prepare()
        self.assertTrue((self.prebuilt / "nim.source").exists(), self.out)
        self.assertFalse(left.exists())
        self.assertFalse(self.note.exists(), self.out)

    def test_a_reprobuild_without_these_scripts_goes_on(self):
        (self.checkout / "windows/ensure-nim.ps1").unlink()
        (self.checkout / "env.ps1").write_text(f"Set-Content -LiteralPath '{self.note}' -Value x\n")
        self.prepare()
        self.assert_refused("ensure-nim.ps1")

    def test_it_stays_away_where_env_ps1_installs_no_prebuilt_x64_nim(self):
        for name, value in (("WINDOWS_DIY_ARCH_OVERRIDE", "arm64"), ("WINDOWS_DIY_SKIP_NIM", "1"),
                            ("WINDOWS_DIY_SYNC", "0"), ("NIM_WINDOWS_SOURCE_MODE", "source")):
            with self.subTest(name):
                self.run_script("-File", str(self.action / "install-windows-nim.ps1"),
                                **{"WINDOWS_DIY_INSTALL_ROOT": str(self.root), name: value})
                self.assertEqual(self.server.asked, [])
                self.assertFalse(self.root.exists())

    def test_alone_with_both_folders_named(self):
        elsewhere = self.dir / "empty"
        self.run_script("-File", str(self.action / "install-windows-nim.ps1"),
                        "-ReprobuildSource", str(self.checkout), "-ToolchainRoot", str(elsewhere),
                        WINDOWS_DIY_INSTALL_ROOT=str(self.root))
        self.assertTrue((elsewhere / "nim" / self.version / "prebuilt/nim.source").exists(), self.out)
        self.assertFalse(self.root.exists())

    def test_it_leaves_the_callers_functions_and_variables_alone(self):
        for mode in ("", " Prebuilt "):
            with self.subTest(mode):
                shutil.rmtree(self.root, True)
                given = {"NIM_WINDOWS_SOURCE_MODE": mode} if mode else {}
                out = self.run_script("-Command", f"& '{self.action}/install-windows-nim.ps1'; "
                                      "\"mode=[$env:NIM_WINDOWS_SOURCE_MODE] "
                                      "function=[$(Test-Path function:Download-File)] $WarningPreference\"",
                                      WINDOWS_DIY_INSTALL_ROOT=str(self.root), **given)
                self.assertTrue(self.nim.exists(), out)
                self.assertIn(f"mode=[{mode}] function=[False] Continue", out)

    def test_control_without_it_env_ps1_goes_its_own_way(self):
        (self.action / "install-windows-nim.ps1").write_text("")
        self.prepare()
        self.assertTrue(self.note.exists(), self.out)
        self.assertFalse(self.nim.exists())

    def test_no_version_and_no_checksum_of_our_own(self):
        text = (HERE / "install-windows-nim.ps1").read_text(encoding="utf-8")
        self.assertEqual(re.findall(r"[0-9a-fA-F]{40,}|\d+\.\d+\.\d+", text), [])
        self.assertEqual(re.findall(r"https?://[^'\s]+", text), [RELEASE])


if __name__ == "__main__":
    unittest.main()
