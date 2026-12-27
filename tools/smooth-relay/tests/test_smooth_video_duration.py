"""Unit tests for smooth-video-duration.py. Run: python3 tests/test_smooth_video_duration.py"""
import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
SCRIPT_PATH = Path(__file__).resolve().parent.parent / "smooth-video-duration.py"
specification = importlib.util.spec_from_file_location("smooth_video_duration", SCRIPT_PATH)
duration_module = importlib.util.module_from_spec(specification)
specification.loader.exec_module(duration_module)

PACKETS_PER_SECOND = 20


def packet(clock=None, stream_id=256):
    header = bytes([0x47, stream_id >> 8, stream_id & 0xFF])
    if clock is None:
        return header + b"\x10" + b"\xff" * 184
    return header + b"\x30\x07\x10" + (clock % 2 ** 33 << 7 | 0x7E).to_bytes(5, "big") + b"\x00" + b"\xff" * 176


def stream(seconds, first_clock=0):
    """One clock and nineteen plain packets per second."""
    return b"".join(packet(first_clock + second * 90000) + packet() * (PACKETS_PER_SECOND - 1)
                    for second in range(seconds + 1))


class VideoDurationTests(unittest.TestCase):
    def seconds(self, data, start_offset=0):
        with tempfile.TemporaryDirectory() as scratch:
            path = Path(scratch) / "video.ts"
            path.write_bytes(data)
            return duration_module.video_seconds(path, start_offset)

    def test_duration_over_more_than_both_windows(self):
        self.assertEqual(self.seconds(stream(700)), 700)

    def test_duration_from_an_unaligned_offset(self):
        self.assertEqual(self.seconds(stream(300), 100 * PACKETS_PER_SECOND * 188 - 50), 200)

    def test_clock_wrap(self):
        self.assertEqual(self.seconds(stream(240, 2 ** 33 - 90000 * 10)), 240)

    def test_clocks_of_another_stream_are_ignored(self):
        self.assertEqual(self.seconds(stream(5) + packet(90000 * 999, stream_id=300)), 5)

    def test_no_clock_means_zero(self):
        for data in (b"", b"\x47", packet() * 50, b"\x00" * 5000):
            self.assertEqual(self.seconds(data), 0)

    def test_offset_beyond_the_file_means_zero(self):
        self.assertEqual(self.seconds(stream(5), 10 ** 9), 0)


if __name__ == "__main__":
    unittest.main()
