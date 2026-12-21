# 07: Static-root escape via symlinks (decided 2026-12-21: docs-only)

Status: decision recorded and vetted (2026-12-21: docs-only change, maintainer
decision; external vetting endorses it — "close as documented behavior"). The
Windows variant is still untested.

## Finding

`file.goose:550-558` joins, decodes once, and checks lexically;
`shim/net.c:866-875` opens with `open(p, O_RDONLY|O_CLOEXEC|O_NONBLOCK)` — no
`O_NOFOLLOW`, no `openat2` `RESOLVE_BENEATH`, no root handle — and only the
followed target's `S_ISREG` is checked; `statx` without `AT_SYMLINK_NOFOLLOW`
(`shim/net.c:891-893`) affects cached serving; `shim/net_win.c:619-627` follows
reparse points.

Observed PoC (mirror of `examples/files`, root with `leak -> ../secret.txt`
and `linkdir -> ..`, secret outside the root):
- `GET /files/leak` → 200 with the secret's bytes; `GET /files/linkdir/secret.txt`
  → 200 with the secret.
- Controls: `GET /files/index.txt` → 200 public; `GET /files/..%2fsecret.txt`
  and `/files/%2e%2e%2fsecret.txt` → 404 (the lexical guards hold; the v0.8.9
  escaped-slash and empty-segment fixes are complete).

Creating the link needs filesystem write access inside the root — it is not
attacker-created remotely. Threat models where it matters: a root writable by
a less-trusted principal than the server — upload directories served statically,
shared or multi-user hosting, CI artifact directories, archives or git
checkouts extracted into the root (tar/zip/git can carry symlinks). Where only
the file owner can write the root, following symlinks adds nothing.

Commonality: following symlinks is the industry default — nginx
(`disable_symlinks` off), Apache (`FollowSymLinks` on), Go `http.FileServer`,
Python `http.server`, Node `serve-static` all follow; containment (`openat2`
`RESOLVE_BENEATH`) is the exception. goose-http matches the common default. The
mismatch was `docs/api.md:554-556`, which read as a containment promise; the
plod side took a docs stance on symlinks (plod commit `cd3e0c47`, 2026-12-19).

Not tested: the Windows trailing-space/dot variant (`..%20`, `file.goose:533`,
`shim/net_win.c:615-623`) and reparse points — needs a Windows run (recorded in
task 08 as needs-validation).

## Decision (2026-12-21)

Docs-only. `docs/api.md` now states that the `file_path` check is lexical and
that opening the path follows symlinks, so a link inside `dir` that points
outside it is served, as nginx and Go's `http.FileServer` do by default.
Rejected: containment at open time (`openat2` `RESOLVE_BENEATH` and macOS /
Windows equivalents) and an nginx-style `disable_symlinks` config — cross-platform
work with a per-request cost, against the no-hot-path-cost rule. `docs/decisions.md`
already rejected opening relative to a root descriptor on 2026-12-11 for the file
cache (it keeps serving the old tree once the root or a symlink above it is
swapped, with no check cheaper than the walk it saves).

## Vetting (2026-12-21)

[vetting-results.md](vetting-results.md) endorses the docs-only decision:
close as documented behavior. It confirms the lexical check does not guarantee
filesystem containment and that the revised `docs/api.md:554-560` wording says
opening follows links, and notes the exposure is real where a remote reader
need not have created the link (existing links, extracted archives, repository
checkouts, shared upload directories). It cites the same industry defaults as
this file (nginx, Apache, Go, Python, Node `send` all follow links).

## Acceptance criteria

- [x] Maintainer decision recorded (docs-only, 2026-12-21)
- [x] `docs/api.md` wording fixed to match behavior (lexical check, links followed)
- [x] Windows variant recorded as needs-validation (task 08)
- [x] External vetting recorded (2026-12-21: docs-only decision endorsed,
      closed as documented behavior)
