#!/usr/bin/env python3
"""Runs a command, mirroring its output to stdout and a log, and stops it when it goes silent.

A test run that prints nothing for --stall-seconds is treated as hung: each process whose
command line matches --sample-pattern is sampled with macOS `sample` into --samples-dir, the
command's process group is terminated, and the script exits 124. Otherwise it exits with the
command's own status.

    run_with_stall_watchdog.py --stall-seconds 300 --log test.log \
        --sample-pattern '/Ito\\.app/Ito( |$)' --samples-dir stall-samples -- xcodebuild ...
"""

from __future__ import annotations

import argparse
import os
import signal
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import BinaryIO, Callable

STALL_EXIT_CODE = 124
TERMINATE_GRACE_SECONDS = 30
# The runner follows a cancellation's SIGINT with SIGTERM and then SIGKILL within seconds.
SIGNAL_GRACE_SECONDS = 5


def _mirror(source: BinaryIO, sinks: list[BinaryIO], on_output: Callable[[], None]) -> None:
    try:
        for line in iter(source.readline, b""):
            on_output()
            for sink in sinks:
                sink.write(line)
                sink.flush()
    except (ValueError, OSError):
        # The log closed after a stall while a straggler still held the pipe.
        pass


def _terminate_group(process: subprocess.Popen, grace_seconds: float = TERMINATE_GRACE_SECONDS) -> None:
    try:
        os.killpg(process.pid, signal.SIGTERM)
        process.wait(timeout=grace_seconds)
    except ProcessLookupError:
        return
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        process.wait()


def sample_matching_processes(pattern: str, samples_dir: Path) -> list[Path]:
    """Samples each process matching `pattern` (pgrep -f) for 10 seconds; returns the files written."""
    found = subprocess.run(["pgrep", "-f", pattern], capture_output=True, text=True, check=False)
    samples_dir.mkdir(parents=True, exist_ok=True)
    written = []
    for pid in found.stdout.split():
        destination = samples_dir / f"sample-{pid}.txt"
        subprocess.run(["sample", pid, "10", "-file", str(destination)], capture_output=True, check=False)
        if destination.exists():
            written.append(destination)
    return written


def run(
    command: list[str],
    stall_seconds: float,
    log_path: Path,
    on_stall: Callable[[], None],
    stdout: BinaryIO | None = None,
    poll_seconds: float = 1.0,
) -> int:
    """Runs `command` until it exits or prints nothing for `stall_seconds`; returns its exit status."""
    console = stdout if stdout is not None else sys.stdout.buffer
    last_output = time.monotonic()
    lock = threading.Lock()

    def touch() -> None:
        nonlocal last_output
        with lock:
            last_output = time.monotonic()

    with open(log_path, "wb") as log:
        process = subprocess.Popen(
            command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True
        )
        # The command runs in its own process group, so a step timeout or a cancelled run, which
        # signals only this process, must be passed on or xcodebuild outlives the step.
        def forward(signum: int, _frame: object) -> None:
            _terminate_group(process, grace_seconds=SIGNAL_GRACE_SECONDS)
            raise SystemExit(128 + signum)

        previous = {}
        if threading.current_thread() is threading.main_thread():
            previous = {sig: signal.signal(sig, forward) for sig in (signal.SIGTERM, signal.SIGINT)}
        try:
            reader = threading.Thread(target=_mirror, args=(process.stdout, [console, log], touch), daemon=True)
            reader.start()
            while process.poll() is None:
                time.sleep(poll_seconds)
                with lock:
                    silent = time.monotonic() - last_output
                if silent >= stall_seconds and process.poll() is None:
                    message = f"::error::No output for {int(silent)} seconds; stopping the hung command."
                    console.write((message + "\n").encode())
                    console.flush()
                    try:
                        on_stall()
                    except Exception as error:  # Sampling is best effort; stopping the run is not.
                        console.write(f"Could not sample the hung processes: {error!r}\n".encode())
                        console.flush()
                    finally:
                        _terminate_group(process)
                    reader.join(timeout=5)
                    return STALL_EXIT_CODE
            reader.join()
            return process.returncode
        finally:
            for sig, handler in previous.items():
                signal.signal(sig, handler)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--stall-seconds", type=float, required=True)
    parser.add_argument("--log", type=Path, required=True)
    parser.add_argument("--sample-pattern", help="pgrep -f pattern of processes to sample on a stall")
    parser.add_argument("--samples-dir", type=Path, default=Path("stall-samples"))
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if not command:
        parser.error("a command is required after --")

    def on_stall() -> None:
        if args.sample_pattern:
            for path in sample_matching_processes(args.sample_pattern, args.samples_dir):
                print(f"Saved a stack sample to {path}", flush=True)

    return run(command, args.stall_seconds, args.log, on_stall)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
