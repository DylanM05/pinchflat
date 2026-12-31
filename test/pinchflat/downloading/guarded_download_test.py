"""Linux-only integration checks for the real controller pipe."""
import os
import runpy
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import Mock, call

controller = Path(__file__).resolve().parents[3] / "priv" / "guarded_download.py"


def send(proc, message):
    proc.stdin.write(struct.pack(">I", len(message)) + message)
    proc.stdin.flush()


def grant(proc, number, seconds=2):
    send(proc, f"{number} {int((time.time() + seconds) * 1000)}".encode())


class Controller(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.pid = self.root / "pid"

    def launch(self, command):
        proc = subprocess.Popen([sys.executable, controller, "merge", "bash", "-c", command],
                                cwd=self.root, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.addCleanup(lambda: proc.communicate(timeout=5) if proc.returncode is None else None)
        self.assertEqual(proc.stdout.read(5), b"\x00\x00\x00\x01F")
        send(proc, b"F")
        self.assertEqual(proc.stdout.read(5), b"\x00\x00\x00\x01R")
        return proc

    def wait_for_pid(self):
        for _ in range(200):
            if self.pid.exists() and self.pid.read_text().strip():
                return Path("/proc") / self.pid.read_text().strip()
            time.sleep(0.01)
        self.fail("writer never started")

    def test_stale_permission_and_expiry(self):
        proc = self.launch("echo $$ > pid; while true; do echo x >> data; sleep .01; done")
        grant(proc, 2, -1)
        grant(proc, 1)
        time.sleep(0.2)
        self.assertFalse(self.pid.exists())
        grant(proc, 3, 0.4)
        pid = self.wait_for_pid()
        time.sleep(0.6)
        data = self.root / "data"
        size = data.stat().st_size
        time.sleep(0.2)
        self.assertEqual(size, data.stat().st_size)
        send(proc, b"\n")
        proc.communicate(timeout=5)
        self.assertFalse(pid.exists())

    def test_cancel_without_reading_output(self):
        proc = self.launch("trap '' TERM; echo $$ > pid; exec yes")
        grant(proc, 1)
        pid = self.wait_for_pid()
        time.sleep(0.2)
        send(proc, b"\n")
        for _ in range(300):
            if not pid.exists():
                break
            time.sleep(0.01)
        self.assertFalse(pid.exists())

        output, _ = proc.communicate(timeout=5)
        while output:
            size = struct.unpack(">I", output[:4])[0]
            packet = output[4:4 + size]
            self.assertEqual(len(packet), size)
            output = output[4 + size:]
        self.assertEqual(packet, b"X")

    def test_buffered_revoke_and_stopped_cancel(self):
        proc = self.launch("trap '' TERM; echo $$ > pid; while true; do echo x >> data; sleep .01; done")
        good = f"1 {int((time.time() + 2) * 1000)}".encode()
        proc.stdin.write(struct.pack(">I", len(good)) + good + b"\x00\x00\x00\x032 0")
        proc.stdin.flush()
        self.assertEqual(proc.stdout.read(6), b"\x00\x00\x00\x02A2")
        self.assertFalse(self.pid.exists())
        grant(proc, 3)
        self.wait_for_pid()
        time.sleep(0.2)
        grant(proc, 4, -1)
        time.sleep(0.2)
        data = self.root / "data"
        size = data.stat().st_size
        send(proc, b"\n")
        proc.communicate(timeout=5)
        self.assertEqual(size, data.stat().st_size)

    def test_controller_death_stops_descendants(self):
        proc = self.launch("(while true; do echo x >> data; sleep .01; done) & echo $! > pid; wait")
        grant(proc, 1)
        child = self.wait_for_pid()
        time.sleep(0.2)
        proc.kill()
        proc.communicate(timeout=5)
        data = self.root / "data"
        size = data.stat().st_size
        self.assertGreater(size, 0)
        time.sleep(0.3)
        self.assertEqual(size, data.stat().st_size)
        if child.exists():
            try:
                self.assertIn("Z", (child / "stat").read_text().split()[2])
            except FileNotFoundError:
                pass

    def test_no_child_failures_confirm_cleanup(self):
        for operation in ("pipe", "fork"):
            module = runpy.run_path(str(controller))
            main = module["main"]
            api = Mock()
            api.read.return_value = module["frame"](b"F")
            api.pipe.return_value = (3, 4)
            getattr(api, operation).side_effect = OSError("limit reached")
            libc = Mock()
            libc.CDLL.return_value.prctl.return_value = 0
            main.__globals__.update(os=api, ctypes=libc)
            self.assertEqual(main(), 1)
            self.assertEqual(api.write.call_args_list, [
                call(1, module["frame"](b"F")), call(1, module["frame"](b"X"))
            ])

    def test_launcher_exits_first(self):
        proc = self.launch("sleep 60 & echo $! > pid; exit 17")
        grant(proc, 1)
        pid = self.wait_for_pid()
        proc.wait(timeout=5)
        output, _ = proc.communicate(timeout=5)
        self.assertEqual(proc.returncode, 17)
        self.assertTrue(output.endswith(b"\x00\x00\x00\x01X"))
        self.assertFalse(pid.exists())


if __name__ == "__main__":
    unittest.main()
