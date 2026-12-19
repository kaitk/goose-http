# 084: What the parity audit left

Status: todo

An audit on 2026-12-19 compared what HTTP/1.1, HTTP/2, HTTP/3, and the clients check.
Its main findings are fixed apart from this task. These are the smaller ones, each
either fixed with a test or closed with the reason it stays.

## Acceptance criteria

- [ ] An absolute-form target's authority is checked: `parse` takes one with userinfo
  (`http://u@x/a`), an empty one (`http:///a`), and one with delimiters in it
  (`http://a"<b>/a`), and `http::authority` gives it to the handler.
- [ ] An upgrade on a request whose body hasn't all arrived doesn't read the rest of
  that body as the new protocol.
- [ ] `max_fields` and the 16-byte limit on a method apply on h2 and HTTP/3 as on
  HTTP/1.1, or the docs say they don't.
- [ ] h2 and HTTP/3 refuse an empty or missing authority by their scheme's rules. Both
  take one now with an unusual `:scheme`, such as `HTTPS` or an empty one.
- [ ] HTTP/3 sends 100 Continue to a request that expects it, or a decision records why
  not.
- [ ] The WebSocket client refuses a 101 that names a subprotocol it never offered.
- [ ] The HTTP client doesn't keep a connection for reuse when bytes came past the
  response.
- [ ] The HTTP client finds `close` in a `Connection` field that lists other options or
  repeats. It matches only a field that is exactly `close` now.
