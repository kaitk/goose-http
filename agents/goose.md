# Writing Goose

Use the pinned release without editing Goose. Read its `docs/tutorial.md` before
writing code. Check `docs/goose_spec.md` and `docs/stdlib.md` for language and library
support. Follow `samples/` and `stdlib/` for flat data, references into growing arrays,
`return ... from` for errors and untyped parameters for generics.

In public examples, call methods on the value they act on, as in
`req.field_of(name)` and `out.respond(200, "text/plain", s)`. Use qualified names
in prose and for constructors, configuration, calls without an HTTP receiver and
functions already named for their resource, such as `http::lane_open`. Follow
[existing examples](../examples/README.md) for similar calls. Internal code and
tests can use plain or qualified calls.

See [C interop](../docs/c-interop.md) for shim work. Document any `extern fn` whose
C side retains or writes more than the default in spec §7.10.

Report blockers to the maintainer. For gaps that meet the
[findings criteria](../docs/goose-findings.md), include a minimal reproduction and
the pinned Goose commit. List bugs before requests, easiest fixes first in each
group. Remove findings fixed in the current pin.
