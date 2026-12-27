# Tasks

Keep open work here. Check the task itself for remaining work, including pending
measurements and platform checks. The directory has no priority order.

Use the next number across this directory and `000-archive/`. Name the file
`NNN-short-slug.md`. For subtasks or supporting files, use a directory with that
name, a `README.md` and numbered subtasks such as `01-short-slug.md`.

```markdown
# NNN: Title

Status: todo | in-progress | done | cancelled

What needs to change and why.

## Acceptance criteria

- [ ] A verifiable outcome
```

Update the status and criteria as work progresses. Record measurements and how
to reproduce them. For cancellations, record the date and reason.

Move completed or cancelled work to `000-archive/` once nothing depends on its
path. Fix relative links when moving files. Refer to tasks by number elsewhere.
Archived tasks describe work at completion. Check the current API and architecture
before reusing an old implementation or constraint.
