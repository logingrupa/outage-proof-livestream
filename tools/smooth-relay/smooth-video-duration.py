#!/usr/bin/env python3
"""Print how many seconds of video an MPEG-TS file holds behind a byte offset.

Usage: smooth-video-duration.py <file> <start offset>

The answer is last minus first program clock (PCR), so neither the upload speed nor the bitrate
matters, and only 1 MiB at each end is read. Prints 0 when no clock is found. A clock jump inside the
range gives a wrong, usually too long, answer.
"""
import os
import sys

PACKET_BYTES = 188
SYNC_BYTE = 0x47
SYNC_PACKETS = 5
WINDOW_BYTES = 1024 * 1024
CLOCK_HERTZ = 90000
CLOCK_MODULUS = 2 ** 33


def first_packet_position(data):
    """Return where packets start, or len(data): an offset can lie in the middle of a packet."""
    for position in range(min(PACKET_BYTES, len(data))):
        candidates = data[position:position + PACKET_BYTES * SYNC_PACKETS:PACKET_BYTES]
        if len(candidates) == SYNC_PACKETS and set(candidates) == {SYNC_BYTE}:
            return position
    return len(data)


def read_clocks(data):
    """Return (stream id, clock) for every packet that carries a program clock."""
    clocks = []
    for position in range(first_packet_position(data), len(data) - PACKET_BYTES + 1, PACKET_BYTES):
        packet = data[position:position + PACKET_BYTES]
        has_adaptation_field = packet[0] == SYNC_BYTE and packet[3] & 0x20 and packet[4] >= 7
        if not has_adaptation_field or not packet[5] & 0x10:
            continue
        stream_id = (packet[1] & 0x1F) << 8 | packet[2]
        clocks.append((stream_id, int.from_bytes(packet[6:11], "big") >> 7))
    return clocks


def read_window(video, position):
    video.seek(position)
    return video.read(WINDOW_BYTES)


def video_seconds(path, start_offset):
    with open(path, "rb") as video:
        size = os.fstat(video.fileno()).st_size
        first_clocks = read_clocks(read_window(video, start_offset))
        last_clocks = read_clocks(read_window(video, max(start_offset, size - WINDOW_BYTES)))
    if not first_clocks:
        return 0
    stream_id, first_clock = first_clocks[0]
    same_stream_clocks = [clock for candidate_id, clock in last_clocks if candidate_id == stream_id]
    if not same_stream_clocks:
        return 0
    return (same_stream_clocks[-1] - first_clock) % CLOCK_MODULUS // CLOCK_HERTZ


if __name__ == "__main__":
    print(video_seconds(sys.argv[1], int(sys.argv[2])))
