# Direnv (`albedo_ext_direnv`)

The [direnv extension](src/albedo_ext_direnv.gleam) requires
[run](../run/README.md) and is
[enabled by default](../../apps/albedo/src/albedo/assembly/composition/extensions.gleam).
It uses direnv's own allow state. It adds no model binding or command. After
changing the selection, reload the session to apply it to a running kernel.

## In the kernel

[Plugin setup](../../python/bindings/execution/albedo_plugins/direnv.py)
registers `refresh` with
[`run.on_prepare_environment`](../../python/bindings/execution/albedo_plugins/run.py).
Keep registration in `setup` because a
[spare kernel](../../robot-docs/kernel.md#fresh-spare-kernels) can import the
module before it knows the session's selection.

`refresh` locates `direnv` once per kernel. When an `.envrc` may apply or a
previous environment may need unloading, it runs `direnv export json` in the
kernel's current directory. A job's `cwd` does not change that directory. The
plugin applies string values to `os.environ` and removes variables whose values
are null. Then `run()` merges the job's `env` overrides, adds
[command shims](../../robot-docs/shims.md), and looks up the program on `PATH`.

The subprocess has a 600-second timeout. An export timeout or execution error
prints a message and leaves the current environment unchanged. When a previously
loaded file becomes blocked, `refresh` attempts an unload before applying
changes. If that unload fails or returns invalid JSON, old values can remain.
The blocked message leaves the decision to allow the file to the person.

## In the TUI

The [session snapshot](../../cli/internal/daemon/sessions.go) supplies the
effective selection when chat opens and after configuration changes.
[The local prompt](../../cli/internal/tui/chat/localprompt/direnv.go) checks
`direnv status --json` when the extension becomes enabled or the chat moves,
only for a local daemon and workspace. Disabling the extension clears the
question and invalidates pending replies. When a file is blocked, the TUI
prompts the user. With an empty composer, `y` runs `direnv allow`, while `n` or
Escape dismisses the question. Denied files do not prompt.

## Related pages

- [All topics](../../robot-docs/README.md)
- [Change guidance](../../robot-docs/contributing.md)
- [Terminal client](../../robot-docs/tui.md)
