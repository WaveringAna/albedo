# Run (`albedo_ext_run`)

`"run"` ([`extension.gleam`](src/albedo_ext_run/extension.gleam), on by default)
adds supervised argument-vector process execution and job inspection to Python
kernels without shell expansion.

- **Requires**: `[]`
- **Uses**: `capability.History`, `capability.Inbox`, `capability.KernelJobs`,
  `capability.SessionState`
- **Tables**: `[]`
- **Plugins**: `ClientPlugin` (`/jobs`), `ServicePlugin`, `ToolPlugin` (`run`
  with `jobs` route), `CommandPlugin` (`/jobs`)

[`run.py`](../../python/bindings/execution/albedo_plugins/run.py) provides
`run(...)` and job handles for piping, polling output, waiting on completion,
and stopping jobs. Plugins can call `run.on_prepare_environment` during setup to
register a synchronous callback. Each `run()` calls these callbacks in
registration order before applying job overrides and resolving the program. The
[direnv extension](../direnv/README.md) uses this to refresh the environment.
Internal jobs that call `start` directly skip these callbacks.

[`run_process.py`](../../python/bindings/execution/albedo_plugins/run_process.py)
starts local subprocesses and feeds output from one job into another.

The [Nix](../nix/README.md), [mbx](../mbx/README.md), and
[Rex](../rex/README.md) plugins call `run.register_shim` during setup. Each job
resolves its [command shims](../../robot-docs/shims.md) on the resulting `PATH`
after applying its own `env` overrides.

[`service.gleam`](src/albedo_ext_run/service.gleam) serves job inspection and
control routes while core owns the job book:

- `GET /extensions/run/sessions/{id}/jobs`
- `GET /extensions/run/sessions/{id}/jobs/recent`
- `GET /extensions/run/sessions/{id}/jobs/{job}/output`
- `POST /extensions/run/sessions/{id}/jobs/{job}/stop`

See [the detached kernel](../../robot-docs/kernel.md).
