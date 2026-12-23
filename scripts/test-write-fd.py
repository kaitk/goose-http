#!/usr/bin/env python3
"""http::write_fd writes all its bytes to a pipe, to a file, and to a pipe read slowly, 1 MiB
of them; gives -EPIPE for a pipe whose reader has gone, with the process alive after it; and
returns the bytes that went to a nonblocking pipe that fills."""
import errno
import os
import subprocess
import sys
import tempfile
import threading
import time

fixture = os.path.abspath(sys.argv[1])
MIB = 1 << 20


def pattern(n):
    return bytes(i % 251 for i in range(n))


def run(size, stdout):
    return subprocess.Popen([fixture], env={**os.environ, "SIZE": str(size)}, stdout=stdout,
                            stderr=subprocess.PIPE)


# A pipe.
p = run(1000, subprocess.PIPE)
out, err = p.communicate(timeout=30)
assert p.returncode == 0 and out == pattern(1000) and err == b"wrote 1000\n", (p.returncode, len(out), err)

# A file.
with tempfile.TemporaryFile() as f:
    p = run(MIB, f)
    _, err = p.communicate(timeout=30)
    f.seek(0)
    assert p.returncode == 0 and f.read() == pattern(MIB) and err == f"wrote {MIB}\n".encode(), (p.returncode, err)

# A pipe whose reader has gone.
r, w = os.pipe()
os.close(r)
p = run(1000, w)
os.close(w)
_, err = p.communicate(timeout=30)
assert p.returncode == 0 and err == f"wrote {-errno.EPIPE}\n".encode(), (p.returncode, err)

# A nonblocking pipe that fills: the bytes that went, all of them as written.
r, w = os.pipe()
os.set_blocking(w, False)
p = run(MIB, w)
os.close(w)
_, err = p.communicate(timeout=30)
words = err.split()
n = int(words[1])
assert p.returncode == 0 and words[0] == b"wrote" and 0 < n < MIB, (p.returncode, err)
got = bytearray()
while len(got) < n:
    part = os.read(r, n - len(got))
    assert part, (n, len(got))
    got += part
os.set_blocking(r, False)
try:
    extra = os.read(r, 1)
except BlockingIOError:
    extra = b""
os.close(r)
assert bytes(got) == pattern(n) and extra == b"", (n, len(got))

# 1 MiB to a pipe read 4 KiB at a time, slowly, so that the write blocks on it.
p = run(MIB, subprocess.PIPE)
# A writer that stalls is killed, which ends the reads below.
watchdog = threading.Timer(60, p.kill)
watchdog.start()
got = bytearray()
while True:
    part = p.stdout.read1(4096)
    if not part:
        break
    got += part
    if len(got) % (64 * 4096) < 4096:
        time.sleep(.05)
err = p.stderr.read()
p.wait()
watchdog.cancel()
assert p.returncode == 0 and bytes(got) == pattern(MIB) and err == f"wrote {MIB}\n".encode(), (p.returncode, len(got), err)

print("write_fd: a pipe, a file, a closed pipe's EPIPE, a full nonblocking pipe, and 1 MiB read slowly", flush=True)
