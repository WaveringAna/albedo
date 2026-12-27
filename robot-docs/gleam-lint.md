# Gleam lint

[test/checks/gleam-lint.sh](../test/checks/gleam-lint.sh) runs `albedo-lint`,
the project's glinter wrapper. The default profile in
[gleam.toml](../apps/albedo/gleam.toml) includes `apps/albedo/src/`,
`apps/albedo/test/`, the [workspace packages](workspace-packages.md) under
`packages/` and `extensions/`, and the Gleam tooling under `tools/lint/src/`,
`tools/lint/test/`, and `tools/marmot/src/`, excluding each package's `build/`
and the generated [`albedo_wire` sources](../packages/albedo_wire/README.md)
under `packages/albedo_wire/src/`. It promotes warnings to errors. The manual
profiles exclude those same workspace `build/` directories and generated modules
too. Fix generated code in the generator.
[gleam.toml](../apps/albedo/gleam.toml) and the manual profiles
([glinter-review.toml](../test/manual/glinter-review.toml) and
[glinter-all.toml](../test/manual/glinter-all.toml)) ignore the project's
`albedo_*` rules, except `albedo_package_external`, `albedo_nolint_reason`,
`albedo_test_sleep`, `albedo_function_complexity`, and
`albedo_module_complexity`, in each package's top-level test directory
(`apps/albedo/test/`, `packages/*/test/`, `extensions/*/test/`, and
`tools/*/test/`). The default profile also ignores `assert_ok_pattern`,
`avoid_panic`, `deep_nesting`, `discarded_result`, `prefer_guard_clause`,
`short_variable_name`, `string_inspect`, and `trailing_underscore` (EUnit
discovers generators by their `_test_` suffix) in those test directories;
glinter's other enabled rules and `albedo_nolint_reason` still check tests and
tooling, and the workspace project rules below target source modules in albedo's
`src/` and each workspace package's `src/`, as
[code in workspace packages](#code-in-workspace-packages) describes.
[test/quick.sh](../test/quick.sh) runs it as part of the commit gate.

## Profiles

Run `nix develop -c test/checks/gleam-lint.sh` for the default profile in
[apps/albedo/gleam.toml](../apps/albedo/gleam.toml). `--review` and `--all`
select [glinter-review.toml](../test/manual/glinter-review.toml) and
[glinter-all.toml](../test/manual/glinter-all.toml) in
[test/manual](../test/manual).
[test/checks/gleam-lint.sh](../test/checks/gleam-lint.sh) copies the chosen
profile into a temporary scratch project as `gleam.toml` and symlinks `apps`,
`packages`, `extensions`, `tools`, and `vendor` from the checkout. Those manual
profiles are standalone files for inspection rather than the default gate, and
they do not inherit settings from `apps/albedo/gleam.toml`:

- `glinter-review.toml` focuses on boundary and ownership rules, sets several
  built-in diagnostic rules and `albedo_unused_exports` to warnings without
  `warnings_as_errors`, and omits `albedo_function_complexity` and
  `albedo_module_complexity`.
- `glinter-all.toml` enables `albedo_function_complexity`,
  `albedo_module_complexity`, and glinter's broader diagnostic rules as errors
  with `warnings_as_errors = true`.

## Project rules

[albedo-lint](../tools/lint/src/albedo_lint.gleam) registers project rules in
addition to glinter's rules. The rule implementations cover
[monitored actor calls](#actor-call-rule) outside
[`albedo_process/actor_call`](../packages/albedo_process/src/albedo_process/actor_call.gleam),
[BEAM atomics bindings](#atomics-ownership-rule) outside
[`albedo_process/atomic`](../packages/albedo_process/src/albedo_process/atomic.gleam),
[base64 bindings](#base64-ownership-rule) outside
[`albedo_bytes`](../packages/albedo_bytes/src/albedo_bytes.gleam),
[unique integer bindings](#unique-integer-ownership-rule) outside
[`albedo_process`](../packages/albedo_process/src/albedo_process.gleam),
[clock access](#clock-rules) outside
[`albedo_clock`](../packages/albedo_clock/src/albedo_clock.gleam),
[runtime FFI ownership](#runtime-ffi-owner-rules) for environment variables,
external terms, and native UTF-8 conversion,
[file and path bindings](#file-ownership-rule) outside
[`albedo_file`](../packages/albedo_file/src/albedo_file.gleam),
[daemon and extension logging](#logging-ownership-rule) through
[`albedo_env/log`](../packages/albedo_env/src/albedo_env/log.gleam) and
[`albedo_sdk/log`](../packages/albedo_sdk/src/albedo_sdk/log.gleam),
[OS bindings](#os-ownership-rule) outside
[`albedo_env`](../packages/albedo_env/src/albedo_env.gleam),
[raw process kills](#process-kill-rule) outside
[`albedo_process`](../packages/albedo_process/src/albedo_process.gleam),
[process-dictionary bindings](#process-local-ownership-rule) outside
[`albedo_process/local`](../packages/albedo_process/src/albedo_process/local.gleam)
and
[`albedo_process/flag`](../packages/albedo_process/src/albedo_process/flag.gleam),
[store lock order and SQL read/write separation](#store-discipline-rule),
[unchecked identity casts](#unchecked-cast-rule),
[dynamic atom creation](#dynamic-atom-creation-rule),
[text scalar operations](#text-and-token-rules) outside
[`albedo_bytes/scalars`](../packages/albedo_bytes/src/albedo_bytes/scalars.gleam),
[text decisions and token estimates](#text-and-token-rules),
[core imports of extension modules](../tools/lint/src/albedo_lint/rules/architecture/core_extension_import.gleam),
[extension isolation](#extension-isolation-rule),
[core subsystem layering](#core-subsystem-layering-rule),
[workspace package DAG layering](#package-layering-rule),
[banned stdlib wrapper bypasses](#banned-stdlib-rule),
[process-wide registrations and Erlang headers](#process-wide-registration-checks),
[nolint directive reasons](#nolint-reason-rule),
[test sleeps](#test-sleep-rule),
[function and module complexity](#complexity-rules),
[API lock-in rules](#api-lock-in-rules),
[daemon HTTP wire encoding](#http-json-object-rule),
[refusal ownership](#refusal-ownership-rule),
[package bindings](#package-bindings),
[extension spawns](#extension-spawn-rule),
[extension storage](#extension-storage-rules),
[extension capabilities](#extension-capability-rule), and
[unused exports](#unused-exports-rule). Their configured severities and built-in
rules are in `gleam.toml`. See [test execution](testing.md) for the full gate.

## Code in workspace packages

[`layout`](../tools/lint/src/albedo_lint/layout.gleam) is the single module that
defines where albedo's code lives. A source file under albedo's `src/` or under
a workspace package's `src/` defines the module named by its path below `src/`,
so `packages/albedo_sdk/src/albedo_sdk/capability.gleam` defines
`albedo_sdk/capability`. Tests define no module and are not source.

`layout` classifies modules by path:

- **SDK.** Modules named `albedo_sdk` or `albedo_sdk/...`.
  `layout.is_sdk_module` decides membership, and rules query it instead of
  matching prefixes themselves.
- **Extensions.** Every module path under `albedo_ext_<dir>`, including its top
  module, and every source of the package `albedo_ext_<dir>` (its Erlang
  included) belong to `<dir>`.
- **Shared extension libraries.** One of `layout.libraries`, such as
  `albedo_lcm`, with the modules under it. A library belongs to no extension,
  and `layout.library_tables` names the extension directory that owns its
  tables.
- **Extension registry.** The module `albedo/assembly/composition/extensions`.

Rules, the [lint index](../tools/lint/src/albedo_lint/index.gleam), and the
[capability table](#extension-capability-rule) decide through `layout`'s
functions. Owners, edges, and scopes are module paths rather than file paths, so
a module moved into a package with its name kept stays covered and keeps its
exemptions. Renaming a module changes its module path, so the commit that
renames a module must update the lint's module paths with it.

The rule tests in
[package_rules_test.gleam](../tools/lint/test/albedo_lint/architecture/package_rules_test.gleam)
write fixtures where the SDK and extensions live, placing the SDK in its package
and each extension package under its package module name. Those tests verify
that forbidden core imports, bindings, registrations, raw store uses, tables,
clock reads, text cuts, text decisions, and token estimates are still refused
there, that the real SDK's capability table loads from the package, and that the
index finds the checkout's existing extensions with their tables, constructors,
and declared capabilities.
[capability_rules_test.gleam](../tools/lint/test/albedo_lint/safety/capability_rules_test.gleam)
checks an undeclared capability read in an extension package the same way.

The capability table is found by the module path `albedo_sdk/capability`. When
no source defines it, or when it declares no capability or no field, and the
project has an extension constructor, the lint stops with an error rather than
checking every extension against an empty table. A project with no extension
constructor, such as a fixture for another rule, gets an empty table.

## Memory

glinter lints each module in its own Erlang process and starts every module's
process at once. Each process receives a copy of the module's syntax tree and of
every rule's closure, one copy per rule, because copying between Erlang
processes shares no terms. Do not hold the
[lint index](../tools/lint/src/albedo_lint/index.gleam) or another large value
in a rule's closure, because every module's process would copy it once for each
rule.

The index stores its facts in `persistent_term`, and a rule holds an `Index`
handle that reads them in place. Build the index with `index.scoped`, which
releases the facts when its body returns, and do not keep the handle past that
body. glinter's own syntax-tree copies remain, so peak memory still grows with
the source tree. Measure a change with
`/usr/bin/time -v test/checks/gleam-lint.sh` before and after modifying rules.

## Actor call rule

[`albedo_actor_call`](../tools/lint/src/albedo_lint/rules/safety/actor_call.gleam)
enforces monitored actor calls outside
[`albedo_process/actor_call`](../packages/albedo_process/src/albedo_process/actor_call.gleam).
It is an error in the default profile and checks every first-party source module
(`layout.is_source` over `index.paths_of`), so an identical file in `test/` or
in `albedo_process/actor_call` never hides a source finding.

- It flags qualified calls, value references, and unqualified imports of
  `gleam/otp/actor.call`, `gleam/otp/actor.call_forever`,
  `gleam/erlang/process.call`, and `gleam/erlang/process.call_forever` under any
  import alias, reading expressions through
  [`expressions.gleam`](../tools/lint/src/albedo_lint/expressions.gleam).
- Use `albedo_process/actor_call.try_call` or `await_reply` so timeouts and dead
  callees return `Result(_, CallError)` instead of panicking.
- See
  [actor_call_test.gleam](../tools/lint/test/albedo_lint/safety/actor_call_test.gleam)
  for the rule tests.

## Extension spawn rule

[`albedo_extension_spawn`](../tools/lint/src/albedo_lint/rules/safety/extension_spawn.gleam)
enforces outbound network route propagation on processes spawned by extensions
and shared libraries (`layout.extension_of` and `layout.library_of` over
`layout.is_source` paths). It is an error in the default and review profiles.

- Outbound routing in
  [`albedo_sdk/network_context`](../packages/albedo_sdk/src/albedo_sdk/network_context.gleam)
  lives in the calling process's dictionary and is not inherited by raw process
  spawns.
- The rule flags qualified calls, value references, and unqualified imports of
  `gleam/erlang/process.spawn` and `gleam/erlang/process.spawn_unlinked` under
  any import alias, reading expressions through
  [`expressions.gleam`](../tools/lint/src/albedo_lint/expressions.gleam).
- Use `albedo_sdk/network_context.spawn` or `network_context.spawn_unlinked` so
  spawned workers carry the caller's outbound route.
- See
  [extension_spawn_test.gleam](../tools/lint/test/albedo_lint/safety/extension_spawn_test.gleam)
  for the rule tests.

## Clock rules

[`albedo_clock`](../tools/lint/src/albedo_lint/rules/ownership/clock.gleam)
enforces clock and timer ownership outside
[`albedo_clock`](../packages/albedo_clock/src/albedo_clock.gleam). In
`albedo_clock`, clock readings such as `system_ms`, `system_seconds`,
`monotonic_ms`, `monotonic_us`, and `os_system_ms` are never scaled, while
`ALBEDO_TEST_TIME_SCALE` (`albedo_clock.set_scale`) scales delays through
`albedo_clock.delay_ms`, `albedo_clock.sleep`, and `albedo_clock.send_after`:

- It flags imports of `gleam/time/timestamp` and `@external(erlang, ...)` clock
  bindings to `erlang`, `os`, or `calendar` time functions (`system_time`,
  `monotonic_time`, `timestamp`, `universaltime`, `local_time`, `now`, `time`,
  `localtime_to_universaltime`, and `universaltime_to_localtime`).
- It flags any call, value reference, or unqualified import of
  `albedo_clock.os_system_ms` anywhere outside `albedo_clock` so non-clock code
  uses `albedo_clock.system_ms` or `albedo_clock.system_seconds` rather than raw
  OS wall time (neither wall-clock reader is scaled).
- For `gleam/erlang/process.sleep` and `process.send_after`, the rule checks
  calls, value references, and unqualified imports separately against the module
  and function pairs in `unscaled_edges`. These exceptions cover real OS,
  socket, and daemon deadlines and delays already scaled once, such as the warm
  extension's scheduled ping. Use `albedo_clock.sleep`,
  `albedo_clock.send_after`, or `albedo_clock.delay_ms` for simulated time.

## Runtime FFI owner rules

Three rules keep shared Erlang runtime bindings inside their owning packages
across `apps/albedo` and workspace packages. All three are errors in the default
profile and filter `index.paths_of(index, source)` through `layout.is_source`
and `layout.module_of` so a test file or an exempt edge never hides a finding in
another source module.

- [`albedo_env_owner`](../tools/lint/src/albedo_lint/rules/ownership/env_owner.gleam)
  flags `@external(erlang, "os", ...)` bindings to `getenv`, `putenv`,
  `unsetenv`, and `env` outside
  [`albedo_env`](../packages/albedo_env/src/albedo_env.gleam), with zero
  exceptions. Use `albedo_env` (`lookup`, `get`, `set`, `unset`, `all`, or
  `raw_env`).
- [`albedo_term_codec`](../tools/lint/src/albedo_lint/rules/storage/term_codec.gleam)
  flags `@external(erlang, "erlang", ...)` bindings to `term_to_binary` and
  `binary_to_term` outside
  [`albedo_bytes/term_codec`](../packages/albedo_bytes/src/albedo_bytes/term_codec.gleam).
  The sole explicit edge covers `albedo/assembly/composition/extension_cache`
  for `binary_to_term` only (its sealed-build cache contains closures for
  unloaded beams, which `binary_to_term([safe])` refuses).
- [`albedo_unicode_owner`](../tools/lint/src/albedo_lint/rules/ownership/unicode_owner.gleam)
  flags `@external(erlang, "unicode", "characters_to_binary")` outside
  [`albedo_bytes`](../packages/albedo_bytes/src/albedo_bytes.gleam) and
  [`albedo_bytes/text`](../packages/albedo_bytes/src/albedo_bytes/text.gleam).
  Tier-0 leaf packages below `albedo_bytes` (`albedo_env`, `albedo_protect`, and
  `aws_event_stream`) are listed in the rule's `edges`. Use `albedo_bytes/text`
  (`from_characters`, `to_string`, or `to_raw_bytes`), `albedo_bytes.utf8`, or
  `gleam/erlang/charlist.to_string`.

The rule tests in
[runtime_ffi_owners_test.gleam](../tools/lint/test/albedo_lint/ownership/runtime_ffi_owners_test.gleam)
verify violations, owner exemptions, per-function and leaf-package edges, and
twin-file behavior.

## File ownership rule

[`albedo_file_owner`](../tools/lint/src/albedo_lint/rules/ownership/file_owner.gleam)
enforces [`albedo_file`](../packages/albedo_file/src/albedo_file.gleam) as the
single owner of Erlang file and path bindings (`file:*`, `filename:*`, and
`filelib:*`). It is an error in the default profile and checks every source
module outside `albedo_file` and `albedo_file/*`.

- It flags `@external(erlang, "file"|"filename"|"filelib", _)` in any source
  module (`layout.is_source` over `index.paths_of`), so an identical file in
  `test/`, in `albedo_file`, or in an edge module never hides a source finding.
- For `file:open`, `file:read`, and `file:close`, the diagnostic points
  sequential readers to `albedo_file.with_reader`, which closes the descriptor
  after the callback. For `file:read_file`, it names the whole-file readers.
  Modules that require other low-level descriptor I/O, `file:set_cwd`,
  `filelib:wildcard`, raw-mode `file:copy`, or sit below `albedo_file` in the
  package dependency graph are listed in `edges` per
  `#(erlang_module, erlang_function)` with a one-line reason. Even an edge
  module cannot bind high-level path or whole-file operations outside its listed
  functions, and `albedo-lint --check-allowlists` fails if any listed edge no
  longer matches a declaration. See
  [`file_owner.gleam`](../tools/lint/src/albedo_lint/rules/ownership/file_owner.gleam)
  for the current allow-list and
  [file_owner_test.gleam](../tools/lint/test/albedo_lint/ownership/file_owner_test.gleam)
  for the rule tests.

## Logging ownership rule

[`albedo_logging_owner`](../tools/lint/src/albedo_lint/rules/ownership/logging_owner.gleam)
enforces [`albedo_env/log`](../packages/albedo_env/src/albedo_env/log.gleam) (in
core daemon modules) and
[`albedo_sdk/log`](../packages/albedo_sdk/src/albedo_sdk/log.gleam) (in SDK and
extension modules) as the diagnostic logging path. It is an error in the default
profile and checks every first-party source module (`layout.is_source` over
`index.paths_of`).

- It flags qualified calls, value references, and unqualified imports of
  `gleam/io.{print, print_error, println, println_error}` outside its explicit
  `edges` list, reading expressions through
  [`expressions.gleam`](../tools/lint/src/albedo_lint/expressions.gleam).
- It flags `@external(erlang, "logger", ...)` logging bindings (`debug`, `info`,
  `notice`, `warning`, `error`, `critical`, `alert`, `emergency`, `log`, and
  `macro_log`) outside
  [`albedo_env/log`](../packages/albedo_env/src/albedo_env/log.gleam). Handler
  configuration bindings such as `logger:get_handler_config` stay allowed.
- Modules that print CLI protocol output, startup banners, periodic summaries,
  structured stdout logs, exact stderr refusals before halting, or sit below
  `albedo_env` are listed in `edges` per `gleam/io` function with a one-line
  reason. An edge module cannot call unlisted `gleam/io` functions.
- `albedo-lint --check-allowlists` calls `logging_owner.stale_edges` and fails
  if any listed edge module is unreadable, cannot be parsed, is missing, or no
  longer uses that `gleam/io` function. Both the lint rule and `stale_edges`
  treat typed or locally constructed record fields (such as a local record
  `io.println`) consistently as record accesses rather than `gleam/io` calls.
  See
  [`logging_owner.gleam`](../tools/lint/src/albedo_lint/rules/ownership/logging_owner.gleam)
  for the current allow-list and
  [logging_owner_test.gleam](../tools/lint/test/albedo_lint/ownership/logging_owner_test.gleam)
  for the rule tests.

## OS ownership rule

[`albedo_os_owner`](../tools/lint/src/albedo_lint/rules/ownership/os_owner.gleam)
locks down every non-environment Gleam `@external(erlang, "os", ...)` binding
across albedo and its workspace packages (`albedo_env_owner` covers `getenv`,
`putenv`, `unsetenv`, and `env`). It is an error in the default and review
profiles and checks every first-party Gleam source module (`layout.is_source`
over `index.paths_of`); direct Erlang modules such as `albedo_inspect.erl` and
`albedo_file_contained_ffi.erl` are outside this Gleam AST check.

- It bans `@external(erlang, "os", "cmd")` unconditionally across all `src/`
  modules, including `albedo_env`. Use
  [`albedo_ports/subprocess`](../packages/albedo_ports/src/albedo_ports/subprocess.gleam)
  (`execute` or `run_with_environment`) or
  [`albedo_ports`](../packages/albedo_ports/src/albedo_ports.gleam)
  (`open`/`collect`/`kill`) for argv-safe, timeout-bounded child processes.
- It flags `@external(erlang, "os", "getpid" | "type")` outside
  [`albedo_env`](../packages/albedo_env/src/albedo_env.gleam) (and its explicit
  edges). Use `albedo_env.os_pid()` and `albedo_env.os_type()` (`OsFamily`).
- It flags all other non-env `os:*` bindings outside `edges`: `albedo_clock`
  (`system_time`) and `albedo_ports` (`find_executable`).
- `albedo-lint --check-allowlists` calls `os_owner.stale_edges` and fails if any
  listed edge module is unreadable, cannot be parsed, is missing, or no longer
  declares that external.
- See
  [os_base64_owner_test.gleam](../tools/lint/test/albedo_lint/ownership/os_base64_owner_test.gleam)
  for the rule tests.

## Process kill rule

[`albedo_process_kill`](../tools/lint/src/albedo_lint/rules/ownership/process_kill.gleam)
enforces [`albedo_process`](../packages/albedo_process/src/albedo_process.gleam)
as the owner of `gleam/erlang/process.kill` across first-party source modules
(`layout.is_source` over `index.paths_of`, covering `apps/*/src/`,
`packages/*/src/`, and `extensions/*/src/`). It is an error in the default and
review profiles.

- It flags qualified calls, value references, and unqualified imports of
  `gleam/erlang/process.kill` under any import alias outside `albedo_process`,
  `albedo_process/*`, and its explicit `edges` list, reading expressions through
  [`expressions.gleam`](../tools/lint/src/albedo_lint/expressions.gleam).
- Use `albedo_process.unlink_and_kill(pid)` when stopping linked workers so an
  exit signal does not terminate the caller. For legitimate unlinked or
  self-kill call sites, add a reasoned
  `// nolint: albedo_process_kill -- <reason>` directive.
- Same-tier workspace modules in `albedo_http` (tier 2, equal to
  `albedo_process`) cannot depend on `albedo_process` without violating
  `albedo_package_layers` and are listed in `edges` with a one-line reason.
  `albedo-lint --check-allowlists` calls `process_kill.stale_edges` and fails if
  any listed edge module is unreadable, cannot be parsed, is missing, or no
  longer references `process.kill`.
- See
  [process_kill_test.gleam](../tools/lint/test/albedo_lint/ownership/process_kill_test.gleam)
  for the rule tests.

## Process-local ownership rule

[`albedo_process_local_owner`](../tools/lint/src/albedo_lint/rules/ownership/process_local_owner.gleam)
enforces
[`albedo_process/local`](../packages/albedo_process/src/albedo_process/local.gleam)
and
[`albedo_process/flag`](../packages/albedo_process/src/albedo_process/flag.gleam)
as the owners of Erlang process-dictionary access (`erlang:get`, `erlang:put`,
and `erlang:erase`). It is an error in the default profile and checks every
first-party source module (`layout.is_source` over `index.paths_of`).

- It flags `@external(erlang, "erlang", "get" | "put" | "erase")` outside
  `albedo_process/local`, `albedo_process/flag`, and its explicit `edges` list.
- Use `albedo_process/local` (`key`, `get`, `put`, `take`, `with_value`, `peek`)
  for typed process-local entries or `albedo_process/flag` (`set`, `is_set`,
  `clear`) for per-process boolean flags.
- Lower-tier workspace packages that do not depend on `albedo_process`
  (`albedo_http` and `albedo_property`) are listed in `edges` per function with
  a one-line reason. `albedo-lint --check-allowlists` calls
  `process_local_owner.stale_edges` and fails if any listed edge module is
  unreadable, cannot be parsed, is missing, or no longer declares that external.
  See
  [`process_local_owner.gleam`](../tools/lint/src/albedo_lint/rules/ownership/process_local_owner.gleam)
  for the current allow-list and
  [process_local_owner_test.gleam](../tools/lint/test/albedo_lint/ownership/process_local_owner_test.gleam)
  for the rule tests.

## Atomics ownership rule

[`albedo_atomics_owner`](../tools/lint/src/albedo_lint/rules/ownership/atomics_owner.gleam)
enforces
[`albedo_process/atomic`](../packages/albedo_process/src/albedo_process/atomic.gleam)
as the single owner of BEAM `atomics:*` bindings across albedo and its workspace
packages. It is an error in the default and review profiles, checks every
first-party source module (`layout.is_source` over `index.paths_of`), and has
zero exceptions.

- It flags any `@external(erlang, "atomics", _)` outside
  `albedo_process/atomic`.
- Use `albedo_process/atomic` (`new`, `new_unsigned`, `get`, `put`, `add`,
  `sub_get`, `compare_exchange`) instead of declaring direct `atomics`
  externals.
- See
  [runtime_primitives_owner_test.gleam](../tools/lint/test/albedo_lint/ownership/runtime_primitives_owner_test.gleam)
  for the rule tests.

## Base64 ownership rule

[`albedo_base64_owner`](../tools/lint/src/albedo_lint/rules/ownership/base64_owner.gleam)
enforces [`albedo_bytes`](../packages/albedo_bytes/src/albedo_bytes.gleam) as
the single owner of Erlang `base64:*` bindings across albedo and its workspace
packages. It is an error in the default and review profiles, checks every
first-party source module (`layout.is_source` over `index.paths_of`), and has
zero exceptions.

- It flags any `@external(erlang, "base64", _)` outside `albedo_bytes`.
- Use `albedo_bytes.base64_decode` (standard base64 with whitespace skipping and
  required padding), `albedo_bytes.base64_url_decode` (unpadded URL-safe
  base64), or `gleam/bit_array` (`base64_encode`, `base64_decode`,
  `base64_url_encode`) instead of declaring direct `base64` externals.
- See
  [os_base64_owner_test.gleam](../tools/lint/test/albedo_lint/ownership/os_base64_owner_test.gleam)
  for the rule tests.

## Unique integer ownership rule

[`albedo_unique_integer_owner`](../tools/lint/src/albedo_lint/rules/ownership/unique_integer_owner.gleam)
enforces [`albedo_process`](../packages/albedo_process/src/albedo_process.gleam)
as the owner of `erlang:unique_integer` across albedo and its workspace
packages. It is an error in the default and review profiles and checks every
first-party source module (`layout.is_source` over `index.paths_of`).

- It flags `@external(erlang, "erlang", "unique_integer")` outside
  `albedo_process` and its explicit `edges` list.
- Use `albedo_process.unique_integer`, `unique_positive_integer`, or
  `unique_monotonic_positive_integer` instead of declaring direct
  `erlang:unique_integer` externals.
- `albedo_bytes/ids` (tier 1, below `albedo_process` at tier 2) is the sole
  explicit edge. `albedo-lint --check-allowlists` calls
  `unique_integer_owner.stale_edges` and fails if any listed edge module is
  unreadable, cannot be parsed, is missing, or no longer declares
  `erlang:unique_integer`.
- See
  [runtime_primitives_owner_test.gleam](../tools/lint/test/albedo_lint/ownership/runtime_primitives_owner_test.gleam)
  for the rule tests.

## Store discipline rule

[`albedo_store_discipline`](../tools/lint/src/albedo_lint/rules/storage/store_discipline.gleam)
enforces two storage invariants from [Change Albedo](contributing.md) across all
first-party source modules (`layout.is_source` over `index.paths_of`). It is an
error in the default profile.

- **Writer lock order.** Inside any callback passed to `store.query`,
  `store.query_then` (both `run` and `delivered`), `store.writing`,
  `storage.query`, `storage.query_then`, or `storage.writing` (whether an inline
  `fn`, a locally bound callback variable in the same function/block, a `use`
  binding, a pipe or piped capture, or a direct function argument), the rule
  flags calls or references to lock-taking or settings-reading functions in
  `albedo_sdk/settings_store`, `albedo_sdk/settings_documents`,
  `albedo_sdk/settings`, `albedo/platform/settings/settings`,
  `albedo/platform/settings/capability_preferences`, and
  `albedo/platform/settings/composition`. Eagerly evaluated capture arguments
  run before the writer callback and are not flagged as running inside it; local
  bindings shadow unqualified imports before resolution. Always take the
  settings lock before entering a store writer callback, or read published
  defaults from SQLite.
- **SQL read/write separation.** The
  [lint index](../tools/lint/src/albedo_lint/index.gleam) classifies every
  Marmot `.sql` source in `persistent_term` (`index.sql_kind`) by tokenizing
  with `sql.tokens` (stripping comments and string literals), splitting
  top-level statements on `;`, and inspecting each statement head:
  `WITH [RECURSIVE] ...` walks past CTE definitions to the main verb; `EXPLAIN`
  and `EXPLAIN QUERY PLAN` classify the inner statement; bare read-only
  `PRAGMA name` (without `=`, `(`, or a mutating pragma such as
  `wal_checkpoint`) is `SqlRead`, while parameterized or assigned `PRAGMA` forms
  are `SqlWrite`; `SELECT` and `VALUES` are `SqlRead`; mutating verbs (`INSERT`,
  `UPDATE`, `DELETE`, `REPLACE`, `CREATE`, `DROP`, `ALTER`, `REINDEX`, `VACUUM`,
  `ANALYZE`, `ATTACH`, `DETACH`, `BEGIN`, `COMMIT`, `END`, `ROLLBACK`,
  `SAVEPOINT`, `RELEASE`) are `SqlWrite`; and any unclassified non-fragment
  statement is `SqlUnknown`. Inside any `store.reading`, `storage.reading`,
  `store.snapshot`, or `storage.snapshot` callback (including captures, local
  bindings, and piped arguments), the rule flags any call to a write or
  unclassified SQL query. Inside any `store.query`, `storage.query`,
  `store.writing`, or `storage.writing` callback whose body runs only a single
  read SQL query with no writes, transactions, `after_commit`, or other helper
  calls that could write, the rule flags it as a pure read queued behind the
  shared writer. Run pure reads through `reading` or `snapshot` instead.
- See
  [store_discipline_test.gleam](../tools/lint/test/albedo_lint/storage/store_discipline_test.gleam)
  for the rule tests.

## Unchecked cast rule

[`albedo_unchecked_cast`](../tools/lint/src/albedo_lint/rules/safety/unchecked_cast.gleam)
flags `@external(erlang, "gleam_stdlib", "identity")` bindings in first-party
source modules (`layout.is_source` over `index.paths_of`, covering `apps/*/src`,
`packages/*/src`, and `extensions/*/src`). It is an error in the default
profile.

- Use
  [`albedo_bytes/term.to_dynamic`](../packages/albedo_bytes/src/albedo_bytes/term.gleam)
  for upcasts to `Dynamic`, `gleam/dynamic/decode` for decoding dynamic terms,
  [`albedo_process.decode_pid`](../packages/albedo_process/src/albedo_process.gleam)
  and `albedo_process.pid_decoder` for Erlang pids, and
  [`albedo_bytes.utf8`](../packages/albedo_bytes/src/albedo_bytes.gleam) or
  `albedo_bytes.utf8_lossy` for UTF-8 text.
- Genuinely unavoidable FFI coercions are listed in `reviewed` per
  `#(module, function, signature)` with a one-line reason, so an allow-listed
  module cannot add a second unreviewed cast or widen an allow-listed cast's
  type signature.
- `test/checks/gleam-lint.sh` runs `albedo-lint --check-allowlists`, which calls
  `unchecked_cast.stale_entries` and fails on any allow-list entry whose module
  is missing, cannot be parsed, or no longer declares that
  `gleam_stdlib:identity` binding with its reviewed signature. Delete or update
  the entry when changing a cast.
- See
  [`unchecked_cast.gleam`](../tools/lint/src/albedo_lint/rules/safety/unchecked_cast.gleam)
  for the current allow-list and
  [unchecked_cast_test.gleam](../tools/lint/test/albedo_lint/safety/unchecked_cast_test.gleam)
  for the rule tests.

## Dynamic atom creation rule

[`albedo_dynamic_atom`](../tools/lint/src/albedo_lint/rules/safety/dynamic_atom.gleam)
guards against unbounded BEAM atom table growth across first-party source
modules (`layout.is_source` over `index.paths_of`, covering `apps/*/src`,
`packages/*/src`, and `extensions/*/src`). It is an error in the default and
review profiles.

- It flags any call to `gleam/erlang/atom.create` (qualified, aliased, or
  unqualified, including pipes `expr |> atom.create` / `expr |> atom.create(_)`)
  whose argument is not a plain string literal, any standalone capture
  (`atom.create(_)`) or value reference (`atom.create`, shorthand fields,
  constants, `assert` / `let assert` / `echo` messages, bit-array size options),
  and any `@external(erlang, "erlang", "binary_to_atom" | "list_to_atom")`
  declaration outside its explicit `edges` list.
- Plain literal calls (`atom.create("ok")`, `"ok" |> atom.create`) and
  `atom.get(name)` (`erlang:binary_to_existing_atom`) are allowed. For closed
  OTP tags, follow the
  [typed binding rule](contributing.md#write-gleam-and-keep-values-typed).
- The rule also rejects raw `Atom` and `List(Atom)` selector arguments in
  bindings for `erlang:system_info`, `port_info`, `process_info`, `fun_info`,
  `ets:info`, the options of `binary:split/3`, and the method of
  `httpc:request/4,5`. It checks the declared argument type, including renamed
  imports.
- Only opt-in inspection may create dynamic atoms for its distribution node name
  and cookie. The exception in `edges` names the exact module and target.
- `albedo-lint --check-allowlists` calls `dynamic_atom.stale_edges` and fails if
  any listed edge module is unreadable, cannot be parsed, is missing, or no
  longer performs that dynamic atom creation. Both the lint rule and
  `stale_edges` handle lexical shadowing of unqualified imports and local
  record-field shadowing consistently (checking `create` per constructor and
  requiring every variant of a typed local record to share `create`). Because
  the rule is syntax-only, a local variable named `atom` holding an imported
  record type or a function return value with a `.create` field can still match
  `atom.create`; alias `gleam/erlang/atom` or rename the local to avoid the
  ambiguity.
- See
  [`dynamic_atom.gleam`](../tools/lint/src/albedo_lint/rules/safety/dynamic_atom.gleam)
  for the current allow-list and
  [dynamic_atom_test.gleam](../tools/lint/test/albedo_lint/safety/dynamic_atom_test.gleam)
  for the rule tests.

## Nolint reason rule

[`albedo_nolint_reason`](../tools/lint/src/albedo_lint/rules/quality/nolint_reason.gleam)
scans every linted `.gleam` file, including tests and `tools/`, and flags any
`// nolint:` or `/// nolint:` directive that omits a non-empty explanation after
`--` (such as
`// nolint: albedo_text_scalars -- Page offsets count graphemes.`). It is an
error in the default profile and is not ignored in test directories.

The scanner tracks string literals across lines so `// nolint:` text inside
single-line or multi-line strings does not trigger a finding, and it ignores
module doc comments (`//// ...`) as well as ordinary comments that mention
`nolint` in prose without a `nolint:` prefix. Rule tests live in
[nolint_reason_test.gleam](../tools/lint/test/albedo_lint/quality/nolint_reason_test.gleam).

## Test sleep rule

[`albedo_test_sleep`](../tools/lint/src/albedo_lint/rules/quality/test_sleep.gleam)
flags `gleam/erlang/process.sleep` across Gleam test directories
(`apps/*/test/`, `packages/*/test/`, `extensions/*/test/`, and top-level
`test/`). It is an error in the default profile and is not ignored in test
directories. Production source modules remain checked by `albedo_clock`.

- It flags qualified calls, value references, and unqualified imports of
  `gleam/erlang/process.sleep` under any import alias, reading expressions
  through
  [`expressions.gleam`](../tools/lint/src/albedo_lint/expressions.gleam).
  `process.sleep_forever` is allowed.
- Prefer subject receives, process monitors, or explicit writer/mailbox gates
  over fixed wall-clock delays. For genuine polling helpers, timer/deadline
  fixtures, or negative-assertion settle windows, add a reasoned
  `// nolint: albedo_test_sleep -- <reason>` directive (verified by
  `albedo_nolint_reason`).
- See
  [test_sleep_test.gleam](../tools/lint/test/albedo_lint/quality/test_sleep_test.gleam)
  for the rule tests.

## Complexity rules

[`albedo_function_complexity`](../tools/lint/src/albedo_lint/rules/quality/complexity.gleam)
and
[`albedo_module_complexity`](../tools/lint/src/albedo_lint/rules/quality/complexity.gleam)
enforce cyclomatic complexity bounds in place of glinter's built-in
`function_complexity` and `module_complexity` rules (which stay `"off"` across
all three profiles). [albedo-lint](../tools/lint/src/albedo_lint.gleam)
registers each complexity rule only when the active profile sets a severity for
it. Both are errors in [apps/albedo/gleam.toml](../apps/albedo/gleam.toml) and
[glinter-all.toml](../test/manual/glinter-all.toml), and neither is ignored in
top-level test directories.
[glinter-review.toml](../test/manual/glinter-review.toml) omits both complexity
rules.

- **`albedo_function_complexity`** computes McCabe cyclomatic complexity
  (`1 + decision points`) for each function body with a cap of `10`.
- **`albedo_module_complexity`** sums decision points across all functions in a
  module with a cap of `100`, so extracting a zero-branch helper does not
  increase module complexity.

Decision points are counted from the parsed module as follows:

- Short-circuit boolean operators `&&` and `||` add `1` each.
- `case` expressions add `0` arm cost for `0` or `1` clauses, `1` arm cost for
  `3` or more clauses when every clause is a flat leaf (no guard and `0`
  internal decision points in its body, so exhaustive flat sum-type lookups and
  pure dispatch tables are not penalized for type size), and `clauses - 1` arm
  cost otherwise.
- Every clause guard adds `1` plus any decision points inside the guard
  expression.
- Nested decision points inside `case` subjects, guards, clause bodies,
  closures, blocks, `assert` and `let assert` messages, `panic`, `todo`, and
  `echo` messages, bit-string sizes, and record updates are all included.

See
[complexity_test.gleam](../tools/lint/test/albedo_lint/quality/complexity_test.gleam)
for the rule tests.

## API lock-in rules

Three rules enforce safe wrapper APIs across `apps/albedo` and workspace
packages. All three are errors in the default profile, filter
`index.paths_of(index, source)` through `layout.is_source` and
`layout.module_of` so test files and exempt owners never mask a `src/` finding,
and read qualified calls, value references, import aliases, and unqualified
imports through `expressions.member_references` in
[`expressions.gleam`](../tools/lint/src/albedo_lint/expressions.gleam):

- [`albedo_sqlite_close`](../tools/lint/src/albedo_lint/rules/storage/sqlite_close.gleam)
  flags `sqlight.close` outside
  [`albedo_sqlite`](../packages/albedo_sqlite/src/albedo_sqlite.gleam). Use
  `albedo_sqlite.close` so unreferenced statements finalize before the
  connection closes.
- [`albedo_resolve_within`](../tools/lint/src/albedo_lint/rules/safety/resolve_within.gleam)
  flags `albedo_file.resolve_within` outside
  [`albedo_file`](../packages/albedo_file/src/albedo_file.gleam). Use
  `albedo_file.read_within` so containment is enforced when opening the file.
- [`albedo_http_options`](../tools/lint/src/albedo_lint/rules/quality/http_options.gleam)
  flags `albedo_http.options` outside
  [`albedo_sdk/network_context`](../packages/albedo_sdk/src/albedo_sdk/network_context.gleam),
  [`albedo_http`](../packages/albedo_http/src/albedo_http.gleam), and modules
  under `albedo_http/`. Use `network_context.connection_options()` so outbound
  requests inherit the process route and trusted roots.

The rule tests in
[api_lockins_test.gleam](../tools/lint/test/albedo_lint/architecture/api_lockins_test.gleam)
verify direct calls, pipes, value references, aliases, unqualified imports,
owner exemptions, and twin-file behavior.

## Unused exports rule

[`albedo_unused_exports`](../tools/lint/src/albedo_lint/rules/architecture/unused_exports.gleam)
is an index-backed dead-export check that replaces glinter's slower built-in
`unused_exports` across the monorepo (built-in `unused_exports` is `"off"` in
both `gleam.toml` and the manual review/all profiles). It runs as a glinter
`ProjectRule` and checks `pub fn` and `pub const` declarations in every
first-party source module (`layout.any_source_module_of` per exact file path,
covering `apps/*/src/`, `packages/*/src/`, `extensions/*/src/`, and
`tools/*/src/`), so byte-identical twin files are checked independently with no
cross-file false positives. It intentionally does not flag `pub type`
declarations, because callers frequently rely on Gleam's type inference without
naming an exported opaque or return type in syntax.

- The [lint index](../tools/lint/src/albedo_lint/index.gleam) precomputes the
  cross-module reference set and each file's public declarations once in
  parallel through
  [`export_refs.gleam`](../tools/lint/src/albedo_lint/export_refs.gleam) using
  bounded local workers and stores them in `persistent_term`, releasing the key
  via an Erlang `try ... after` guard when `index.scoped` exits. The rule
  closure captures only the opaque `Index` handle and target file set.
- When `--project` points to a workspace member (such as `apps/albedo`), the
  index detects the enclosing monorepo root and scans callers and `shipment.nix`
  scripts across the workspace.
- References come from every `.gleam` source and test file across `apps/`,
  `packages/`, `extensions/`, and `tools/` (unqualified value imports, qualified
  member accesses via `expressions.in_module` under any alias,
  `@external(erlang, ...)` bindings, and
  `#(atom.create(mod), atom.create(fn), _)` MFA tuples including aliased
  unqualified `atom.create` imports), every `.erl` and `.hrl` file in those
  trees (remote `mod:fn` calls, `-import(mod, [fn/arity, ...])`, literal
  `apply`/`erlang:apply`, `rpc:call`/`cast`/`async_call`, and MFA tuples with
  `@` mapped back to `/`), and `shipment.nix` / `apps/*/shipment.nix` `-eval`
  calls. Qualified access matching (`alias.member`) is intentionally
  conservative: without type information, a record field access on a local
  variable sharing an import qualifier also counts as a reference to that member
  name, favoring zero false positives over flagging shadowed names.
- Exemptions cover `pub fn main`, explicit external CLI/Nix/shell entrypoints in
  `external_entrypoints` (currently
  `albedo/lifecycle/build_identity.seal_build`), Marmot-generated modules under
  `*/generated/`, extension and shared-library `pub const tables` lists (read
  from source by `albedo_table_ownership`), and `albedo_sdk/capability` metadata
  constants (`fields`, `functions`, `session_functions`, read from source by
  `albedo_lint/capability_table`). Top-level test directories are excluded both
  by `layout.any_source_module_of` and by the `[tools.glinter.ignore]` test
  blocks.
- See
  [unused_exports_test.gleam](../tools/lint/test/albedo_lint/architecture/unused_exports_test.gleam)
  for the rule tests.

## HTTP JSON object rule

[`albedo_http_json_object`](../tools/lint/src/albedo_lint/rules/quality/http_json_object.gleam)
forbids new hand-rolled `gleam/json.object` calls in daemon HTTP handlers under
`apps/albedo/src/albedo/http/` (`albedo/http/*`). It is an error in the default
and review profiles and checks first-party source modules (`layout.is_source`
over `index.paths_of`).

- It flags qualified calls, value references, and unqualified imports of
  `gleam/json.object` under any import alias outside its explicit `edges` list,
  reading expressions through
  [`expressions.gleam`](../tools/lint/src/albedo_lint/expressions.gleam).
- Encode daemon HTTP responses using generated
  [`albedo_wire`](../packages/albedo_wire/README.md) records and encoders as
  documented in [Change the HTTP API](../docs/contributing-api.md).
- The audited exceptions in `edges` cover signed cursors, input identity,
  retained older input kinds, socket frames and replay of pre-encoded events.
  Remove the entry when the module no longer needs it.
  `albedo-lint --check-allowlists` calls `http_json_object.stale_edges` and
  fails if any listed module is unreadable, cannot be parsed, is missing, or no
  longer references `json.object`.
- See
  [http_json_object_test.gleam](../tools/lint/test/albedo_lint/quality/http_json_object_test.gleam)
  for the rule tests.

## Refusal ownership rule

[`albedo_refusal_owner`](../tools/lint/src/albedo_lint/rules/quality/refusal_owner.gleam)
keeps direct `albedo_sdk/http_api.Failure` construction inside
[`albedo/platform/refusal`](../apps/albedo/src/albedo/platform/refusal.gleam)
(typed daemon refusals) and
[`albedo/http/http_api`](../apps/albedo/src/albedo/http/http_api.gleam)
(wire-level HTTP syntax helpers). It is an error in the default profile and
checks core daemon source modules under `apps/albedo/src/` (`layout.is_source`
over `index.paths_of`, excluding workspace packages and extensions, which
construct `Failure` across the SDK boundary).

- It walks every expression through
  [`expressions.gleam`](../tools/lint/src/albedo_lint/expressions.gleam) and
  flags any qualified, aliased, unqualified, value-reference, capture, or
  record-update construction of `albedo_sdk/http_api.Failure` outside
  `albedo/platform/refusal` and `albedo/http/http_api`.
- Pattern matches on `Failure`, type annotations referencing `Failure`,
  `sdk_http_api.invalid`, and `Failure` constructors from unrelated modules
  (such as `view.Failure`) are allowed.
- Return a typed `albedo/platform/refusal.Refusal` variant mapped through
  `refusal.failure`, or use `albedo/http/http_api` (or `sdk_http_api.invalid`)
  for wire-level syntax validation.
- See
  [refusal_owner_test.gleam](../tools/lint/test/albedo_lint/quality/refusal_owner_test.gleam)
  for the rule tests.

## Text and token rules

Three rules keep text slicing, text decisions, and token estimates in their
owning modules:

[`albedo_text_scalars`](../tools/lint/src/albedo_lint/rules/quality/text_scalars.gleam)
flags `gleam/string`'s grapheme functions (`length`, `slice`, `drop_start`, and
`drop_end`) outside
[`albedo_bytes/scalars`](../packages/albedo_bytes/src/albedo_bytes/scalars.gleam).

[`albedo_text_decisions`](../tools/lint/src/albedo_lint/rules/quality/text_decisions.gleam)
flags `string.contains`, `starts_with`, and `ends_with` on any value named
`reason`, `error`, `message`, `body`, `detail`, `summary`, `notice`,
`explanation`, `failure`, or `why`. It also flags a `case` on such a value whose
arms are string literals, as well as `==` or `!=` comparisons against a literal.
Fix a finding at the producer by returning a variant so only one place formats
that variant as text. A module that parses outside text once into types, such as
a provider finish reason, belongs in the rule's `edges` list by exact module
path with a one-line reason.

[`albedo_token_estimates`](../tools/lint/src/albedo_lint/rules/quality/token_estimates.gleam)
flags any length (`byte_size` or `length`) divided by 3 or 4, and any function
named `estimate_*`, outside
[`albedo_model/size`](../packages/albedo_model/src/albedo_model/size.gleam),
which owns the bytes-per-token figure.

`albedo_actor_call`, `albedo_atomics_owner`, `albedo_base64_owner`,
`albedo_clock`, `albedo_dynamic_atom`, `albedo_file_owner`,
`albedo_http_json_object`, `albedo_logging_owner`, `albedo_os_owner`,
`albedo_process_kill`, `albedo_process_local_owner`, `albedo_refusal_owner`,
`albedo_store_discipline`, `albedo_unchecked_cast`,
`albedo_unique_integer_owner`, `albedo_extension_raw_store`,
`albedo_extension_spawn`, `albedo_text_decisions`, `albedo_text_scalars`, and
`albedo_token_estimates` all filter `index.paths_of(index, source)` with
`layout.is_source` so test files never mask a `src/` finding. Meanwhile, the
top-level test directory ignores in [gleam.toml](../apps/albedo/gleam.toml),
[glinter-review.toml](../test/manual/glinter-review.toml), and
[glinter-all.toml](../test/manual/glinter-all.toml) disable the project's
`albedo_*` rules on test files directly, except `albedo_package_external` (which
still checks test bindings), `albedo_nolint_reason` (which checks every linted
file), `albedo_test_sleep` (which checks Gleam test directories), and
`albedo_function_complexity` and `albedo_module_complexity` (which check test
files whenever enabled by the active profile). The non-extension rules resolve
source modules through `layout.module_of` and run whenever any `src/` module
with that source text is outside its owner or edge list (and `albedo_clock`
enables the `process.sleep` and `process.send_after` check whenever any such
module is outside the function's `unscaled_edges`). Identical files in `test/`
or an exempt module therefore never hide a `src/` finding. A `test/` directory
nested under `src/` is source and gets every rule. Owners and edges are module
paths, and an edge ending in `/` covers all modules under it.

`albedo_actor_call`, `albedo_clock`, `albedo_extension_raw_store`, and
`albedo_extension_spawn` flag `qualifier.member` whenever `qualifier` names an
import, even if a local variable shares that name. Gleam resolves such an access
as record field access when the local's type has that field and falls back to
the module otherwise. The lint has no types, so it cannot tell the two apart and
treats every such access as the module call. Rename a local that collides with
an import qualifier.

Those rules read every expression through
[`expressions.gleam`](../tools/lint/src/albedo_lint/expressions.gleam) rather
than glinter's expression visitors, which skip `assert` and `let assert`
messages, bit array size options, and constant values. A rule that matches an
expression wherever it appears should use that module too.

## Extension boundary review

Run `nix develop -c test/checks/gleam-lint.sh --review` to inspect extension
boundary diagnostics. [test/checks/gleam-lint.sh](../test/checks/gleam-lint.sh)
copies the standalone review TOML file into a scratch project as `gleam.toml`
and symlinks `apps`, `packages`, `extensions`, `tools`, and `vendor` to the
checkout. The manual profiles do not inherit settings from
`apps/albedo/gleam.toml`. `glinter-review.toml` omits
`albedo_function_complexity` and `albedo_module_complexity` and reports several
diagnostic checks as warnings, while `glinter-all.toml` enables both complexity
rules and glinter's broader diagnostic rules as errors.

Two rules enforce boundaries that the compiler cannot check, namely
`albedo_extension_external` and `albedo_core_extension_import`. Both are errors
in the default and review profiles. The
[SDK import contract](extensions.md#sdk-imports-and-native-bindings) owns the
replacement guidance.

Every extension is a [workspace package](workspace-packages.md). Its standalone
build rejects imports of daemon and host harness modules, which are outside its
dependencies. `test/packages.sh check` refuses dependencies on albedo or another
extension package, and builds with warnings as errors so transitive imports
cannot bypass direct dependency declarations. Shared code lives in a
[shared library](extensions.md#shared-extension-libraries).

`albedo_extension_external` flags an extension's `@external` binding unless the
native module belongs to that extension. It refuses OTP and another package's
Erlang modules too. Import the package's Gleam API instead.

`albedo_core_extension_import` checks every module under albedo's own `src/`.
Only the
[registry](../apps/albedo/src/albedo/assembly/composition/extensions.gleam) may
import extension modules. Use a plain `import albedo_ext_<dir>` and call each
zero-argument constructor directly in the `List(extension.Extension)` literal in
`declared()`. The [package builder](../apps/albedo/registry.awk) removes imports
and calls for omitted extensions by module name. The rule rejects other value
references, including callbacks, and forbids core bindings to both native and
compiled Gleam modules owned by extensions.

The rule has no baseline. Fix a finding with a plugin contract or shared code
instead of an exemption. The SDK and other workspace packages cannot declare
extension dependencies, and [`albedo_package_external`](#package-bindings)
checks their native bindings.

The [lint index](../tools/lint/src/albedo_lint/index.gleam) records extension
ownership of Erlang modules, the Erlang modules that live in the daemon, Gleam
source paths, table ownership, declared tables, each extension constructor's
declared capabilities, and the capabilities each extension directory reads along
with the extensions each read runs under. Rule tests parse source fixtures and
run the real visitors without a daemon. Run them with
`nix develop -c tools/lint/test.sh`.

The boundary index retains every path with identical source text, so a copied
test file cannot hide an extension violation. When multiple extensions share the
same source, the rules check each owner and deduplicate equivalent diagnostics.

## Core subsystem layering rule

[`albedo_core_layers`](../tools/lint/src/albedo_lint/rules/architecture/core_layers.gleam)
enforces internal subsystem layering inside `apps/albedo/src/albedo`. It is an
error in the default and review profiles and checks every core source file
(`apps/albedo/src/albedo/**`), filtering `index.paths_of(index, source)` so a
test file or an allow-listed twin never hides a violation in another core
module.

A module may import its own subsystem or a lower tier. Subsystems on the same
row cannot import one another. A container (`platform`, `records`, `assembly`,
or `agent`) groups related subsystems but never grants access to its peers.
`core_layers.edges` is empty. The dependency direction is checked even where the
Gleam compiler could accept a pair of imports between directories.

| Tier | Subsystems under `albedo/`                                                                       |
| ---- | ------------------------------------------------------------------------------------------------ |
| 0    | `generated`, `telemetry`                                                                         |
| 1    | `platform/accounts`, `platform/bus`, `platform/network`, `platform/refusal`, `platform/settings` |
| 2    | `platform/host`, `platform/mesh`                                                                 |
| 3    | `workspace`                                                                                      |
| 4    | `kernel`                                                                                         |
| 5    | `records/storage`                                                                                |
| 6    | `records/attachments`, `records/commands`, `records/turn`, `records/transfer`, `records/usage`   |
| 7    | `records/history`, `records/side_question`                                                       |
| 8    | `assembly/acp`                                                                                   |
| 9    | `assembly/composition`                                                                           |
| 10   | `runtime`                                                                                        |
| 11   | `observation`                                                                                    |
| 12   | `agent/context`                                                                                  |
| 13   | `agent/model_loop`                                                                               |
| 14   | `agent/acp_client`                                                                               |
| 15   | `session`                                                                                        |
| 16   | `http`                                                                                           |
| 17   | `lifecycle`                                                                                      |
| 18   | `albedo` (the root entry point)                                                                  |

Three hard boundaries have zero exceptions (not even via `edges`):

- Only `albedo/http/*` and `albedo/lifecycle/*` may import `albedo/http/*`.
- Only `albedo/lifecycle/*` and exact root `albedo` may import
  `albedo/lifecycle/server`.
- Nothing may import the root CLI entrypoint `albedo`.

Adding a new subsystem under `apps/albedo/src/albedo/` that participates in
`albedo/*` imports requires assigning it a tier in `core_layers.tier_of`. Any
remaining audited upward edge is listed explicitly as
`#(source_module, target_module, reason)` in `core_layers.edges`.
`albedo-lint --check-allowlists` runs `core_layers.stale_edges` and fails on any
entry whose source file is unreadable, cannot be parsed, is missing, no longer
imports that target, is already permitted by tier rules, names an unclassified
subsystem, or crosses a zero-exception boundary. See
[core_layers_test.gleam](../tools/lint/test/albedo_lint/architecture/core_layers_test.gleam)
for the rule tests.

## Extension isolation rule

[`albedo_extension_isolation`](../tools/lint/src/albedo_lint/rules/architecture/extension_isolation.gleam)
keeps every extension package isolated from other extensions and from core
daemon modules. It is an error in the default and review profiles and checks
every extension source file (`layout.is_source` and `layout.extension_of` over
`index.paths_of`), so an exempt test file or an owning extension's twin source
never hides a violation in another extension.

- An extension `albedo_ext_<own>` may import its own modules (`albedo_ext_<own>`
  and `albedo_ext_<own>/*`), workspace packages, and external dependencies.
- It flags imports of any other extension (`albedo_ext_<other>` where
  `<other> != <own>`) and imports of core daemon modules (`albedo` or
  `albedo/*`).
- The rule has zero exceptions. Move code shared across extensions into a shared
  library under `packages/`, or coordinate through an `albedo_sdk` plugin
  contract.
- See
  [architecture_lockins_test.gleam](../tools/lint/test/albedo_lint/architecture/architecture_lockins_test.gleam)
  for the rule tests.

## Package layering rule

[`albedo_package_layers`](../tools/lint/src/albedo_lint/rules/architecture/package_layers.gleam)
enforces a strict downward DAG across workspace packages under `packages/*/src/`
(`layout.is_source` and `layout.package_of` filtered to `packages/` over
`index.paths_of`, excluding `apps/` and `extensions/`). It is an error in the
default and review profiles and has zero exceptions.

The rule looks up the package that defines each imported module. This keeps
top-level modules such as `albedo_wire_schema` in `albedo_wire`'s tier. For an
unresolved import, the first module path segment supplies the package name.

Workspace packages are ordered into nine tiers (0 through 8). Same-package
imports are allowed at every tier, and cross-package imports must go strictly
downward (`target_tier < source_tier`), with no same-tier peer imports and no
upward edges:

| Tier | Workspace packages                                                                                                            | Allowed workspace imports  |
| ---- | ----------------------------------------------------------------------------------------------------------------------------- | -------------------------- |
| 0    | `albedo_env`, `albedo_image`, `albedo_protect`, `aws_event_stream`, `aws_sigv4`                                               | Same package only          |
| 1    | `albedo_bytes`, `albedo_clock`, `albedo_jwt`                                                                                  | Same package and tier 0    |
| 2    | `albedo_http`, `albedo_json`, `albedo_oauth`, `albedo_ports`, `albedo_process`, `albedo_property`, `albedo_sse`, `albedo_web` | Same package and tiers 0–1 |
| 3    | `albedo_file`, `albedo_model`, `albedo_sqlite`, `albedo_wire`                                                                 | Same package and tiers 0–2 |
| 4    | `albedo_local_models`, `albedo_model_stream`                                                                                  | Same package and tiers 0–3 |
| 5    | `albedo_anthropic`, `albedo_gemini`, `albedo_openai`                                                                          | Same package and tiers 0–4 |
| 6    | `albedo_opencode`                                                                                                             | Same package and tiers 0–5 |
| 7    | `albedo_sdk`                                                                                                                  | Same package and tiers 0–6 |
| 8    | `albedo_lcm`, `albedo_models_dev`, `albedo_questions`, `albedo_rolling`                                                       | Same package and tiers 0–7 |

Three additional boundaries apply with zero exceptions:

- No workspace package under `packages/*/src/` may import core daemon modules
  (`albedo` or `albedo/*`).
- No workspace package under `packages/*/src/` may import extension modules
  (`albedo_ext_*`).
- Any new unclassified `albedo_*` package or workspace package under `packages/`
  that participates in workspace imports is flagged until assigned a tier in
  `package_layers.tier_of`.

See
[architecture_lockins_test.gleam](../tools/lint/test/albedo_lint/architecture/architecture_lockins_test.gleam)
for the rule tests.

## Banned stdlib rule

[`albedo_banned_stdlib`](../tools/lint/src/albedo_lint/rules/safety/banned_stdlib.gleam)
prevents first-party runtime sources from bypassing Albedo's owning wrapper
packages. It is an error in the default and review profiles and checks every
first-party source module (`layout.is_source` over `index.paths_of`, covering
`apps/*/src/`, `packages/*/src/`, and `extensions/*/src/` while excluding
`tools/` and top-level `test/` directories).

- It flags imports of `simplifile` and `simplifile/*`. Use
  [`albedo_file`](../packages/albedo_file/src/albedo_file.gleam) instead.
- It flags imports of `gleam/httpc` and `gleam/httpc/*`. Use
  [`albedo_http`](../packages/albedo_http/src/albedo_http.gleam) or
  [`albedo_sdk/http`](../packages/albedo_sdk/src/albedo_sdk/http.gleam) instead.
- It flags imports of `envoy` and `envoy/*`. Use
  [`albedo_env`](../packages/albedo_env/src/albedo_env.gleam) instead.
- Tooling under `tools/` (such as `tools/lint` itself) is outside
  `layout.is_source` and may continue importing `simplifile`.
- See
  [architecture_lockins_test.gleam](../tools/lint/test/albedo_lint/architecture/architecture_lockins_test.gleam)
  for the rule tests.

## Package bindings

The index discovers projects under `apps/`, `packages/`, and `extensions/`. The
daemon application `apps/albedo` retains its host bindings and remains outside
the package-native binding rule, while its core extension-import checks and
[process-wide registration checks](#process-wide-registration-checks) still
apply. Moving the app does not grant those host bindings to libraries or
extensions.

[`albedo_package_external`](../tools/lint/src/albedo_lint/rules/architecture/package_external.gleam)
enforces the [package binding rule](workspace-packages.md#dependency-direction)
and is an error in the default profile. It checks every Gleam module in a
workspace package, including tests, and allows `@external(erlang, ...)` bindings
only to these targets:

- an OTP application module found in the lint's own OTP library directory
- an `.erl` file in the package's own `src/` (or `test/` for test modules)
- a Hex dependency's Erlang module listed in the rule's `hex_natives` allow-list
  with a reason, provided the package declares that Hex dependency in its own
  `gleam.toml` (or under `[dev-dependencies]` for a test). In `hex_natives`, the
  rule currently allows `gleam_stdlib`'s FFI module, `esqlite3` (the driver
  under sqlight), and `yamerl_constr` and `yamerl_parser` (the YAML parser and
  tokenizer used by the SDK for frontmatter).

A compiled Gleam module name such as `albedo_process@registry` is always
refused, because an import serves the same purpose through the compiler's
dependency check. Because the rule reads only `@external` attributes, it does
not flag the `ets:new` inside `albedo_process/registry`, which is OTP code and
has a reviewed `Facility` registration.

`albedo_package_external` is separate from `albedo_extension_external`, which
also applies to an extension package and refuses OTP bindings too.

## Extension storage rules

Two rules enforce the
[extension storage contract](extensions.md#extension-storage). Both are errors
in the default profile, and the raw store rule is an error in the review
profile.

### Raw store access

[`albedo_extension_raw_store`](../tools/lint/src/albedo_lint/rules/storage/extension_raw_store.gleam)
checks source paths (`layout.is_source` over `index.paths_of`) belonging to
extension modules (`layout.extension_of`) and shared library modules
(`layout.library_of`). It flags:

- imports of internal and generated SDK modules (`albedo_sdk/store`,
  `albedo_sdk/core_tables`, `albedo_sdk/extension/*`, `albedo_sdk/oauth_flows`,
  `albedo_sdk/helper_trace`, `albedo_sdk/observation`,
  `albedo_sdk/published_defaults`, `albedo_sdk/settings_documents`, and any
  module under `albedo_sdk/generated/sql/`)
- calls or references to host-only functions in `albedo_sdk/storage` (`new`,
  `host`, `grant`, `declare`, `bind`, `ledger` which returns the shared store,
  `core` which returns the operations over core's tables, `is_host`,
  `require_host`, and `reads_any_session_or_bound`, plus `owned_by` whenever any
  source path is outside a shared library)
- calls or references to host-only functions in `albedo_sdk/peers` (`start`,
  `empty`, `denied`, `scope`, and `retain`, while `lookup`, `register`, and
  `lookup_status` stay allowed), `albedo_sdk/credential_store` (`migrate`,
  `migrated`, `config`, `profile`, and `mcp`), `albedo_sdk/settings_store`
  (`recover`, `read_capabilities`, `guarded`, `read`, `read_dynamic`, `object`,
  `commit_group`, `check`, `load`, `commit`, and `with_lock`),
  `albedo_sdk/migration`, `albedo_sdk/host_resources`, and
  `albedo_sdk/extension` (including `install`, `scoped`, `scoped_tool`,
  `bind_model`, `invoke`, `recover`, and `preparation_owner`). See
  [`extension_raw_store.gleam`](../tools/lint/src/albedo_lint/rules/storage/extension_raw_store.gleam)
  for the full `host_only_modules` list)
- raw-connection functions in `host_readers`, namely
  `albedo_sdk/images.read_in`, `albedo_sdk/images.store_images`,
  `albedo_sdk/images.insert`, and `albedo_sdk/follow.apply`

The rule flags calls and value references qualified under any module alias,
including accesses through a local that shares the alias (see
[code in workspace packages](#code-in-workspace-packages)), as well as
unqualified imports. Only a shared library declares the owner of its tables with
`storage.owned_by`
([shared library tables](extensions.md#shared-library-tables)).

### Table ownership

[`albedo_table_ownership`](../tools/lint/src/albedo_lint/rules/storage/table_ownership.gleam)
reads string literals in `src/`. For any module outside an extension, it flags
SQL that names a table another extension creates. In an extension module, it
also flags each named table that the extension does not declare. It reads the
declaration from every `pub const tables` list of string literals in a module
under the extension's directory, through the
[lint index](../tools/lint/src/albedo_lint/index.gleam).

A shared library's SQL, `CREATE TABLE` statements, and `tables` declarations
belong to the extension directory named for it in `layout.library_tables`, so
that owning extension's SQL may name those tables while other extensions' SQL
may not. A library that owns no tables may name none, and a library's tables are
never core tables. When identical files share one source, the rule checks that
source once for each path and reports any shared finding once.

A core table is not one the extension declares, so the rule flags extension SQL
that reads or writes a core table. Read core tables through a typed core or SDK
operation that takes the extension's handle
([extension storage](extensions.md#extension-storage)).

SQL in an SDK module may not name a core table either. A core table is any table
created by `CREATE TABLE` or `CREATE VIRTUAL TABLE` in first-party source
outside the SDK and every extension (tables created only by tests do not count).
The rule finds SDK modules by module path (`layout.sdk`), so the check follows
them into a workspace package. The SDK reaches core's tables through the
operations core injects
([core table operations](extensions.md#core-table-operations)), while its own
tables, such as `session_extensions` and `breaking_migrations`, remain
accessible to it.

`tables` lists only tables the extension creates, so declaring a core table
there does not allow extension SQL to name it. The rule flags each `tables`
entry not created by a `CREATE TABLE` in a module under the extension's
directory (extensions sharing a directory share its created tables).

Two explicit exemptions exist:

- **Links (`adopted` list).** Allows `links` to declare `workspace_links`, whose
  schema [`sdk/links`](../packages/albedo_sdk/src/albedo_sdk/links.gleam) owns
  ([`create_workspace_links`](../packages/albedo_sdk/src/albedo_sdk/links/sql/create_workspace_links.sql))
  so core and the SDK's `linked_workspaces.sql` read link groups without
  violating `foreign_tables`, while the `links` extension initialises the table
  via `links.create_in` and is its only writer.
- **Rolling.** Allows `rolling` to drop the historical
  `rolling_compaction_observation` table from older homes, without listing it in
  Rolling's `tables` declaration.

A [SQL tokenizer](../tools/lint/src/albedo_lint/sql.gleam) reads the SQL text
according to these rules:

- **Lexing.** Skips `--` and `/* */` comments. Reads `"quoted"`,
  `` `backtick` ``, and `[bracketed]` identifiers, comparing names without case.
  Treats a `'single-quoted'` string in a table-name position as that name
  (matching SQLite) and treats string literals elsewhere as text. A string, or a
  chain of strings joined with `<>`, counts as SQL when its first token is
  `SELECT`, `INSERT`, `UPDATE`, `DELETE`, `CREATE`, `ALTER`, `DROP`, `WITH`,
  `REPLACE`, or `PRAGMA`.
- **Table positions.** Reads the name after `FROM`, `JOIN`, `INTO`, `UPDATE`, or
  `TABLE`, past `OR <conflict>` and `IF [NOT] EXISTS`. Reads each source in a
  comma-separated `FROM` list past its alias or table-valued function arguments.
  Reads a schema-qualified name such as `main.items` as `items`.
- **Read and write classification.** Classifies tables after `INTO`, after
  `UPDATE`, after `DELETE FROM`, and after `TABLE` in `CREATE`, `ALTER`, or
  `DROP` as writes. Classifies every other source, including `FROM` lists,
  `JOIN`, subqueries, and `EXISTS`, as reads.
- **Exclusions.** Ignores `IS [NOT] DISTINCT FROM` (value comparison) and
  `REFERENCES` targets in foreign keys. Ignores an unqualified read name when
  the statement's `WITH` clause defines it as `name AS (` or
  `name(columns) AS (`. Write targets and schema-qualified names always count as
  tables. The declaration check skips fragments that do not start like a
  statement, whereas the check for another extension's created table reads every
  string literal on its own, including fragments. Neither check reads a computed
  table name or the table after `ON` in a trigger or index.

### Marmot SQL enforcement

The `albedo_runtime_marmot` rule is configured as an error in
[gleam.toml](../apps/albedo/gleam.toml) and rejects embedded SQL and raw SQLite
execution references in first-party runtime modules. Generated modules, test
fixtures, tooling, and the shared execution implementation are outside its
scope.

The lint checks owner-local SQL source files directly, even before generation.
Neither rule has a baseline, so every extension module is checked. Fix any
finding in the code rather than exempting it. The rule tests in
[storage_rules_test.gleam](../tools/lint/test/albedo_lint/storage/storage_rules_test.gleam)
parse fixtures for both rules.

## Extension capability rule

[`albedo_extension_capability`](../tools/lint/src/albedo_lint/rules/safety/extension_capability.gleam)
enforces the [capability declaration](extensions.md#extension-capabilities). It
is an error in the default and review profiles and checks every extension module
by module path wherever its source lives.

The [lint index](../tools/lint/src/albedo_lint/index.gleam) collects each
directory's `extension.Extension` constructors and the capability constants
named by their `uses:` arguments. A capability constant is a list whose elements
are capability constructors, qualified or imported unqualified. A `uses:`
argument must be `[]` or a reference to such a constant in the same directory,
written bare, as the `uses:` shorthand, or as `module.name`. A bare name bound
anywhere by the enclosing function (as a parameter or in a pattern) is not the
constant.

### Call graph and shared reads

[`extension_uses.gleam`](../tools/lint/src/albedo_lint/extension_uses.gleam)
decides which extensions each read runs under. The host gates each `Extension`
value by its own `uses`, so every extension whose plugins can run a read must
declare it. Within the module that writes a constructor, the rule builds a call
graph of the module's functions and constants, adding an edge for any call,
capture, or function passed as a value, such as
`extension.OwnedManagedPlugin(prepare_editor)`.

Each constructor roots the graph at the function that writes it, and each public
definition referenced by another module in the directory is also a root because
that module may run it under another extension. A function reachable from only
one constructor's root runs only under that extension, so its reads need only be
in that extension's declaration.

Every other read is shared and requires every extension in the directory to
declare it. Shared reads include reads in modules that build no extension, in
functions reached by several constructors, in functions reached only through a
wrapper such as `extension.Extension(..bundled, plugins: ...)`, and in public
functions referenced by another module in the directory. Treating those reads as
shared is conservative. The lint may ask for a declaration the extension does
not need, but it never accepts a read the host would deny.

The directory's top module, `albedo_ext_<dir>`, only hands its constructors to
the registry, so like the registry's, its references make no root. A local
binding that shadows a module function still counts as an edge. Because an extra
edge only makes a function reachable from more roots and shares its reads, it
never hides an extension that runs the function.

Moving plugins from one `Extension` value to another runs them under the other
value's `uses`, which the call graph cannot follow. A directory containing a
record update of an `Extension`, an `Extension` pattern, or a `.plugins` or
`.initialise` field access therefore shares every read. That rule lets a wrapper
such as `extension.Extension(..bundled, plugins: [..., ..bundled.plugins])` pass
when the directory's extensions declare the same capabilities. The
[extension registry](../apps/albedo/src/albedo/assembly/composition/extensions.gleam)
must not move plugins at all, and the rule flags each move there.

Code reached by another extension directory, such as a callback another
extension installs, runs under the installing extension's `uses`, not under the
defining directory's. The index starts from every definition referenced by a
module outside the directory (other than the registry, which only calls
constructors) and follows references within the module and to other extension
modules. A capability read in code reached this way is a finding, regardless of
what the directory declares. Pass what that code needs as a parameter instead of
reading a host capability.

A shared library runs under whichever extension calls it, so every capability
read in a library module is a finding too, apart from an optional history read
through a handle that may be bound to the session it reads.

### Capability table and callback discovery

[`capabilities.gleam`](../tools/lint/src/albedo_lint/capabilities.gleam) finds
capability reads using
[`capability_table.gleam`](../tools/lint/src/albedo_lint/capability_table.gleam),
which derives the rule's table directly from the SDK's source so the lint and
the host gate share one definition. It parses
[`sdk/capability`](../packages/albedo_sdk/src/albedo_sdk/capability.gleam) for
the `Capability` constructors and the `fields`, `functions`, and
`session_functions` constants. It also parses every SDK module, each module
outside the SDK that defines a type named by a public SDK argument (workspace
packages only, because the SDK names no core module), and each context's module.
It finds each by module path wherever its source lives and
[stops the lint](#code-in-workspace-packages) if the capabilities are missing.

Context types are the types named by `fields` (such as `host.Context`,
`extension.Daemon`, and `transfer.BindingsContext`), resolved to the module that
defines each, together with `storage.Storage` and every public record among
those modules that has a field holding one (such as `hook.Context`,
`command.Invocation`, and `compaction.Context`). A context without a capability
field is still tracked as a context so any field added to it later is gated
where its callbacks already are.

Callback positions and route lists are discovered from types:

- Any public constructor or function argument whose type is a function (or an
  `Option` of one) taking a context as its first parameter is a callback
  position. An optional callback written `Some(fn(context, ..) { .. })` binds
  its first parameter just like a bare one.
- Any argument whose type is a list of `#(namespace, handler)` tuples where
  `handler` takes a context first is a route list. Type aliases such as
  `host.Route` are expanded, and a public alias for one route tuple marks a
  function that returns routes.
- A generic SDK type instantiated by an argument has its type parameters bound,
  so the fields of `command.Command` (instantiated by `CommandPlugin` with
  `command.Invocation`) become callback positions receiving
  `command.Invocation`.

New plugin variants or SDK functions with context callbacks are covered
automatically without editing the lint. Rule tests load the real SDK and fail if
an argument passes a context to a function in a shape the table cannot follow,
such as a context that is not the first parameter (directly or via a bound
generic parameter).

A read is a field access on a variable known to hold a context, a record pattern
on a context naming a capability field, or a reference to a `functions` or
`session_functions` entry (called, captured, or passed as a value, under any
module alias or imported unqualified). The lint checks bit array segment sizes
as well as their values. It checks a `let assert` failure message before the
pattern introduces any new bindings.

Calling a `session_functions` entry can read the session its handle is bound to,
so its declaration is optional. Its absence is a finding only when the call's
first argument is the `storage` field of a variable holding a context whose type
has no `session` field. The table lists those contexts as `sessionless`, derived
from the context types.

### Context holders and state operations

Some `session_functions` entries name a field of an SDK record the host builds
rather than a function, such as `input.Inbox`'s `waiting` field or
`mail.Letters`'s `open_json` field. The table finds them as `held` fields of
`holders`, which are the public SDK types declaring a field of that name in a
module with no public function of that name, and also lists `context_holders`,
the context fields holding them (such as `extension.Daemon.inbox`). Reading one
of these fields counts like a `session_functions` call when accessed on a
variable annotated with the holder type, on a variable bound to the context's
field, or directly through the context (as in `daemon.inbox.waiting`), whether
called or passed as a value.

A `command.StateOp` constructor listed in `session_functions` is a required read
in any module that reaches `session_state` on a `sessionless` context in any
way, including a field access, a call, a `let` binding, a record pattern, or
passing the value on. That context serves a session the service's handle is not
bound to. The rule does not trace values to the `state` call itself. Instead, it
counts every listed constructor the module names in a function or constant, such
as `daemon.session_state(id).state(command.QueueDrop(ids))` or a `let`-bound
state running an operation stored in a module constant.

A constant's reads belong to the extensions that reach it, just as a function's
do. Operations built in another module and passed in, or calls made inside an
SDK helper such as `notice.withdraw`, are invisible to the rule, though the host
still refuses both at run time.

### Context variable tracking and reported findings

Because a lint has no full type checker, a variable holds a context only when
one of these conditions holds:

- a function parameter, anonymous function parameter, `let`, or `use` binding
  annotates it with a context type, under any module alias or imported
  unqualified
- a `let` binds it to a variable that holds one
- it is the unannotated first parameter of an anonymous function passed at a
  callback position, such as `extension.Service`'s and `service.json`'s
  `handle`, `StartupPlugin`, `OwnedManagedPlugin`, `StartedOwnedManaged`,
  `Extension`'s `initialise`, and a `transfer.Adapter` record's `bindings` (a
  labelled argument matches by label, and an unlabelled one by position)
- it is the unannotated first parameter of an anonymous function in a
  `#("namespace", fn(...))` tuple where host routes belong, namely a route list
  (such as the `routes` field of `extension.ToolContribution` or
  `extension.Managed`, or the `routes` argument of `rpc.handle`) or the body of
  a function annotated to return a route alias such as `host.Route` or a list of
  one (the same tuple anywhere else is not a route)

A later binding of the same name, including a `case` pattern, stops that name
from holding the context. A field of the same name on another record is not a
read. A context stored in another record, or reached through a variable the rule
cannot track, escapes the rule, though the host gate still denies the capability
at run time.

The rule has no baseline and reports findings for any of these violations:

- a read whose capability is not declared by an extension that may run it
- a declared capability that neither extension-specific reads nor shared reads
  use
- a declared name that is not a capability, or a capability constant that no
  constructor passes
- a `uses:` argument other than `[]` or a capability constant in the directory
- a record update of an `Extension` that sets `uses`
- a read in code reached by another extension directory, or a read in a
  directory with no constructor
- a plugin move in the extension registry

The rule tests also verify that the real SDK table parses, names every
capability, resolves every context, and covers every context callback.
[capability_rules_test.gleam](../tools/lint/test/albedo_lint/safety/capability_rules_test.gleam)
parses fixtures for each case.

## Process-wide registration checks

Two checks enforce the
[process-wide registration rule](extensions.md#sdk-imports-and-native-bindings):
`registrations.in_scope` checks every first-party Gleam source file
(`layout.is_source`, covering `apps/*/src`, `packages/*/src`, and
`extensions/*/src`, while skipping tests and `build/`), and
`erlang_registrations` scans `.erl` and `.hrl` sources across every workspace
package's `src/`, including `apps/albedo/src`. Allow-list entries name files by
path, so a commit that moves a file with an entry must update the entry. Both
checks read one [allow-list](../tools/lint/src/albedo_lint/registrations.gleam),
which also defines the facilities they match and rejects stale allow-list
entries for both Gleam and Erlang files.

[`albedo_process_registration`](../tools/lint/src/albedo_lint/rules/ownership/process_registration.gleam)
checks Gleam modules and is an error in the default and review profiles. It
flags `@external(erlang, M, F)` bindings to `erlang` `register`, `unregister`,
`whereis`, and `registered`, any function in `global`, `persistent_term`,
`albedo_process@registry`, `pg`, or `sqlight_ffi`, `ets` `new`, `lookup`,
`insert`, `whereis`, and `tab2list`, and `application` `get_env`, `set_env`, and
`unset_env`. It also flags bindings to OTP starts that accept a name, namely
`start`, `start_link`, and `start_monitor` in `gen_server`, `gen_statem`, and
`gen_event`, and `start_link` in `supervisor` and `supervisor_bridge`. Because a
binding cannot show its arguments, every `ets:new` and OTP start binding counts.

The rule also flags `register`, `unregister`, `named`, and `named_subject` from
`gleam/erlang/process`, `named` from `gleam/otp/actor`, and `named` and
`get_by_name` from `gleam/otp/factory_supervisor`. It flags every function of
[`albedo_process/registry`](../packages/albedo_process/src/albedo_process/registry.gleam)
except `new`, which only builds a handle. It resolves import aliases and
unqualified imports, reading expressions through
[`expressions.gleam`](../tools/lint/src/albedo_lint/expressions.gleam).
[test/checks/gleam-lint.sh](../test/checks/gleam-lint.sh) also runs
`albedo-lint --check-allowlists`, which calls
`process_registration.stale_entries` and fails on any `.gleam` allow-list entry
whose file is missing, out of scope, unreadable, unparseable, or no longer
contains that binding or call.

The
[Erlang registration check](../tools/lint/src/albedo_lint/erlang_registrations.gleam)
checks `.erl` and `.hrl` files under `<package>/src` for every workspace package
returned by `index.workspace_packages`, including `apps/albedo/src` (where
`albedo_runtime_admission.erl`'s `ets:lookup` is listed in
`registrations.reviewed` under `Facility`), the SDK, and extensions. It also
checks `.erl` and `.hrl` files under `<package>/src` and `<package>/test` for
disallowed `-include(...)` directives and `-include_lib("*_records.hrl")`
headers, enforcing the
[Erlang record-header rule](contributing.md#write-gleam-and-keep-values-typed)
while keeping OTP `-include_lib(...)` headers such as
`-include_lib("kernel/include/file.hrl")` allowed.
`albedo-lint --erlang-registrations --project DIR` runs it, and
[test/checks/gleam-lint.sh](../test/checks/gleam-lint.sh) runs it against the
checkout before glinter in every profile. It tokenizes sources with OTP's
`erl_scan`, so comments, strings, and character literals scan as non-atom tokens
and quoted atoms such as `'global'` read as their atom names. It resolves
`-import(Module, [Function/Arity, ...]).` declarations by function and arity,
counting each unqualified call's top-level arguments, so an unqualified call
resolves to the module that imports that exact `Function/Arity`. Only a call
with no matching import falls back to an auto-imported BIF. The check has no
preprocessor, so it resolves conservatively. It keeps every module imported
under a `Function/Arity`, including imports in inactive `-ifdef` or `-else`
branches. A call whose arguments use a macro (`?`) has unknown arity and
considers every import of its name, and the BIF of that name. The call counts
when any candidate module's call registers. A `name(` that starts a function
clause, at the start of a form or after `;`, is a head rather than a call. A
local function that `-compile({no_auto_import, [Function/Arity]})` lets shadow a
BIF is not that BIF. An import, `no_auto_import`, or function inside an
`-ifdef`, `-ifndef`, `-if`, `-elif`, or `-else` branch hides a BIF only from
calls in that branch or nested inside it, because another build may compile the
call without it. It then matches the same `M:F` calls (including `ets:lookup`,
`ets:insert`, `ets:whereis`, `ets:tab2list`, and any `pg` or `sqlight_ffi`
call), bare `register/2`, `unregister/1`, and `whereis/1` calls, and bare
`registered()`.

`ets:new` counts only when `named_table` appears in its argument list (whereas
`ets:lookup`, `ets:insert`, `ets:whereis`, and `ets:tab2list` count
unconditionally), and an OTP start counts only when its first argument is a
`{local, _}`, `{global, _}`, or `{via, _, _}` name (so a supervisor child-spec
ID is not a registration). A process started through `proc_lib` registers itself
with `register`, which the check matches.

`apply(M, F, Args)`, `erlang:apply(M, F, Args)`, and `{M, F, [Args]}` tuples
such as a child spec's start count as the call they name when `M` and `F` are
literal atoms, while macros or variables hiding the module, function, name, or
option are not matched. The check also fails on any `.erl` or `.hrl` allow-list
entry that matches no call, so delete an entry when removing the use it covered.

Each allow-list entry names a file, a target (`module:function` for Erlang and
`gleam/module.function` for Gleam APIs), a reason, and a short note. Allowed
reasons are `Cache`, `SingleFlight`, `Subscriptions`, `Lock`, `Setting`,
`HandleName`, `Facility`, and `DaemonService`:

- **`Facility`.** Covers the module that implements a facility flagged at each
  use, such as the `ets:new` in `albedo_process/registry` that creates the table
  its caller names, or `albedo/runtime/shared`'s handle-released persistent
  terms. Each use is reviewed where it happens.
- **`Setting`.** Covers a plain value set once for the whole VM, such as the
  timer scale
  [`albedo_clock.set_scale`](../packages/albedo_clock/src/albedo_clock.gleam)
  keeps in a persistent term.
- **`HandleName`.** Covers a fresh name from `process.new_name` held by an
  opaque handle so a supervised process keeps the same address across restarts.
  The handle is the application interface, not enforced isolation, because the
  actor still registers the name and any Erlang code can find it in
  `registered()`.
- **`DaemonService`.** Covers a daemon-owned singleton service or host dispatch
  table under `apps/albedo/src`, such as the session actor table or host command
  dispatch. Never use it in SDK, extension, or library packages.

For keyed values kept for the VM's lifetime, use
[`albedo_process/pinned`](../packages/albedo_process/src/albedo_process/pinned.gleam)
rather than binding `persistent_term` directly. Do not store a behavior callback
or handler in `pinned`; keep a daemon-owned dispatcher callback visible to
`albedo_process_registration` and allow-listed under `DaemonService`. Use
[`albedo_process/local`](../packages/albedo_process/src/albedo_process/local.gleam)
for typed process dictionary entries. Give each owner a distinct namespace and
use `with_value` to restore scoped state after a return or exception. For
per-process boolean flags, use
[`albedo_process/flag`](../packages/albedo_process/src/albedo_process/flag.gleam).

In SDK, extension, and library packages, do not allow a registered name,
registry key, or persistent term that finds a process, handler, or callback
carrying behavior, and do not find a process by enumerating registered names.
Pass a capability or opaque handle in a context instead. Daemon-owned singletons
and dispatchers under `apps/albedo/src` require explicit `DaemonService` entries
in `registrations.gleam`. Test probes under `test/` are outside these checks and
may enumerate names to inspect a running daemon. The rule tests in
[process_registration_test.gleam](../tools/lint/test/albedo_lint/ownership/process_registration_test.gleam)
run both checks on fixtures.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Test execution](testing.md)
- [Harness runtime](runtime.md)
- [Workspace packages](workspace-packages.md)
