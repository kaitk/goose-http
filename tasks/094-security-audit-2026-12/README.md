# 094: Security audit 2026-12 — findings and proposed fixes

Status: in-progress (2026-12-21: audit and PoC validation done; external
vetting received and recorded in [vetting-results.md](vetting-results.md);
fix designs agreed with Codex Astra per the maintainer's instruction
([plan-review-results.md](plan-review-results.md), and
[review-2-results.md](review-2-results.md) approving the implemented fixes
and the 03 design). **All three approved fixes implemented and committed
locally** — 01, 06 and 03 (CONTINUATION cap of 64)
each as their fix commit, with a regression test verified to fail pre-fix.
Tests: h2 14/14 + h2spec 145/145, h3 29/29 + aioquic e2e 13/13, full suite
green except two pre-existing outbound ring tests that fail identically
without the fixes. Hot-path evidence from generated-C diffs: 01 is
instruction-neutral (the clamp replaced a pre-existing max), 03 adds zero
instructions on single-frame HEADERS and ~6-8 per CONTINUATION frame, 06 adds
one branch per h3 packet; H2Conn +8 bytes. 02/04/05 remain parked at the
vetting's P2 pending maintainer confirmation, 07 docs-only endorsed)

An audit of goose-http v0.8.16 (commit `4fa11fda`) for P0/P1 vulnerabilities:
remote, pre-authentication, exploitable with an observed proof of concept.
Minors are parked, not reported. The bar and method follow the maintainer's
2026-12-21 decisions.

## Findings

All confirmed with observed PoCs on loopback, dummy data, the pinned Goose
v2026.6 compiler, macOS arm64, worktree at `v0.8.16`. PoC programs and
triggers live in the auditing session's scratch (`the audit scratch/poc/`),
not in this repository.

| Severity | Finding | Subtask | Observed evidence (short) |
|---|---|---|---|
| P0 | h2 negative stream window + final DATA aborts the process | [01](01-h2-window-abort.md) | 8,280 pre-auth bytes → exit 1, `slice bounds out of range (h2.goose:706)`; control serves 200 |
| P1 | Static-root escape via symlinks | [07](07-static-root-symlinks.md) | `GET /files/leak` → 200 + file outside root; lexical `..%2f` → 404 |
| P1 | h2 refusal RSTs bypass the reset budget | [02](02-h2-refusal-reset-budget.md) | 20,000 refusal RSTs, no GOAWAY vs 512-burst cap, connection alive |
| P1 | h2 CONTINUATION fragment CPU amplification | [03](03-h2-continuation-fragment-cpu.md) | 10.2 MB as 1M tiny fragments = 4.69 s CPU vs 0.07 s equal-wire control (67×) |
| P1 | Compression encoder pool grows, never shrinks | [04](04-compression-encoder-pool.md) | 200 held zstd streams: RSS 2 MB → 207 MB, unchanged after close |
| P1 | h1 slow-drip quadratic reparsing | [05](05-h1-slow-drip-reparse.md) | 800 KB dripped = 4.49 s CPU vs 0.01 s bulk (~450×) |
| P1 | H3 pre-auth connection-slot leak, no expiry | [06](06-h3-preauth-slot-leak.md) | 5,000 datagrams (6 MB) → +80 MB RSS, unchanged after 35 s |

Parked minors, needs-validation candidates with plans, and the refuted
checks are in [08](08-parked-needs-validation-refuted.md).

## Method

- Ten read-only unit reviews over the attack surface (parsers, h2/HPACK,
  h3/QUIC/QPACK, C shim, files/routing, bodies/forms, response/WebSocket,
  concurrency/limits, TLS + dependencies, outbound client), adapted from the
  unit-review model of Cloudflare's `security-audit-skill`.
- A CVE crawl of 2024-12-21..2026-12-21 across ntex, actix, axum, hyper,
  tokio, rustls, Go `net/http`, Node, nginx, Envoy, Apache, mapped pattern by
  pattern onto this codebase.
- Runtime validation of every candidate by the auditing agent: loopback
  servers built from this worktree, crafted byte sequences, CPU/RSS
  measurements, controls for each attack.
- An independent verifier subagent rebuilt the P0 from scratch and reproduced
  it (2/2 runs), refining the trigger conditions (see [01](01-h2-window-abort.md)).

## Status of fixes

Every fix below is **proposed, not implemented**. They are pending maintainer
review and external vetting (second opinion, performance and resilience) before
implementation. The audit branch is local only; nothing has been pushed.

Maintainer decisions so far (2026-12-21): finding 07 (symlinks) is a **docs-only
change** — no containment and no nginx-style config option (cross-platform work
and hot-path perf risk; `docs/decisions.md` rejected root-descriptor opening on
2026-12-11 for the file cache). The `docs/api.md` wording is fixed. All other
fixes remain proposed, pending vetting.

## Vetting outcome (2026-12-21)

External vetting ([vetting-results.md](vetting-results.md), main review plus a
second review of Gemini Neon's scoring) answered
[vetting-prompt.md](vetting-prompt.md). Its file:line claims were
adversarially re-checked against the code and confirmed. Outcome per finding:

| File | Audit | Vetting | State |
|---|---|---|---|
| [01](01-h2-window-abort.md) | P0 | P0 confirmed; prefers candidate A (defer) | **fixed** — candidate B (clamp `n`), endorsed by Codex Astra ([plan-review-results.md](plan-review-results.md)); regression test fails pre-fix with the original abort |
| [02](02-h2-refusal-reset-budget.md) | P1 | P2 | parked pending maintainer confirmation |
| [03](03-h2-continuation-fragment-cpu.md) | P1 | P1 provisional; per-header-block fragment limit (64) preferred | **fixed** — cap of 64 per header block, design approved by Codex Astra ([review-2-results.md](review-2-results.md)); boundary matrix test fails pre-fix exactly on the past-cap scenarios |
| [04](04-compression-encoder-pool.md) | P1 | P2 | parked pending maintainer confirmation; no silent identity fallback if ever bounded |
| [05](05-h1-slow-drip-reparse.md) | P1 | P2 | parked pending maintainer confirmation |
| [06](06-h3-preauth-slot-leak.md) | P1 | P1 confirmed; prompt release on admission failure preferred | **fixed** — datagram-loop admission ownership, endorsed by Codex Astra; regression test shows the leak pre-fix |
| [07](07-static-root-symlinks.md) | docs-only | endorsed, closed as documented behavior | done |

The vetting disagrees with the audit's severity labels on 02, 04, 05
(P1→P2) and 03 (P1→provisional); per the handoff rule these were put to the
maintainer before choosing what to implement.

Pending check (recorded per the release rule): the repo-standard `perf`
instruction/cycle benchmarks (`bench/count.sh`) run on the Linux benchmark
desktop in batches; the fixes' hot-path evidence so far is the generated-C
diffs and the local h2load before/afters recorded in files 01 and 03. The
desktop batch should confirm no regression when it next runs.
