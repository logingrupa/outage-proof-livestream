#!/usr/bin/env python3
"""Stage 1 of the VPS relay: append each uploaded segment to one file and confirm what is on disk.

Requests, one ASCII line of at most 128 bytes, and their answers of at most 256 bytes:

    HELLO 1 <segment id>            OFFSET <durable size>, then every second
                                    ACK <confirmed> <channel>=<buffered bytes>:<state> ...
    FINISH 1 <segment id> <length>  OK | ERROR <reason>
    STOP 1 <segment id>             OK | ERROR <reason>

Files: session-<segment id>.ts, with .done after FINISH and .stopped after STOP.

One thread owns every socket and is the only writer; the size of the segment file is the only state,
so a restart needs no recovery step.
"""
import os
import re
import selectors
import socket
import sys
import time
from pathlib import Path

SEGMENT_ID_PATTERN = r"[0-9]{8}-[0-9]{6}-[0-9a-f]{8}-[0-9]{14}"
REQUEST_PATTERN = re.compile(rf"(HELLO|FINISH|STOP) 1 ({SEGMENT_ID_PATTERN})(?: ([0-9]{{1,18}}))?")
VIDEO_NAME_PATTERN = re.compile(rf"session-({SEGMENT_ID_PATTERN})\.ts")
MAX_REQUEST_BYTES = 128
REQUEST_TIMEOUT_SECONDS = 5
ACK_INTERVAL_SECONDS = 1
STATE_MAX_AGE_SECONDS = 5
RECEIVE_BYTES = 256 * 1024
CHANNEL_PATTERN = re.compile(r"[a-z0-9]{1,12}")
MAX_CHANNELS = 4


def log(message):
    print(f"[smooth-receiver] {message}", file=sys.stderr, flush=True)


def notify_systemd(message):
    address = os.environ.get("NOTIFY_SOCKET")
    if not address:
        return
    if address.startswith("@"):
        address = "\0" + address[1:]
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as notify_socket:
        notify_socket.sendto(message.encode(), address)


def sync_directory(directory):
    descriptor = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def parse_channels(names):
    channels = names.split()
    is_valid = 1 <= len(channels) <= MAX_CHANNELS and len(set(channels)) == len(channels) \
        and all(CHANNEL_PATTERN.fullmatch(channel) for channel in channels)
    if not is_valid:
        raise ValueError(f"YOUTUBE_CHANNELS needs 1 to {MAX_CHANNELS} different names of a-z and 0-9, found {names!r}")
    return channels


def parse_request(line):
    """Return (command, segment id, length or None), or None for anything malformed."""
    match = REQUEST_PATTERN.fullmatch(line.decode("ascii", "replace"))
    if match is None:
        return None
    command, segment_id, length = match.groups()
    if (command == "FINISH") != (length is not None):
        return None
    return command, segment_id, None if length is None else int(length)


class SegmentStore:
    """The segment files and their .done / .stopped markers."""

    def __init__(self, directory):
        self.directory = Path(directory)
        self.directory.mkdir(parents=True, exist_ok=True)

    def video_path(self, segment_id):
        return self.directory / f"session-{segment_id}.ts"

    def marker_path(self, segment_id, marker):
        return self.directory / f"session-{segment_id}.{marker}"

    def video_sizes(self):
        """Map segment id to file size. Files of other naming schemes are ignored."""
        sizes = {}
        with os.scandir(self.directory) as entries:
            for entry in entries:
                match = VIDEO_NAME_PATTERN.fullmatch(entry.name)
                if match is None:
                    continue
                try:
                    sizes[match.group(1)] = os.stat(entry.path).st_size
                except FileNotFoundError:
                    continue  # the cleanup timer removed it during the scan
        return sizes

    def newest_id(self):
        return max(self.video_sizes(), default="")

    def is_superseded(self, segment_id):
        return self.newest_id() > segment_id

    def durable_size(self, segment_id):
        with open(self.video_path(segment_id), "r+b", buffering=0) as video:
            os.fsync(video.fileno())
            return os.fstat(video.fileno()).st_size

    def add_marker(self, segment_id, marker):
        self.marker_path(segment_id, marker).touch()
        sync_directory(self.directory)

    def remove_marker(self, segment_id, marker):
        self.marker_path(segment_id, marker).unlink(missing_ok=True)


class Upload:
    """Append-only writer for one segment. Bytes count as confirmed only after fsync."""

    def __init__(self, store, segment_id):
        self.store = store
        self.segment_id = segment_id
        self.video = open(store.video_path(segment_id), "ab", buffering=0)
        try:
            os.fsync(self.video.fileno())
            sync_directory(store.directory)
        except OSError:
            self.video.close()
            raise
        self.confirmed = self.written = os.fstat(self.video.fileno()).st_size

    def append(self, data):
        # More video after FINISH means the segment is not complete after all.
        self.store.remove_marker(self.segment_id, "done")
        remaining = memoryview(data)
        while remaining:
            count = self.video.write(remaining)
            self.written += count
            remaining = remaining[count:]

    def confirm(self):
        if self.written == self.confirmed:
            return
        try:
            os.fsync(self.video.fileno())
        except OSError:
            # The kernel may drop the pages it failed to write and report success next time, so
            # these bytes must be sent again.
            self.video.truncate(self.confirmed)
            raise
        self.confirmed = self.written

    def close(self):
        self.video.close()


class ChannelReport:
    """What the ACK line says about each YouTube channel, read from the readers' files."""

    def __init__(self, channels, store, offset_directory, state_directory):
        self.channels = channels
        self.store = store
        self.offset_directory = Path(offset_directory)
        self.state_directory = Path(state_directory)

    def describe(self):
        sizes = self.store.video_sizes()
        return " ".join(f"{channel}={self._buffered_bytes(channel, sizes)}:{self._state(channel)}"
                        for channel in self.channels)

    def _buffered_bytes(self, channel, sizes):
        position = self._position(channel)
        if position is None:
            return 0  # never claim a safety buffer that cannot be proven
        current_id, fed_bytes = position
        later_bytes = sum(size for segment_id, size in sizes.items() if segment_id > current_id)
        return later_bytes + max(0, sizes.get(current_id, 0) - fed_bytes)

    def _position(self, channel):
        """Return (segment id, fed bytes), or None when the reader has no usable position."""
        try:
            path, fed_bytes = (self.offset_directory / f"{channel}.offset").read_text().split()[:2]
            name = VIDEO_NAME_PATTERN.fullmatch(Path(path).name)
            return (name.group(1), int(fed_bytes)) if name else None
        except (OSError, ValueError):
            return None

    def _state(self, channel):
        path = self.state_directory / f"{channel}.state"
        try:
            is_stale = time.time() - path.stat().st_mtime > STATE_MAX_AGE_SECONDS
            state = path.read_text().strip()
        except OSError:
            return "down"
        if is_stale or state not in ("sending", "waiting"):
            return "down"
        return state


class Connection:
    """One client socket. It is an upload once `upload` is set, until then a pending request."""

    def __init__(self, client):
        client.setblocking(False)
        self.client = client
        self.request = b""
        self.deadline = time.monotonic() + REQUEST_TIMEOUT_SECONDS
        self.upload = None
        self.unsent = b""

    def receive(self, limit):
        """Return the bytes, b"" when the peer is gone, or None when nothing is ready."""
        try:
            return self.client.recv(limit)
        except BlockingIOError:
            return None
        except OSError:
            return b""

    def send_line(self, text):
        """Send without blocking. A line is skipped while an older one is still stuck."""
        self._flush()
        if self.unsent:
            return
        self.unsent = f"{text}\n".encode("ascii")
        self._flush()

    def _flush(self):
        if not self.unsent:
            return
        try:
            self.unsent = self.unsent[self.client.send(self.unsent):]
        except OSError:
            return  # blocked, or dead: a dead peer also ends receive()


class Receiver:
    def __init__(self, listener, store, report):
        listener.setblocking(False)
        self.listener = listener
        self.store = store
        self.report = report
        self.selector = selectors.DefaultSelector()
        self.selector.register(listener, selectors.EVENT_READ)
        self.connections = set()
        self.uploading = None
        self.next_tick = time.monotonic()

    def run_once(self):
        ready = self.selector.select(max(0, self.next_tick - time.monotonic()))
        # Requests go before video, so a takeover waits for one fsync at most.
        for key, _ in sorted(ready, key=lambda item: item[0].data is self.uploading):
            self._handle(key.data)
        if time.monotonic() >= self.next_tick:
            self._tick()

    def close(self):
        for connection in list(self.connections):
            self._close(connection)
        self.selector.close()
        self.listener.close()

    def _handle(self, connection):
        if connection is None:
            self._accept()
            return
        if connection not in self.connections:
            return  # taken over earlier in this round
        if connection.upload is None:
            self._receive_request(connection)
            return
        self._receive_video(connection)

    def _tick(self):
        notify_systemd("WATCHDOG=1")
        now = time.monotonic()
        for connection in list(self.connections):
            if connection.upload is None and now >= connection.deadline:
                self._answer(connection, "ERROR timeout")
        self._acknowledge()
        self.next_tick = time.monotonic() + ACK_INTERVAL_SECONDS

    def _accept(self):
        try:
            client, _ = self.listener.accept()
        except OSError:
            return  # the peer left before it was accepted
        connection = Connection(client)
        self.connections.add(connection)
        self.selector.register(client, selectors.EVENT_READ, connection)

    def _receive_request(self, connection):
        data = connection.receive(MAX_REQUEST_BYTES - len(connection.request))
        if data is None:
            return
        if not data:
            self._close(connection)
            return
        connection.request += data
        line, newline, extra = connection.request.partition(b"\n")
        if not newline and len(line) < MAX_REQUEST_BYTES:
            return
        # Bytes behind the request were sent without knowing the offset, so they are unusable.
        request = parse_request(line) if newline and not extra else None
        if request is None:
            log(f"refused request {line!r}")
            self._answer(connection, "ERROR invalid")
            return
        self._execute(connection, *request)

    def _execute(self, connection, command, segment_id, length):
        log(f"{command} {segment_id}" + ("" if length is None else f" {length}"))
        if command == "HELLO":
            self._start_upload(connection, segment_id)
            return
        try:
            answer = self._finish(segment_id, length) if command == "FINISH" else self._stop(segment_id)
        except OSError as error:
            log(f"{command} {segment_id} failed: {error}")
            answer = "ERROR storage"
        self._answer(connection, answer)

    def _start_upload(self, connection, segment_id):
        if self.store.is_superseded(segment_id):
            # The id lets a PC that lost its segment list continue instead of replaying the service.
            self._answer(connection, f"ERROR superseded {self.store.newest_id()}")
            return
        if self.uploading is not None:
            log(f"{self.uploading.upload.segment_id}: replaced by a new connection")
            self._close(self.uploading)
        try:
            self.store.remove_marker(segment_id, "stopped")
            connection.upload = Upload(self.store, segment_id)
        except OSError as error:
            # No ERROR line: the pusher drops a segment on a refused HELLO, but this is worth a retry.
            log(f"cannot open {segment_id}: {error}")
            self._close(connection)
            return
        self.uploading = connection
        connection.send_line(f"OFFSET {connection.upload.confirmed}")

    def _finish(self, segment_id, length):
        try:
            durable_size = self.store.durable_size(segment_id)
        except FileNotFoundError:
            return "ERROR unknown"
        if durable_size != length:
            return f"ERROR length {durable_size}"
        self.store.add_marker(segment_id, "done")
        return "OK"

    def _stop(self, segment_id):
        # Stop also has to work for a recording the VPS has not seen yet, because older segments
        # may still be playing. The empty file gives the readers a position to stop at.
        video_path = self.store.video_path(segment_id)
        if not video_path.exists() and self.store.is_superseded(segment_id):
            return "ERROR superseded"
        video_path.touch()
        self.store.add_marker(segment_id, "stopped")
        return "OK"

    def _receive_video(self, connection):
        data = connection.receive(RECEIVE_BYTES)
        if data is None:
            return
        if not data:
            log(f"{connection.upload.segment_id}: connection ended at {connection.upload.written} bytes")
            self._close(connection)
            return
        try:
            connection.upload.append(data)
        except OSError as error:
            log(f"{connection.upload.segment_id}: write failed at {connection.upload.written} bytes: {error}")
            self._close(connection)

    def _acknowledge(self):
        if self.uploading is None:
            return
        upload = self.uploading.upload
        try:
            upload.confirm()
            line = f"ACK {upload.confirmed} {self.report.describe()}"
        except OSError as error:
            log(f"{upload.segment_id}: cannot confirm beyond {upload.confirmed} bytes: {error}")
            self._close(self.uploading)
            return
        self.uploading.send_line(line)

    def _answer(self, connection, text):
        connection.send_line(text)
        self._close(connection)

    def _close(self, connection):
        self.connections.discard(connection)
        self.selector.unregister(connection.client)
        connection.client.close()
        if connection.upload is None:
            return
        connection.upload.close()
        self.uploading = None


def main():
    host = os.environ["INGEST_TCP_LISTEN_HOST"]
    if host != "127.0.0.1":
        sys.exit("INGEST_TCP_LISTEN_HOST must be 127.0.0.1: the ssh tunnel is the only authentication")
    channels = parse_channels(os.environ["YOUTUBE_CHANNELS"])
    # Binding first proves this is the only receiver before any file is touched.
    listener = socket.create_server((host, int(os.environ["INGEST_TCP_LISTEN_PORT"])), backlog=16)
    store = SegmentStore(os.environ["INGEST_SESSION_DIR"])
    report = ChannelReport(
        channels, store, os.environ["READER_OFFSET_DIR"], os.environ.get("READER_STATE_DIR", "/run/smooth-reader"))
    receiver = Receiver(listener, store, report)
    notify_systemd("READY=1")
    log(f"listening on {host}:{listener.getsockname()[1]}")
    while True:
        receiver.run_once()


if __name__ == "__main__":
    main()
