#!/usr/bin/env python3
"""Stop supervisord when any managed program enters FATAL so Railway restarts the container."""

import os
import signal
import sys
from pathlib import Path

FATAL_MARKER = Path("/tmp/supervisor-fatal")


def read_event():
    header_line = sys.stdin.readline()
    if not header_line:
        return None, ""
    headers = dict(item.split(":", 1) for item in header_line.strip().split())
    payload = sys.stdin.read(int(headers.get("len", "0")))
    return headers, payload


def main():
    while True:
        sys.stdout.write("READY\n")
        sys.stdout.flush()

        headers, payload = read_event()
        if headers is None:
            break

        if headers.get("eventname") == "PROCESS_STATE_FATAL":
            sys.stderr.write(f"fatal_exit: stopping supervisord after fatal event: {payload}\n")
            sys.stderr.flush()
            FATAL_MARKER.write_text(payload)
            os.kill(os.getppid(), signal.SIGTERM)

        sys.stdout.write("RESULT 2\nOK")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
