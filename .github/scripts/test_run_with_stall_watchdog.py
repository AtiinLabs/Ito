import io
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import run_with_stall_watchdog as watchdog  # noqa: E402


class RunWithStallWatchdogTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.log = Path(self.directory.name) / "run.log"

    def tearDown(self):
        self.directory.cleanup()

    def test_a_command_that_finishes_keeps_its_status_and_output(self):
        stalls = []
        console = io.BytesIO()
        status = watchdog.run(
            [sys.executable, "-c", "print('first'); print('second'); raise SystemExit(3)"],
            stall_seconds=30, log_path=self.log, on_stall=lambda: stalls.append(1), stdout=console,
            poll_seconds=0.05,
        )
        self.assertEqual(status, 3)
        self.assertEqual(stalls, [])
        self.assertEqual(self.log.read_bytes(), b"first\nsecond\n")
        self.assertEqual(console.getvalue(), b"first\nsecond\n")

    def test_a_silent_command_is_sampled_stopped_and_reported(self):
        stalls = []
        console = io.BytesIO()
        started = time.monotonic()
        status = watchdog.run(
            [sys.executable, "-c", "import time; print('started', flush=True); time.sleep(60)"],
            stall_seconds=1, log_path=self.log, on_stall=lambda: stalls.append(1), stdout=console,
            poll_seconds=0.05,
        )
        self.assertEqual(status, watchdog.STALL_EXIT_CODE)
        self.assertEqual(stalls, [1])
        self.assertLess(time.monotonic() - started, 20)
        self.assertIn(b"started\n", self.log.read_bytes())
        self.assertIn(b"::error::No output for", console.getvalue())

    def test_a_slow_start_gets_the_startup_grace_before_the_ready_line(self):
        stalls = []
        status = watchdog.run(
            [sys.executable, "-c",
             "import time; print('header', flush=True); time.sleep(1.5); "
             "print(\"Test Suite 'All tests' started\", flush=True)"],
            stall_seconds=0.5, log_path=self.log, on_stall=lambda: stalls.append(1), stdout=io.BytesIO(),
            poll_seconds=0.05, startup_seconds=10, ready_pattern=r"Test Suite '.*' started",
        )
        self.assertEqual(status, 0)
        self.assertEqual(stalls, [])

    def test_silence_after_the_ready_line_stalls_at_the_normal_limit(self):
        stalls = []
        started = time.monotonic()
        status = watchdog.run(
            [sys.executable, "-c",
             "import time; print(\"Test Suite 'All tests' started\", flush=True); time.sleep(60)"],
            stall_seconds=1, log_path=self.log, on_stall=lambda: stalls.append(1), stdout=io.BytesIO(),
            poll_seconds=0.05, startup_seconds=30, ready_pattern=r"Test Suite '.*' started",
        )
        self.assertEqual(status, watchdog.STALL_EXIT_CODE)
        self.assertEqual(stalls, [1])
        self.assertLess(time.monotonic() - started, 20)

    def test_a_start_that_never_becomes_ready_stalls_after_the_startup_grace(self):
        stalls = []
        started = time.monotonic()
        status = watchdog.run(
            [sys.executable, "-c", "import time; print('header', flush=True); time.sleep(60)"],
            stall_seconds=0.5, log_path=self.log, on_stall=lambda: stalls.append(1), stdout=io.BytesIO(),
            poll_seconds=0.05, startup_seconds=2, ready_pattern=r"Test Suite '.*' started",
        )
        self.assertEqual(status, watchdog.STALL_EXIT_CODE)
        self.assertEqual(stalls, [1])
        self.assertGreaterEqual(time.monotonic() - started, 2)

    def test_steady_output_is_not_a_stall(self):
        stalls = []
        status = watchdog.run(
            [sys.executable, "-c", "import time\nfor i in range(6):\n    print(i, flush=True); time.sleep(0.2)"],
            stall_seconds=5, log_path=self.log, on_stall=lambda: stalls.append(1), stdout=io.BytesIO(),
            poll_seconds=0.05,
        )
        self.assertEqual(status, 0)
        self.assertEqual(stalls, [])

    def test_a_failed_sample_still_stops_the_hung_command(self):
        def failing_sample():
            raise OSError("sample is unavailable")

        console = io.BytesIO()
        status = watchdog.run(
            [sys.executable, "-c", "import time; time.sleep(60)"],
            stall_seconds=1, log_path=self.log, on_stall=failing_sample, stdout=console, poll_seconds=0.05,
        )
        self.assertEqual(status, watchdog.STALL_EXIT_CODE)
        self.assertIn(b"Could not sample the hung processes", console.getvalue())

    def test_a_signal_to_the_watchdog_stops_the_command_too(self):
        script = Path(__file__).resolve().parent / "run_with_stall_watchdog.py"
        child = "import os, time; print(os.getpid(), flush=True); time.sleep(60)"
        process = subprocess.Popen(
            [sys.executable, str(script), "--stall-seconds", "60", "--log", str(self.log),
             "--", sys.executable, "-c", child],
            stdout=subprocess.PIPE,
        )
        child_pid = int(process.stdout.readline())
        process.send_signal(signal.SIGTERM)
        self.assertEqual(process.wait(timeout=20), 128 + signal.SIGTERM)
        process.stdout.close()
        with self.assertRaises(ProcessLookupError):
            os.kill(child_pid, 0)


if __name__ == "__main__":
    unittest.main()
