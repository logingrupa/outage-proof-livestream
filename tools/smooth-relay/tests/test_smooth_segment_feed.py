"""Unit tests for smooth-segment-feed.py. Run: python3 tests/test_smooth_segment_feed.py"""
import importlib.util
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

sys.dont_write_bytecode = True
SCRIPT_PATH = Path(__file__).resolve().parent.parent / "smooth-segment-feed.py"
specification = importlib.util.spec_from_file_location("smooth_segment_feed", SCRIPT_PATH)
feed_module = importlib.util.module_from_spec(specification)
specification.loader.exec_module(feed_module)


class SegmentFeedTests(unittest.TestCase):
    def start_feed(self, data, position):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.path = Path(scratch.name) / "segment.ts"
        self.path.write_bytes(data)
        self.output, self.positions, self.is_closed = bytearray(), [], False
        thread = threading.Thread(target=self.run_feed, args=(position,))
        thread.start()
        self.addCleanup(self.stop_feed, thread)

    def run_feed(self, position):
        try:
            feed_module.feed(self.path, position, self.write, self.positions.append)
        except BrokenPipeError:
            pass

    def write(self, data):
        if self.is_closed:
            raise BrokenPipeError
        accepted = data[:3]  # a pipe may take less than it is offered
        self.output += accepted
        return len(accepted)

    def stop_feed(self, thread):
        self.is_closed = True
        self.append(b"x")
        thread.join(5)
        self.assertFalse(thread.is_alive())

    def append(self, data):
        with open(self.path, "ab") as segment:
            segment.write(data)

    def expect(self, output, position):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and self.positions[-1:] != [position]:
            time.sleep(0.01)
        self.assertEqual((bytes(self.output), self.positions[-1:]), (output, [position]))

    def test_follows_a_growing_file_from_an_offset(self):
        self.start_feed(b"0123456789", 4)
        self.expect(b"456789", 10)
        self.append(b"abc")
        self.expect(b"456789abc", 13)

    def test_cut_file_never_starts_again_at_the_beginning(self):
        self.start_feed(b"0123456789", 8)
        self.expect(b"89", 10)
        with open(self.path, "r+b") as segment:
            segment.truncate(5)
        time.sleep(0.4)
        self.append(b"56789ab")
        self.expect(b"89ab", 12)

    def test_waits_at_an_offset_beyond_the_file(self):
        self.start_feed(b"0123", 6)
        time.sleep(0.3)
        self.assertEqual(bytes(self.output), b"")
        self.append(b"4567")
        self.expect(b"67", 8)


if __name__ == "__main__":
    unittest.main()
