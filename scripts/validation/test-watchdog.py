"""Run a test batch in its own process group and stop its children on timeout."""

import os
import signal
import subprocess
import sys
import time


def stop_group(process):
    # Keep the leader unreaped until both signals have been sent. Its PID cannot
    # be reused while we still need it to address the process group.
    try:
        os.killpg(process.pid, signal.SIGTERM)
        time.sleep(0.25)
        os.killpg(process.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    process.wait()


def main(seconds, command):
    # Record interrupts during launch. Once cleanup starts, another Ctrl-C
    # must not interrupt the grace period and leave TERM-resistant writers.
    status = 0
    waiting = False

    def interrupted(signum, _frame):
        nonlocal status
        if not status:
            status = 128 + signum
            if waiting:
                raise SystemExit(status)

    for signum in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(signum, interrupted)

    try:
        child = subprocess.Popen(command, start_new_session=True)
    except OSError as exc:
        sys.exit(f"error: exec {command[0]}: {exc}")

    try:
        waiting = True
        return status or child.wait(timeout=seconds)
    except subprocess.TimeoutExpired:
        print(f"error: test timeout after {seconds}s", file=sys.stderr)
        return 124
    finally:
        waiting = False
        if child.returncode is None:
            stop_group(child)


if __name__ == "__main__":
    sys.exit(main(int(sys.argv[1]), sys.argv[2:]))
