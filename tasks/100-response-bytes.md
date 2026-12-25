# 100: A response's bytes, for a program that logs them

Status: todo

A program that logs or measures each response has no documented way to count its bytes. What
the handler wrote is in `out.buf`, but `send_shared` can leave a blob's range for the loop to
send, and `send_file` a file, and neither is in the buffer.

Plod's `ended` counts them (Plod `v0.6.9`, `ended.goose`, 2026-12-25): it reads
`http::shared_pending()` before and after each handler call, and adds `out.stream.file_left`.
`shared_pending` is the loops' own (`shared.goose`), not in `docs/api.md`, so a change to how
ranges are deferred can break Plod's count without an error. A test of Plod's,
`test/runtime/request_ended`, would find it at the next pin.

The loop's own count for its request log (`x.sent` in `http.goose`) adds the file's bytes, but
not a shared range's, by reading the code (2026-12-25).

Add a documented way to ask what a call left for the loop to send, both kinds in one, or
document these two as API.

## Acceptance criteria

- [ ] `docs/api.md` documents it, and Plod's `ended` uses nothing else of the loops'
- [ ] A test compares it with what a client gets, for a shared range and for a file, on
      `serve` and `serve_epoll`
- [ ] Instructions per request unchanged for a program that doesn't call it
