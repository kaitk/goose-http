#!/usr/bin/env python3
"""STARTED comes once per worker, before any other event, with tag 0 and no bytes, and with
the worker's address valid: mail to it then comes as WORKER. http::open_connections() is 0 at
STARTED, the loop's connections at WORKER, and -1 at REQUEST. Two workers have two addresses,
and a loop without a box gets STARTED too, with an address that takes no mail. Mail to the
worker's own address, from its thread and another, reaches the handler as WORKER, which wakes
the waiting exchanges with http::wake: every live one gets WAKE with the message's tag, and one
whose client left is STALE. LOOP=uring needs io_uring, and is
skipped where the fixture finds none."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time

PORTS = {"uring": 27894, "emulated": 27893, "epoll": 27892}


def request(port, path):
    sock = socket.create_connection(("127.0.0.1", port), timeout=5)
    sock.sendall(f"GET {path} HTTP/1.1\r\nHost: localhost\r\n\r\n".encode())
    return sock


def body(sock, close=True):
    data = b""
    while True:
        part = sock.recv(4096)
        assert part, data
        data += part
        head, _, rest = data.partition(b"\r\n\r\n")
        length = [int(l.split(b":")[1]) for l in head.split(b"\r\n") if l.lower().startswith(b"content-length:")]
        if length and len(rest) >= length[0]:
            if close:
                sock.close()
            return rest[:length[0]].decode()


def stop(proc):
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(10)
        except subprocess.TimeoutExpired:
            proc.kill()
    proc.wait()


def starts(loop, extra, want):
    """The fixture's STARTED lines with extra in its environment, once want have come: two
    workers each have their own address, and a loop without a box gets STARTED too."""
    with tempfile.TemporaryFile(mode="w+") as log:
        proc = subprocess.Popen([fixture], env={**os.environ, "LOOP": loop, **extra}, stdout=log, stderr=log)
        try:
            for _ in range(100):
                log.seek(0)
                lines = log.read().splitlines()
                if len([l for l in lines if l.startswith("started ")]) >= want:
                    break
                time.sleep(.05)
            time.sleep(.2)
            log.seek(0)
            return log.read().splitlines()
        finally:
            stop(proc)


fixture = str(Path(sys.argv[1]).resolve())
for loop in ("uring", "emulated", "epoll"):
    with tempfile.TemporaryFile(mode="w+") as log:
        proc = subprocess.Popen([fixture], env={**os.environ, "LOOP": loop}, stdout=log, stderr=log)
        port = PORTS[loop]
        try:
            for _ in range(100):
                try:
                    socket.create_connection(("127.0.0.1", port), timeout=.1).close()
                    break
                except OSError:
                    if proc.poll() is not None:
                        break
                    time.sleep(.05)
            if proc.poll() is not None:
                log.seek(0)
                assert loop == "uring" and proc.returncode == 0 and "no io_uring here" in log.read(), loop
                print(json.dumps({"loop": loop, "worker_mail": "skipped: no io_uring here"}), flush=True)
                continue
            for path, tag in (("/ping", 7), ("/far", 9)):
                waiting = [request(port, "/wait") for _ in range(3)]
                gone = request(port, "/wait")
                time.sleep(.2)
                gone.close()
                time.sleep(.2)
                # Held open until the WORKER call has counted it.
                sender = request(port, path)
                assert body(sender, close=False) == "sent", (loop, path)
                for sock in waiting:
                    assert body(sock) == f"woken {tag}", (loop, path)
                time.sleep(.2)
                sender.close()
            time.sleep(.2)
            log.seek(0)
            lines = [l for l in log.read().splitlines() if l.startswith(("started ", "tag ", "kind "))]
            # The connections open at /ping's WORKER call: the three waiting and /ping's own.
            # /far's comes from another thread, after its connection or with it.
            assert [l.rsplit(", ", 1)[0] for l in lines] == [
                "started 1: sent", "tag 5: woke 0, stale 0", "tag 7: woke 3, stale 1", "tag 9: woke 3, stale 1"
            ] and lines[0].endswith(", 0 open") and lines[2].endswith(", 4 open"), (loop, lines)
        finally:
            stop(proc)
    lines = starts(loop, {"WORKERS": "2"}, 2)
    assert sorted(l for l in lines if l.startswith(("started ", "kind "))) == ["started 1: sent, 0 open"] * 2, (loop, lines)
    assert len({l for l in lines if l.startswith("address ")}) == 2, (loop, lines)
    lines = starts(loop, {"MAIL": "off"}, 1)
    assert [l for l in lines if l.startswith(("started ", "tag ", "kind "))] == ["started 1: refused, 0 open"], (loop, lines)
    print(json.dumps({"loop": loop, "worker_mail": "ok"}), flush=True)
