# Working on goose-http

## Fix the behavior callers see

- Start from the requested behavior and the current API. Reproduce a bug through
  the ordinary call or command with its defaults. Test that same path after the fix.
- Golden files describe expected output. When behavior should change, review the
  difference and update the affected expectations and docs with the fix. Investigate
  unrelated differences. Never add a flag or a test-only default to keep a bug.
- Add an option only when callers need both behaviors. Keep optional features out
  of shared structs and the request path where possible. If a fix appears to need
  a new public API, a workaround or another repository, explain the trade-off and
  propose the simpler approach before expanding scope.
- Check [current decisions](docs/decisions.md) against the code. Edit decisions
  in place. Move superseded rationale worth keeping to [history](docs/decision-history.md).
  Keep dates, timelines and old alternatives out of current decisions.

## Find the relevant guidance

- [API](docs/api.md), [patterns](docs/patterns.md), [examples](examples/README.md)
  and [architecture](docs/architecture.md) describe the package.
- Read the relevant guide before working on [Goose](agents/goose.md),
  [writing](agents/writing.md), [benchmarks](agents/benchmarks.md) or
  [pins](agents/pins.md).
- Keep shared setup in [development](docs/development.md), platform traps in
  [known issues](docs/known-issues.md) and local paths in ignored `CLAUDE.local.md`.
  Scripts must work from a clean checkout without AI tools or sibling repositories.
- Track open work in [tasks](tasks/README.md). Omit personal attribution for
  requests and decisions.

## Work safely

- Use `git worktree add ../goose-http-<topic> -b <topic> origin/main`. Remove your
  worktree after merge. Leave others' work and the parked `restart-workers` branch
  alone. Use a private scratch directory.
- Use the Edit tool for file edits to preserve encodings and line endings. Never
  edit a running script. Stop processes by PID.
- Comment on constraints and contracts that the code can't express.

## Test and push

- Prefer full dependency hashes during development. Use only release tags for
  dependency and compiler pins on `main`. Batch releases across related work.

- Run `scripts/test.sh`. Put small Goose programs in `test/<area>/`, expected
  output in `test/expected/` and compile failures in `// error:` fixtures.
- Commit with one imperative sentence of at most 72 characters, without a body
  or trailers. Push tested work to `main` without requiring a release. Record pending
  benchmarks in the task and add results when available. Revert performance
  changes that regress on `main` with an inverse commit.
