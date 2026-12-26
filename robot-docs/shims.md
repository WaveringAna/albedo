# Command shims

The [Nix](../extensions/nix/README.md), [mbx](../extensions/mbx/README.md), and
[Rex](../extensions/rex/README.md) extensions independently wrap `nix`, `cargo`,
and `rex` for [run](../extensions/run/README.md) jobs. All are on by default. An
absolute path to the underlying executable bypasses its wrapper.

## Register a wrapper

Call [`run.register_shim`](../python/bindings/execution/albedo_plugins/run.py)
during plugin `setup`. A [spare kernel](kernel.md#fresh-spare-kernels) may
import a plugin that the session never enables. Supply a
[`Shim`](../python/bindings/execution/albedo_plugins/run_shims.py) with the
program it needs, the name it wraps and the script to install. A plugin can also
supply fallback directories and environment variables for jobs that use the
wrapper, with `job_env` for a value it learns only once a job starts. Never set
such a value in `os.environ`: a kernel whose environment changed since it
started is
[never released when idle](../python/runtime/cells/albedo_quiescence.py).

Keep the wrapper script and its lookup policy in the plugin. Start a shell
wrapper with `#!/bin/sh` and a second line beginning with
`# albedo's <program>:`, where `<program>` is the executable's filename. This
lets [run](../extensions/run/README.md) recognize a wrapper inherited from
another Albedo home even when the current build omits its plugin.

## Resolve a job's PATH

1. `run()` calls environment hooks such as
   [direnv](../extensions/direnv/README.md) and applies the job's `env`
   overrides.
2. [`prepend`](../python/bindings/execution/albedo_plugins/run_shims.py) removes
   inherited wrapper directories under this home's shim root and those it
   recognizes by their script headers in other homes. It keeps unrelated tool
   directories with the same names. It appends a fallback directory only when a
   required program is missing.
3. It checks all required programs on that unwrapped `PATH` before adding any
   wrappers. It prepends the active directories in registration order and adds
   their environment variables to the job.
4. `run()` looks up the requested program on the job's final `PATH`.

The kernel writes each wrapper on the machine where jobs run. Only Python files
travel to remote kernels. Each wrapper has a directory named for its required
program under `$ALBEDO_HOME/shims`, or `~/.albedo/shims` when `ALBEDO_HOME` is
unset.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [The detached kernel](kernel.md)
