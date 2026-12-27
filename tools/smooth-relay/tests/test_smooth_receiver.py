"""Unit tests for smooth-receiver.py on loopback with a random port.

Run: python3 tests/test_smooth_receiver.py
"""
import contextlib
import errno
import hashlib
import importlib.util
import os
import random
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
RECEIVER_PATH = Path(__file__).resolve().parent.parent / "smooth-receiver.py"
FIRST_ID = "20261227-080000-0a1b2c3d-00000000000000"
SECOND_ID = "20261227-090000-0a1b2c3d-00000000000000"


def load_receiver():
    specification = importlib.util.spec_from_file_location("smooth_receiver", RECEIVER_PATH)
    module = importlib.util.module_from_spec(specification)
    specification.loader.exec_module(module)
    if os.name != "posix":
        module.sync_directory = lambda directory: None  # Windows cannot open a directory
    return module


receiver_module = load_receiver()


class Client:
    """A blocking test client."""

    def __init__(self, port, first_line=None):
        self.socket = socket.create_connection(("127.0.0.1", port), timeout=5)
        self.lines = self.socket.makefile("rb")
        if first_line is not None:
            self.send(f"{first_line}\n".encode())

    def send(self, data):
        self.socket.sendall(data)

    def read_line(self):
        return self.lines.readline().decode().rstrip("\n")

    def wait_for_confirmed(self, size):
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            word, confirmed, *_ = self.read_line().split()
            if word == "ACK" and int(confirmed) == size:
                return
        raise AssertionError(f"{size} bytes were never confirmed")

    def is_closed_by_peer(self):
        with contextlib.suppress(ConnectionError):
            while self.socket.recv(4096):
                pass
        return True

    def close(self):
        self.lines.close()
        self.socket.close()


class ReceiverTestCase(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        root = Path(scratch.name)
        self.sessions, self.offsets, self.states = root / "sessions", root / "offsets", root / "states"
        self.offsets.mkdir()
        self.states.mkdir()
        for name, value in (("ACK_INTERVAL_SECONDS", 0.05), ("REQUEST_TIMEOUT_SECONDS", 0.5), ("log", lambda text: None)):
            patcher = mock.patch.object(receiver_module, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)

        self.store = receiver_module.SegmentStore(self.sessions)
        self.report = receiver_module.ChannelReport(["lv", "ru"], self.store, self.offsets, self.states)
        listener = socket.create_server(("127.0.0.1", 0))
        self.port = listener.getsockname()[1]
        self.receiver = receiver_module.Receiver(listener, self.store, self.report)
        self.stopping = threading.Event()
        self.thread = threading.Thread(target=self._serve)
        self.thread.start()
        self.addCleanup(self._stop_serving)

    def _serve(self):
        while not self.stopping.is_set():
            self.receiver.run_once()
        self.receiver.close()

    def _stop_serving(self):
        self.stopping.set()
        self.thread.join(5)
        self.assertFalse(self.thread.is_alive())

    def connect(self, first_line=None):
        client = Client(self.port, first_line)
        self.addCleanup(client.close)
        return client

    def ask(self, request):
        return self.connect(request).read_line()

    def upload(self, segment_id, expected_offset=0):
        client = self.connect(f"HELLO 1 {segment_id}")
        self.assertEqual(client.read_line(), f"OFFSET {expected_offset}")
        return client

    def upload_confirmed(self, segment_id, data):
        client = self.upload(segment_id)
        client.send(data)
        client.wait_for_confirmed(len(data))
        return client

    def video(self, segment_id):
        return self.store.video_path(segment_id).read_bytes()

    def has_marker(self, segment_id, marker):
        return self.store.marker_path(segment_id, marker).exists()


class RequestTests(ReceiverTestCase):
    def test_first_line_may_arrive_in_pieces(self):
        client = self.connect()
        for piece in (b"HEL", b"LO 1 ", FIRST_ID.encode(), b"\n"):
            client.send(piece)
            time.sleep(0.03)
        self.assertEqual(client.read_line(), "OFFSET 0")

    def test_invalid_requests_are_refused(self):
        for request in ("", "HELLO", f"HELLO 2 {FIRST_ID}", "HELLO 1 ../../etc/passwd", f"HELLO 1 {FIRST_ID} 5",
                        f"FINISH 1 {FIRST_ID}", f"FINISH 1 {FIRST_ID} -1", "x" * 127):
            with self.subTest(request):
                self.assertEqual(self.ask(request), "ERROR invalid")
        self.assertEqual(list(self.sessions.iterdir()), [])

    def test_line_without_end_is_refused_at_the_limit(self):
        client = self.connect()
        client.send(b"x" * 128)
        self.assertEqual(client.read_line(), "ERROR invalid")

    def test_video_before_the_offset_answer_is_refused(self):
        client = self.connect()
        client.send(f"HELLO 1 {FIRST_ID}\nvideo".encode())
        self.assertEqual(client.read_line(), "ERROR invalid")

    def test_silent_connection_times_out_without_touching_the_upload(self):
        upload = self.upload(FIRST_ID)
        self.assertEqual(self.connect().read_line(), "ERROR timeout")
        upload.send(b"abc")
        upload.wait_for_confirmed(3)


class UploadTests(ReceiverTestCase):
    def test_reconnect_continues_at_the_durable_size(self):
        self.upload_confirmed(FIRST_ID, b"abc").close()
        client = self.upload(FIRST_ID, expected_offset=3)
        client.send(b"def")
        client.wait_for_confirmed(6)
        self.assertEqual(self.video(FIRST_ID), b"abcdef")

    def test_takeover_from_a_half_open_peer_discards_its_late_bytes(self):
        half_open = self.upload_confirmed(FIRST_ID, b"abc")
        replacement = self.upload(FIRST_ID, expected_offset=3)
        with contextlib.suppress(ConnectionError):
            half_open.send(b"LATE")
            half_open.send(b"LATE")
        replacement.send(b"def")
        replacement.wait_for_confirmed(6)
        self.assertEqual(self.video(FIRST_ID), b"abcdef")
        self.assertTrue(half_open.is_closed_by_peer())

    def test_older_segment_is_superseded_and_leaves_the_upload_alone(self):
        upload = self.upload(SECOND_ID)
        self.assertEqual(self.ask(f"HELLO 1 {FIRST_ID}"), f"ERROR superseded {SECOND_ID}")
        upload.send(b"abc")
        upload.wait_for_confirmed(3)
        self.assertFalse(self.store.video_path(FIRST_ID).exists())

    def test_acknowledges_while_idle(self):
        client = self.upload(FIRST_ID)
        self.assertEqual([client.read_line() for _ in range(3)], ["ACK 0 lv=0:down ru=0:down"] * 3)

    def test_full_disk_keeps_the_prefix_and_the_pusher_can_retry(self):
        client = self.upload_confirmed(FIRST_ID, b"abc")
        upload = self.receiver.uploading.upload
        real_video = upload.video
        free_bytes = [2]

        def write_until_full(data):
            if not free_bytes:
                raise OSError(errno.ENOSPC, "disk full")
            return real_video.write(data[:free_bytes.pop()])

        upload.video = mock.Mock(wraps=real_video)
        upload.video.write.side_effect = write_until_full
        client.send(b"defgh")
        self.assertTrue(client.is_closed_by_peer())
        retry = self.upload(FIRST_ID, expected_offset=5)
        retry.send(b"fgh")
        retry.wait_for_confirmed(8)
        self.assertEqual(self.video(FIRST_ID), b"abcdefgh")

    def test_open_failure_closes_without_an_error_line(self):
        with mock.patch.object(receiver_module, "Upload", side_effect=OSError(errno.ENOSPC, "disk full")):
            self.assertEqual(self.ask(f"HELLO 1 {FIRST_ID}"), "")

    def test_failed_fsync_takes_the_unconfirmed_bytes_back(self):
        self.store.video_path(FIRST_ID).write_bytes(b"abc")
        upload = receiver_module.Upload(self.store, FIRST_ID)
        upload.append(b"def")
        with mock.patch.object(receiver_module.os, "fsync", side_effect=OSError(errno.EIO, "I/O error")):
            with self.assertRaises(OSError):
                upload.confirm()
        upload.close()
        self.assertEqual(self.video(FIRST_ID), b"abc")

    def test_blocked_acknowledgement_is_completed_before_the_next_one(self):
        client = mock.Mock()
        client.send.side_effect = [3, BlockingIOError(), BlockingIOError(), 5, 6]
        connection = receiver_module.Connection(client)
        connection.send_line("ACK one")
        connection.send_line("skipped")
        self.assertEqual(connection.unsent, b" one\n")
        connection.send_line("skipped")
        connection.send_line("ACK 2")
        self.assertEqual(client.send.call_args.args[0], b"ACK 2\n")


class FinishAndStopTests(ReceiverTestCase):
    def test_finish_needs_the_exact_length(self):
        self.upload_confirmed(FIRST_ID, b"abc")
        self.assertEqual(self.ask(f"FINISH 1 {FIRST_ID} 4"), "ERROR length 3")
        self.assertFalse(self.has_marker(FIRST_ID, "done"))
        self.assertEqual(self.ask(f"FINISH 1 {FIRST_ID} 3"), "OK")
        self.assertEqual(self.ask(f"FINISH 1 {FIRST_ID} 3"), "OK")
        self.assertTrue(self.has_marker(FIRST_ID, "done"))

    def test_finish_of_an_unknown_segment_fails(self):
        self.assertEqual(self.ask(f"FINISH 1 {FIRST_ID} 0"), "ERROR unknown")

    def test_finished_segment_reopens_only_when_more_video_arrives(self):
        self.upload_confirmed(FIRST_ID, b"abc")
        self.ask(f"FINISH 1 {FIRST_ID} 3")
        client = self.upload(FIRST_ID, expected_offset=3)
        self.assertTrue(self.has_marker(FIRST_ID, "done"))
        client.send(b"d")
        client.wait_for_confirmed(4)
        self.assertFalse(self.has_marker(FIRST_ID, "done"))

    def test_stop_then_hello(self):
        upload = self.upload_confirmed(FIRST_ID, b"abc")
        self.assertEqual(self.ask(f"STOP 1 {FIRST_ID}"), "OK")
        self.assertTrue(self.has_marker(FIRST_ID, "stopped"))
        upload.send(b"d")
        upload.wait_for_confirmed(4)
        self.assertTrue(self.has_marker(FIRST_ID, "stopped"))
        self.upload(FIRST_ID, expected_offset=4)
        self.assertFalse(self.has_marker(FIRST_ID, "stopped"))

    def test_stop_covers_a_segment_the_vps_has_not_seen(self):
        self.upload_confirmed(FIRST_ID, b"abc")
        self.assertEqual(self.ask(f"STOP 1 {SECOND_ID}"), "OK")
        self.assertEqual(self.video(SECOND_ID), b"")
        self.assertEqual(self.ask(f"STOP 1 {'20261226' + FIRST_ID[8:]}"), "ERROR superseded")


class ChannelReportTests(ReceiverTestCase):
    def test_buffer_spans_segments_and_state_expires(self):
        self.store.video_path(FIRST_ID).write_bytes(b"x" * 100)
        self.store.video_path(SECOND_ID).write_bytes(b"x" * 50)
        (self.sessions / "session-20261101-120000.123456789Z.ts").write_bytes(b"older naming scheme")
        (self.offsets / "lv.offset").write_text(f"/any/session-{FIRST_ID}.ts 70 0\n")
        (self.offsets / "ru.offset").write_text(f"/any/session-{SECOND_ID}.ts 60 0\n")
        (self.states / "lv.state").write_text("sending\n")
        (self.states / "ru.state").write_text("waiting\n")
        self.assertEqual(self.report.describe(), "lv=80:sending ru=0:waiting")
        long_ago = time.time() - 6
        os.utime(self.states / "lv.state", (long_ago, long_ago))
        (self.offsets / "ru.offset").unlink()
        self.assertEqual(self.report.describe(), "lv=80:down ru=0:waiting")
        (self.offsets / "ru.offset").write_text("/any/session-20261101-120000.123456789Z.ts 60\n")
        self.assertEqual(self.report.describe(), "lv=80:down ru=0:waiting")


    def test_channels_keep_the_configured_order(self):
        for names, line in (("main", "main=0:down"), ("ru lv", "ru=0:down lv=0:down")):
            report = receiver_module.ChannelReport(
                receiver_module.parse_channels(names), self.store, self.offsets, self.states)
            self.assertEqual(report.describe(), line)

    def test_invalid_channel_lists_are_refused(self):
        for names in ("", "LV", "lv lv", "a b c d e", "x" * 13, "../lv", "l-v"):
            with self.subTest(names), self.assertRaises(ValueError):
                receiver_module.parse_channels(names)

    def test_longest_line_fits_the_limit(self):
        channels = [letter * 12 for letter in "abcd"]
        report = receiver_module.ChannelReport(channels, self.store, self.offsets, self.states)
        with mock.patch.object(report, "_buffered_bytes", return_value=10 ** 18 - 1), \
                mock.patch.object(report, "_state", return_value="sending"):
            self.assertLessEqual(len(f"ACK {10 ** 18 - 1} {report.describe()}\n"), 256)


class RestartTests(unittest.TestCase):
    """Kills the real process at random moments and compares both files."""

    def start(self, root):
        environment = dict(os.environ, YOUTUBE_CHANNELS="main", INGEST_TCP_LISTEN_HOST="127.0.0.1", INGEST_TCP_LISTEN_PORT="0",
                           INGEST_SESSION_DIR=str(root / "sessions"), READER_OFFSET_DIR=str(root / "offsets"),
                           READER_STATE_DIR=str(root / "states"))
        process = subprocess.Popen([sys.executable, __file__, "serve"], env=environment, stderr=subprocess.PIPE, text=True)
        port = int(process.stderr.readline().rsplit(":", 1)[1])
        threading.Thread(target=self.drain, args=(process.stderr,), daemon=True).start()
        return process, port

    def drain(self, stream):
        with stream:
            stream.read()

    def kill(self, process):
        process.kill()
        process.wait(5)

    def test_kill_at_random_points_keeps_both_files_equal(self):
        randomizer = random.Random(20261227)
        recording = randomizer.randbytes(3 * 1024 * 1024 + 77)
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            for _ in range(5):
                process, port = self.start(root)
                self.send_until_killed(process, port, recording, randomizer.uniform(0.01, 0.1))
            process, port = self.start(root)
            client = Client(port, f"HELLO 1 {FIRST_ID}")
            client.send(recording[int(client.read_line().split()[1]):])
            client.wait_for_confirmed(len(recording))
            finish = Client(port, f"FINISH 1 {FIRST_ID} {len(recording)}")
            self.assertEqual(finish.read_line(), "OK")
            finish.close()
            client.close()
            self.kill(process)
            received = (root / "sessions" / f"session-{FIRST_ID}.ts").read_bytes()
        self.assertEqual(hashlib.sha256(received).digest(), hashlib.sha256(recording).digest())

    def send_until_killed(self, process, port, recording, seconds):
        client = Client(port, f"HELLO 1 {FIRST_ID}")
        offset = int(client.read_line().split()[1])
        killer = threading.Timer(seconds, process.kill)
        killer.start()
        with contextlib.suppress(OSError):
            for position in range(offset, len(recording), 16384):
                client.send(recording[position:position + 16384])
                time.sleep(0.002)
        killer.join()
        self.kill(process)
        client.close()


if __name__ == "__main__":
    if sys.argv[1:] == ["serve"]:
        receiver_module.main()
    unittest.main()
