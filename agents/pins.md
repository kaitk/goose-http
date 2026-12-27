# Dependency pins

Keep existing pins while they meet the task's needs. For unreleased changes,
a work branch can pin a full commit hash to avoid tagging every iteration.

Before pushing to `main`, verify that package and compiler pins use release
tags and test that combination. A push to `main` does not require a release.
Update release examples when publishing.

## Goose

Check releases with `gh release list -R aardappel/goose --limit 3`. For a temporary
build, set `GOOSE_COMMIT` or use `goose_commit` in `scripts/goose.sh` on a branch.
Leave `goose_commit` empty on `main`.

When changing the release, update `goose_release` and the archive SHA-256 sums in
`scripts/goose.sh`. Get the digests with

```sh
gh api repos/aardappel/goose/releases/tags/<tag> -q '.assets[] | "\(.name) \(.digest)"'
```

Run `scripts/test.sh` on Linux, macOS and Windows in Git Bash for a compiler
upgrade. Update the release paths in `docs/development.md` and `.vscode/settings.json`.
Record the compiler used for public examples when releasing. Benchmark results
retain the compiler they measured.
