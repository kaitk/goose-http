# 104: Close on Windows without losing what was sent

Status: todo

A connection that `serve` closes on Windows can lose the part of its answer that the
client hasn't read, though the send had completed
([known issue](../docs/known-issues.md#on-windows-a-close-can-lose-an-answer-that-was-sent)).
Every close through `ur_close` in `shim/iocp.c` may do it, as for a connection that gives
way at `Config.max_conns`.

The cause isn't confirmed. `ur_close` calls `closesocket` while the connection's `WSARecv`
is still posted, and Windows may then reset the connection rather than end it in order. To
try, on a Windows machine:

- Shut the sending side, cancel the receive, and call `closesocket` once its completion has
  come. The connection's slot is free at once either way.
- If that isn't enough, `DisconnectEx`, or a close that waits for the client for a while.

A close after `net_reset` must still reset at once.

## Acceptance criteria

- [ ] A capture or a small program shows why the client's read ends early.
- [ ] A client that reads a 32 MiB answer slowly gets all of it after its connection gave
      way, with `Config.max_trusted` and without, in a test that runs on Windows.
- [ ] The known issue and the sentence in `docs/api.md` are gone.
