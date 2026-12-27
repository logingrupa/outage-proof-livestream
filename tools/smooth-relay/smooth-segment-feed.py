#!/usr/bin/env python3
"""Write a growing segment to stdout from a byte offset, forever.

Usage: smooth-segment-feed.py <file> <offset>

Prints the position after the last written byte to stderr, every second and whenever the end of the
file is reached. Never seeks: when the receiver cuts unconfirmed bytes off after a disk error, this
waits until the PC has sent them again. `tail -F` starts again at byte 0 in that case.
"""
import os
import sys
import time

CHUNK_BYTES = 64 * 1024
IDLE_SECONDS = 0.1
REPORT_SECONDS = 1


def feed(path, position, write, report):
    reported_position = position
    reported_at = time.monotonic()
    with open(path, "rb", buffering=0) as segment:
        segment.seek(position)
        while True:
            remaining = data = segment.read(CHUNK_BYTES)
            while remaining:
                remaining = remaining[write(remaining):]
            position += len(data)
            is_due = not data or time.monotonic() - reported_at >= REPORT_SECONDS
            if is_due and position != reported_position:
                report(position)
                reported_position = position
                reported_at = time.monotonic()
            if not data:
                time.sleep(IDLE_SECONDS)


if __name__ == "__main__":
    try:
        feed(sys.argv[1], int(sys.argv[2]), lambda data: os.write(1, data),
             lambda position: print(position, file=sys.stderr, flush=True))
    except BrokenPipeError:
        sys.exit(1)  # ffmpeg is gone; the reader reports it
