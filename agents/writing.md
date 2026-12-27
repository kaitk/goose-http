# Writing docs, tasks, and prose

Substantial doc drafts and requested prose reviews follow
`.claude/skills/google-style/SKILL.md`; other writing follows the rules below.

- `README.md` is for people who use the package: what it provides, a quick start,
  concepts, benchmark highlights, and links. Process, pins, layout, internals, and
  rules for agents go in `docs/` or `AGENTS.md` and `agents/` (2026-10-15).
- Lead with the decision, behavior, or action, then explain why. Name the responsible
  component and use concrete facts. Cut filler and repeated summaries.
- Preserve technical meaning when editing: actors, negations, conditions, numbers,
  versions, commands, paths, and identifiers. Keep decided/proposed/open,
  implemented/planned, and must/should/can distinct. Flag contradictions instead of
  silently resolving them while copyediting.
- Keep `docs/decisions.md` short and organized by topic. Edit the current choice
  and reason in place. Move superseded rationale worth retaining to
  `docs/decision-history.md` with its date. Keep plans in tasks and release
  chronology in the changelog. Update affected architecture and API docs together.
- Match the document's format. Tasks follow `tasks/README.md`, with concrete acceptance
  criteria. Use sentence-case headings, backticks for code identifiers and commands,
  and descriptive links. Wrap prose at about 90 characters.
- Use prose for connected ideas, lists for steps or separate items, and tables for
  comparisons. Keep structure proportional to the content.
