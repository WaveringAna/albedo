# Rex (`albedo_ext_rex`)

The [rex extension](src/albedo_ext_rex.gleam) requires [run](../run/README.md)
and is
[enabled by default](../../apps/albedo/src/albedo/assembly/composition/extensions.gleam).
It adds no instructions, binding, or command. Reload the session after changing
the selection.

## The session's pane

[Rex](https://www.superlogical.com/rex) commands act on the pane named by
`REX_BLOCK`, which Rex sets in the shells it opens. A kernel starts from the
daemon, so it has no pane or inherits the one that started the daemon.

The [plugin](../../python/bindings/execution/albedo_plugins/rex.py) drops the
inherited value and registers a `rex` wrapper for jobs. Before each command the
wrapper asks Rex which panes reported `albedo resume <session>`
([session restore](../../robot-docs/tui.md#terminal-session-restore)) and sets
`REX_BLOCK` to the one that reported last. `rex split` then splits the pane the
chat is in, and `rex whoami --json` prints its ID.

`REX_BLOCK` stays unset when no pane has the session open, for example when the
person is in the web client, or when the terminal client runs with a custom
`ALBEDO_HOME` and so reports no resume command. Pass `-s` and `-b` to act on
another pane.

The Mac app puts `rex` only on its own shells' `PATH`. The wrapper falls back to
the app's copy under `~/Library/Application Support`.

## Related pages

- [All topics](../../robot-docs/README.md)
- [Command shims](../../robot-docs/shims.md)
