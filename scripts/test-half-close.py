#!/usr/bin/env python3
"""A client that shuts its side after its requests gets their whole responses when the
handler has finished them, and is closed by write_ms if it never reads, without the
server spinning meanwhile. A response a handler still adds to, an upgraded publisher's
or a begun one that waits, ends at the client's shutdown, with CLOSED, as it did."""
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

PORT = 27898


def fail(msg):
    raise SystemExit(f"half-close ({loop}): {msg}")


def cpu_seconds(pid):
    # ps prints [[dd-]hh:]mm:ss[.cc] on both Linux and macOS.
    out = subprocess.run(["ps", "-o", "time=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    days, _, rest = out.rpartition("-")
    total = 0.0
    for part in rest.split(":"):
        total = total * 60 + float(part)
    return total + (int(days) * 86400 if days else 0)


def connect(rcvbuf=None):
    s = socket.socket()
    if rcvbuf:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
    s.connect(("127.0.0.1", PORT))
    return s


def get(path):
    return b"GET %s HTTP/1.1\r\nHost: localhost\r\n\r\n" % path


def read_all(s, secs):
    """What arrives until the server closes, and whether it closed within secs."""
    s.settimeout(.1)
    data, end = bytearray(), time.monotonic() + secs
    while time.monotonic() < end:
        try:
            part = s.recv(65536)
        except socket.timeout:
            continue
        except ConnectionResetError:
            return data, True
        if not part:
            return data, True
        data.extend(part)
    return data, False


def responses(data):
    """The bodies of the Content-Length responses in data."""
    out = []
    while data:
        head, sep, rest = data.partition(b"\r\n\r\n")
        if not sep:
            fail(f"a partial head: {bytes(head[:40])!r}")
        n = int([line for line in head.split(b"\r\n") if line.lower().startswith(b"content-length:")][0]
                .split(b":")[1])
        if len(rest) < n:
            fail(f"a body of {len(rest)} bytes of {n}")
        out.append(len(rest[:n]))
        data = rest[n:]
    return out


def closed_in(log, what, secs):
    end = time.monotonic() + secs
    while time.monotonic() < end:
        log.seek(0)
        if what in log.read():
            return True
        time.sleep(.05)
    return False


for loop in ("uring", "epoll"):
    with tempfile.TemporaryFile(mode="w+") as log:
        proc = subprocess.Popen([str(Path(sys.argv[1]).resolve())],
                                env={**os.environ, "LOOP": loop}, stdout=log, stderr=log)
        try:
            for _ in range(100):
                try:
                    connect().close()
                    break
                except OSError:
                    if proc.poll() is not None:
                        fail("the server exited")
                    time.sleep(.05)

            # Pipelined requests, then the shutdown: every response, then the close.
            s = connect(rcvbuf=4096)
            s.sendall(get(b"/plaintext") + get(b"/mid") + get(b"/plaintext") + get(b"/big"))
            s.shutdown(socket.SHUT_WR)
            time.sleep(.2)
            data, closed = read_all(s, 5)
            if responses(data) != [13, 100000, 13, 4000000] or not closed:
                fail(f"pipelined then shut: {len(data)} bytes, closed {closed}")
            s.close()

            # 4 MB to a client that shuts its side and never reads: closed by
            # write_ms (1 s), with the process idle meanwhile.
            s = connect(rcvbuf=4096)
            s.sendall(get(b"/big"))
            s.shutdown(socket.SHUT_WR)
            cpu = cpu_seconds(proc.pid)
            time.sleep(2)
            cpu = cpu_seconds(proc.pid) - cpu
            if cpu > .2:
                fail(f"{cpu:.2f} s of CPU in 2 s with a client that doesn't read")
            data, closed = read_all(s, 1)
            if not closed or len(data) >= 4000000:
                fail(f"a client that doesn't read: open after write_ms, {len(data)} bytes")
            s.close()
            print(f"half-close ({loop}): {cpu:.2f} s of CPU in 2 s beside a client that doesn't read")

            # An upgraded publisher, and a begun response that waits, whose
            # client shuts its side but keeps reading: both end at once.
            for path in (b"/stream", b"/tick"):
                s = connect()
                s.sendall(get(path) if path == b"/tick" else
                          b"GET /stream HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
                          b"Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                          b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
                head, _ = read_all(s, .3)
                if not head.startswith(b"HTTP/1.1 "):
                    fail(f"{path.decode()}: {bytes(head[:40])!r}")
                s.shutdown(socket.SHUT_WR)
                _, closed = read_all(s, .8)
                if not closed:
                    fail(f"{path.decode()} still sending after its client shut its side")
                if not closed_in(log, f"closed {path.decode()}", 1):
                    fail(f"{path.decode()} got no CLOSED")
                s.close()

            # A publisher whose wait holds its client's bytes, a read buffer's
            # worth and more, when the client shuts its side and keeps reading:
            # the end can't be read past them, and the shutdown closes it.
            # serve stops reading once it holds a buffer's worth, and goes on
            # publishing, so this is serve_epoll's alone.
            if loop == "epoll":
                s = connect()
                s.sendall(b"GET /held HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
                          b"Connection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                          b"Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n")
                head, _ = read_all(s, .3)
                if not head.startswith(b"HTTP/1.1 101"):
                    fail(f"/held: {bytes(head[:40])!r}")
                s.sendall(b"x" * 20000)
                time.sleep(.2)
                s.shutdown(socket.SHUT_WR)
                _, closed = read_all(s, .8)
                if not closed:
                    fail("/held still open after its client shut its side")
                if not closed_in(log, "closed /held", 1):
                    fail("/held got no CLOSED")
                s.close()
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
print("half-close: ok")
