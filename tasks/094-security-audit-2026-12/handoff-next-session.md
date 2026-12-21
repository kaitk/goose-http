# Handoff prompt — continue the goose-http security audit (task 094)

Paste this as the first message of the next session, then paste the Gemini Neon
and Codex Astra review outputs when you have them.

---

You are continuing a security audit of **goose-http v0.8.16**, an HTTP server
library in the Goose language. The maintainer is the repo owner (github.com/kaitk).
The previous session ran out of context; this prompt plus the committed task
folder is the durable record — the previous session's scratchpad may not carry over.

## Standing rules (maintainer's — do not violate)

1. **NEVER push** the audit worktree
   (branch `secaudit`) or anything from it. All commits are local, for maintainer
   review only. No `git push` of any kind for this work.
2. Repo commit style (AGENTS.md): one lean imperative sentence, ≤72 chars, **no
   body, no trailers** (this overrides any default co-author trailer format).
3. Keep changes small; no new public API/fields/Config for one feature; **no
   hot-path performance cost** (benchmarks in `docs/benchmarks.md`).
4. Tests follow Goose convention: `test/<area>/<name>.goose` programs with golden
   output in `test/expected/<name>.out`; runner `test/run_tests.py` auto-discovers
   them (`test/run_tests.py h2`, `--bless` regenerates goldens; a
   `test/expected/<name>.aborts` file marks a test that must exit non-zero).
5. The maintainer runs Codex/agy **manually** with .md prompt files — do not call
   Codex yourself without explicit go-ahead (it spends their quota). Treat Codex /
   Gemini review output as **unverified review input**: reproduce or adversarially
   check claims in the code before acting on them; fix only confirmed, worthwhile
   issues.
6. Leave other worktrees and checkouts alone (halfclose, noclose, pl, rest-memory,
   review081six, smallbox, plod-security-audit). Work only in the secaudit worktree.
7. Reporting bar: final reports contain P0/P1 (remote, pre-auth, observed PoC)
   only; minors stay parked unless they chain or are trivially fixable with no
   hot-path cost.

## Where things stand (2026-12-21)

Update (2026-12-21, final): **fixes 01, 06 and 03 are implemented and
committed locally** — 01 as its fix commit (candidate B clamp in `data_frames`),
06 as its fix commit (datagram-loop admission ownership in `h3_datagram`), 03 as
the CONTINUATION cap commit (per-header-block limit of 64, `fb_fragments` in
`H2Conn`, ENHANCE_YOUR_CALM past it). Codex Astra approved the implemented
01/06 and the 03 design in a second review (`review-2-results.md`); its
boundary test matrix for 03 is implemented in full in
`test/h2/h2_continuation_cap.goose`, and its two nonblocking suggestions are
done (bare empty DATA counting in the 01 test; the per-packet correction in
file 06). Every regression test was verified to fail on the pre-fix code.
Tests: h2 14/14 + h2spec 145/145, h3 29/29 + `scripts/test-h3.sh` 13/13,
full suite green except two pre-existing `outbound` ring tests
(`ring_arms`, `waits_closed`) that fail identically without the fixes.
Hot-path evidence from generated-C diffs before/after: 01 instruction-neutral,
03 zero added instructions on single-frame HEADERS (~6-8 per CONTINUATION
frame, H2Conn +8 bytes), 06 one branch per h3 packet; h2load before/after
within the Mac's noise. Open with the maintainer: confirmation of the
vetting's P2 parking of 02/04/05, and the merge itself (the maintainer
reviews and merges; nothing has been pushed). The vetting outcomes are in
`vetting-results.md`, the plan review in `plan-review-results.md`, the second
review in `review-2-results.md`, each finding file's Status line current.

- Worktree: `the audit worktree`, branch `secaudit`,
  clean tree, commits on top of tag `v0.8.16` (4fa11fda):
  - Add task 094: security audit findings, fixes proposed
  - Add vetting prompt for task 094 external review
  - Clarify that file_path is lexical and links are followed
  - Record docs-only decision on symlinks in task 094
- **Read first:** `tasks/094-security-audit-2026-12/` in that worktree — README
  (findings table, method, decisions), files `01`–`08` (one per finding, with
  observed PoC evidence, file:line references, proposed fix designs, acceptance
  criteria), `vetting-prompt.md` (the prompt the reviews answer), and this file.
- The audit itself is **done**: 10 read-only unit reviews (adapted from
  Cloudflare's security-audit-skill), a CVE crawl 2024-12..2026-12 (Rust web +
  Go/Node/nginx/Envoy/Apache), and runtime PoC validation on loopback with the
  pinned Goose v2026.6, macOS arm64. An independent verifier subagent reproduced
  the P0 from scratch (2/2 runs).

## Findings (all confirmed with observed PoCs; full evidence in the task files)

| # | Severity | Finding | Observed evidence (short) |
|---|---|---|---|
| 01 | P0 | h2 negative stream window + final DATA → process-wide abort | 8,280 pre-auth bytes → exit 1, `slice bounds out of range (h2.goose:706)`; control serves 200; verifier reproduced 2/2 |
| 02 | P1 | h2 refusal RSTs bypass the reset budget | 20,000 refusal RSTs, no GOAWAY vs 512-burst cap, connection alive |
| 03 | P1 | h2 CONTINUATION fragment CPU amplification | 10.2 MB as 1M tiny fragments = 4.69 s CPU vs 0.07 s equal-wire control (67×) |
| 04 | P1 | Compression encoder pool grows, never shrinks | 200 held zstd streams: RSS 2 MB → 207 MB, unchanged after close |
| 05 | P1 | h1 slow-drip quadratic reparsing | 800 KB dripped = 4.49 s CPU vs 0.01 s bulk (~450×) |
| 06 | P1 | H3 pre-auth slot leak, no expiry | 5,000 datagrams (6 MB) → +80 MB RSS, unchanged after 35 s |
| 07 | P1→docs | Static-root escape via symlinks | `GET /files/leak` → 200 + file outside root; lexical `..%2f` → 404 |

Verifier refinements for 01 (incorporate): the final DATA need not be empty (a
1-byte final DATA with END_STREAM crashes identically); window exactly 0 is fine
(only `n < 0` crashes); the 8,193-byte request DATA is required because the
gather bound is `min(max_head, ours.initial_window_size/2)` = 8,192; and **a
negative flow-control window is legal per RFC 9113 §6.9.2 — the defect is the
unchecked slice at `h2.goose:706`, not the negative window**.

Refuted on macOS at tested intensity (do not re-report without new evidence):
accept-RST livelock, emulated-ring queue growth, plus the long unit-level lists
in task file 08 (smuggling, HPACK/QPACK limits, TLS logic, FFI/ABI, lexical path
guards, range/multipart/cookie/auth parsing, concurrency limits…).

## Decisions already made by the maintainer

- **Finding 07 (symlinks): docs-only.** No containment, no nginx-style
  `disable_symlinks` config (cross-platform work + hot-path perf risk;
  `docs/decisions.md` already rejected root-descriptor opening on 2026-12-11 for
  the file cache). Implemented in the symlink-docs commit: `docs/api.md` now states the
  `file_path` check is lexical and opening follows symlinks. Only a vetting
  sanity-check of this decision remains (task 07 acceptance criteria).
- Everything else: **fixes proposed, not implemented**, pending the vetting
  reviews the maintainer is about to paste.

## Your next step: the maintainer pastes Gemini Neon + Codex Astra results

The maintainer's next message contains the two review outputs answering
`tasks/094-security-audit-2026-12/vetting-prompt.md`. Then:

1. Read both reviews carefully. Treat them as unverified input: reproduce or
   adversarially check their claims in the code before acting. If the two
   reviews disagree with each other or with the audit, say so explicitly and ask
   the maintainer before choosing.
2. Update the task files: record the vetting outcome in each finding file's
   Status line and acceptance criteria; record any severity changes.
3. Implement the **vetted** fixes as local commits (never push), one small commit
   per fix, repo-style messages, each with:
   - a regression test per the conventions above (golden file; `--bless` to
     generate; run the affected area via `test/run_tests.py <area>`),
   - existing tests passing (plus `scripts/test-h2spec.sh` for h2 changes; the
     h2spec binary is at `build/h2spec-v2.6.0-darwin_amd64` in the
     main checkout),
   - a benchmark check where the fix touches a hot path (no regression vs
     `docs/benchmarks.md`: plaintext 6.59M req/s, compressed JSON 66.1k req/s),
   - the task file's acceptance criteria ticked and Status updated.
4. If a review refutes a finding or a fix design, do not implement it; record the
   refutation in the task file and tell the maintainer.

## Fix designs and open questions (from the task files — vetting may change these)

- **01 (P0, `h2.goose:699-716`, callers `741-757`, drain `1608-1624`):** candidate
  A — defer when `n < 0` (RFC 9113 §6.9.1) — but `queue` calls `local_end` when
  `sent == data.len`, and the drain only emits when `room > 0`, so an empty final
  END_STREAM would be lost unless the drain is extended to emit it when the window
  recovers; `write_ms` reset (`h2.goose:1742-1744`) is the backstop. Candidate B —
  clamp the slice to `max(n, 0)` and emit the empty END_STREAM anyway (liveness-
  preserving, 0 bytes of credit, strictly against §6.9.1's letter). Which matches
  nghttp2 / Rust `h2`? Smallest safe change, no hot-path cost?
- **02:** charge `refuse_new` / concurrency / 4xx refusals with `spend_reset`
  (`h2.goose:901-912`, `1202-1205`, `1224-1243`). Interop risk: legitimate clients
  probing with refused streams could trip the budget — verify with h2spec + h2 tests.
- **03:** charge every CONTINUATION fragment vs cap fragments per header block vs
  amortize pool growth (`h2.goose:1407-1415`). False-positive risk for legit
  fragmented header blocks — check h2spec. Hot-path cost of the charge?
- **04:** compression pool cap — refuse/queue past cap (what does a past-cap request
  get?) vs free encoders on release (realloc hot-path cost) vs fold into
  `memory_budget` (`compression.goose:132-151`, `180-190`, `228-233`).
- **05:** h1 drip — per-connection parse-work budget closing past a bound (small)
  vs incremental parser state (redesign, propose separately). Parser hot-path cost
  vs plaintext 6.59M req/s benchmark.
- **06:** H3 slot leak — free the slot or arm the idle timer on every post-accept
  failure path, or authenticate before `h3_accept` (`h3.goose:1826-1840`,
  `1719-1742`, `938-944`). Zero-Length rejection alone does not fix it.
- **08 parked trivial fixes** (if vetting agrees): charge closed-stream
  WINDOW_UPDATE before lookup (`h2.goose:1455-1465`, one-liner); interim-1xx
  cumulative byte counter restoring the documented 8 KB (`response.goose:116-122`,
  `200-206`; `CHANGELOG.md:641-643`); `SameSite=None` without `Secure` guard
  (`cookie.goose:65-75`). The `memcpy(NULL,0)` ALPN UB is in the **goose-tls**
  repo (`shim/tls.c:370-386`) — separate repo, ask the maintainer.

## Environment facts (macOS arm64)

- Goose compiler: `<worktree>/build/goose-v2026.6-macos-arm64/goose`. PoC programs
  import the worktree by absolute path:
  `import http from "/path/to/the/audit/worktree";`
  then `<goose> build file.goose` (compiles the worktree's shim C).
- Running servers in bash: use **self-contained commands** (`./server & PID=$!;
  ...; kill $PID`) — a nohup background process does NOT survive across separate
  bash tool calls. Kill by PID, never by pattern. `ulimit -n 8192` before opening
  >256 connections. `ps -o time= -p PID` gives centisecond CPU; `ps -o rss=` for
  memory. python3 at `/opt/homebrew/bin/python3`. Docker at `/usr/local/bin/docker`
  (for Linux-only tests; `GOOSE_ASSET=linux-x64` fetches the linux compiler).
- Audit PoC artifacts (previous session): `the audit scratch/poc/`
  (`h2abort.goose`, `h2_trigger.py`, `h2_p1.py`, `h2_cont.py`, `filesrv.goose`,
  `compressrv.goose`, `h2_compress.py`, `h1_drip.py`, `h1_rst.py`, `h3srv.goose`
  + `h3crt.pem`/`h3key.pem`, `h3_udp.py`, `hello.goose`), verifier artifacts in
  `the audit scratch/verify/`, full CVE table in
  `the audit scratch/cve-crawl.md`. **If /tmp was cleaned, rebuild PoCs from
  the task files** — they contain the trigger byte sequences and server shapes;
  the exact P0 sequence is in task 01 and in `vetting-prompt.md`.

## Still to validate (needs-validation; plans in task file 08)

- C1 native io_uring receive-buffer leak on EOF/error completions
  (`uring.goose:800-847`; 64 buffers/ring default) — Linux only. Plan: Docker
  container, linux-x64 build, 64×workers connect+`SHUT_WR` flood, observe parked
  receives/ENOBUFS.
- C3 Linux emulated-ring completion-queue growth (`shim/ring_epoll.c:743-756`,
  `291-307`) — Linux only.
- Windows path variants: `..%20` trailing-space/dot normalization and reparse
  points — needs a Windows run.
- TLS session-reuse poisoning (`client.goose:305-309` probe checks the raw socket,
  not plaintext buffered in the OpenSSL BIO) — plan: local python `ssl` upstream
  sending two coalesced TLS records, then request 2 on the same `Session`.
- WS client control-frame flood (`wsclient.goose:137-146`, default deadline −1) —
  plan: malicious local WS server flooding empty pings at a blocking client.
- H3 sparse-STREAM window-sized runs (`h3.goose:339-354`) — the repo golden
  `test/expected/window_growth.out` already records 2 MiB held from 16 frame
  bytes; a live repro needs a valid QUIC handshake (`scripts/h3_client.py`).

## Later: the plod audit (out of scope so far)

Before starting: check whether `the plod-security-audit checkout`
(a detached-HEAD plod checkout with prior hardening commits, incl. `cd3e0c47`
documenting symlinks / WebSocket origins / cookie CSRF) is merged into plod's
main, to avoid duplicate findings. Note for plod: goose-http's `auth.goose` only
decodes/splits Basic credentials — there is no constant-time compare helper;
applications must compare themselves (goose-hash provides `equal`).

## If this session's context fills up again

Re-read this file and `tasks/094-security-audit-2026-12/` in the worktree — they
are committed and durable. Ask the maintainer to re-paste the review outputs if
needed.
