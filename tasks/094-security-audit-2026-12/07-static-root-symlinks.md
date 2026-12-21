# 07: Static-root escape via symlinks (P1 candidate — maintainer judgment needed)

Status: proposed (2026-12-21: confirmed by observed PoC; severity and response are the maintainer's call, pending vetting)

`http::file_path` checks a request path lexically, but the open follows
symlinks, so a link inside the served root that points outside it is served.
Creating the link needs filesystem write access inside the root — it is not
attacker-created remotely — so severity depends on the deployment trust model
and on what the docs promise.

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

Threat models where it matters (for the vetting reviewer): a root writable by
a less-trusted principal than the server — upload directories served statically,
shared or multi-user hosting, CI artifact directories, archives or git
checkouts extracted into the root (tar/zip/git can carry symlinks). Where only
the file owner can write the root, following symlinks adds nothing.

Commonality (for the vetting reviewer): following symlinks is the industry
default — nginx (`disable_symlinks` off), Apache (`FollowSymLinks` on), Go
`http.FileServer`, Python `http.server`, Node `serve-static` all follow;
containment (`openat2` `RESOLVE_BENEATH`) is the exception. goose-http matches
the common default. The mismatch is `docs/api.md:554-556`, which says
`file_path` "refuses a path that would leave `dir`" — true lexically, not at
open time. The plod side took a docs stance on symlinks (plod commit
`cd3e0c47`, 2026-12-19).

Not tested: the Windows trailing-space/dot variant (`..%20`, `file.goose:533`,
`shim/net_win.c:615-623`) and reparse points — needs a Windows run.

## Proposed response (maintainer's call)

- Docs clarification: state explicitly that symlinks inside the root are
  followed (matching the plod stance and industry default), or
- Containment at open time: `openat2` `RESOLVE_BENEATH` on Linux plus macOS /
  Windows equivalents — cross-platform work with a per-request cost that the
  performance vetting should weigh.

## Acceptance criteria

- [ ] Maintainer decision recorded (docs vs containment vs accepted behavior)
- [ ] If docs: `docs/api.md` wording fixed to match behavior
- [ ] If containment: implementation + tests on each platform + benchmark check
- [ ] Windows variant tested or recorded as needs-validation
- [ ] External vetting recorded (second opinion on severity and commonality)
