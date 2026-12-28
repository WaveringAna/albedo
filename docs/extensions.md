# Write an extension

Use this guide to add capabilities through an extension. It walks through a
complete extension, then describes the other contributions an extension can
make. Read the [extension reference](../robot-docs/extensions.md),
[plugin contracts](../robot-docs/plugins.md), and
[shared contribution rules](../robot-docs/contributing.md) before choosing an
owner.

Follow the
[SDK import contract](../robot-docs/extensions.md#sdk-imports-and-native-bindings)
when choosing shared helpers, daemon imports, and native bindings. The
[extension API reference](extension-api.md) covers every public SDK function and
explains how to build the searchable reference with exact signatures.

Python is part of the harness, not an extension. Every session has the `python`
tool and a kernel, whatever extensions it enables, so an extension may rely on
the kernel and on the Python bindings it and other extensions contribute. List
in `requires` only the extensions whose features you use, and never `python`.
See [the harness base](../robot-docs/extensions.md#the-harness-base).

Extensions are compiled into Albedo. Adding a source file does not install it
into an already running daemon, and the SDK is currently part of this repository
rather than a separately versioned package.

## The worked example: a session checklist

The [checklist extension](../extensions/checklist/src/albedo_ext_checklist)
keeps a per-session checklist. It is installed but not enabled by default. It
makes one of each common contribution:

- Its own table, created when the extension is installed
- A Python binding (`checklist.add`, `checklist.items`, and `checklist.check`)
  backed by a host route
- A `/checklist` slash command
- A hook that holds a turn once while items are open
- A transfer adapter that carries its rows when a session moves to another
  daemon and posts the moved session a note through the inbox
- A cleaner that deletes its rows with their session

`albedo_ext_checklist` uses the SDK for host access and the generated
`albedo_wire` router for the ACP plan URL. Its
[package manifest](../extensions/checklist/gleam.toml) declares each direct
dependency. The package passes every lint rule without an exception and consists
of these files.

| File                                                                                   | Owns                                                     |
| -------------------------------------------------------------------------------------- | -------------------------------------------------------- |
| [`extension.gleam`](../extensions/checklist/src/albedo_ext_checklist/extension.gleam)  | The declaration, the route, the command, and the hook    |
| [`ledger.gleam`](../extensions/checklist/src/albedo_ext_checklist/ledger.gleam)        | Checklist operations and row conversion                  |
| [`transfer.gleam`](../extensions/checklist/src/albedo_ext_checklist/transfer.gleam)    | The transfer adapter                                     |
| [`gleam.toml`](../extensions/checklist/gleam.toml)                                     | The package and the packages it imports                  |
| [`albedo_ext_checklist.gleam`](../extensions/checklist/src/albedo_ext_checklist.gleam) | The top module, which exports the constructor            |
| [`checklist.py`](../python/bindings/session/albedo_plugins/checklist.py)               | The model's Python binding                               |
| [`checklist_test.py`](../e2e/scenarios/storage/checklist_test.py)                      | The move to another daemon, through the real daemons     |
| [`extensions.gleam`](../apps/albedo/src/albedo/assembly/composition/extensions.gleam)  | The registration, outside the extension's directory      |
| [`shelves.gleam`](../apps/albedo/src/albedo/assembly/composition/shelves.gleam)        | The shelf and line clients show, outside the directory   |
| [`api_docs_test.py`](../e2e/scenarios/extensions/api_docs_test.py)                     | The check that the model is told about every Python call |

Read those files beside the sections below. The sections follow the order you
would write them in.

## Declare the extension

Create the package `extensions/<name>/` as
[add a package](../robot-docs/workspace-packages.md#add-a-package) describes. It
depends on `albedo_sdk` and on the other packages and libraries it imports,
never on another extension. Write the constructor in
`src/albedo_ext_<name>/extension.gleam` under the package. An extension belongs
to that one directory. Its constructor returns an
[`extension.Extension`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam):

```gleam
import albedo_ext_checklist/generated/sql/ledger_sql
import gleam/option.{Some}

pub fn extension() -> extension.Extension {
  extension.Extension(
    name: "checklist",
    description: "A per-session checklist the model keeps and is reminded of before it stops.",
    requires: [],
    plugins: [
      extension.ToolPlugin(extension.ToolContribution(
        ..extension.empty_tool_contribution,
        instructions:,
        python_modules: ["checklist"],
        routes: [
          #("checklist", fn(context: host.Context, method, arguments) {
            route(context.storage, context.session, method, arguments)
          }),
        ],
      )),
      extension.CommandPlugin([add_command()]),
      extension.HookPlugin(remind, fn() { Some([]) }),
      extension.TransferPlugin(transfer.adapter()),
      extension.CleanPlugin(ledger_sql.delete_session),
    ],
    initialise: extension.schema_initialise(ledger_sql.initialise_schema),
    tables: ledger.tables,
    uses: uses,
  )
}

pub const uses = [capability.Inbox, capability.SessionState]
```

Keep the constructor free of I/O and of anything read from the environment. A
sealed build caches the declarations it returns. Callbacks stored in plugins run
later, at their host boundary.

## Keep your own tables

Declare the tables the extension creates in a `pub const tables` of string
literals in a module under its directory, and pass that constant as `tables`.
The `albedo_table_ownership` lint reads the constant, not the constructor call.
Its SQL may name only those tables. Read a core table, such as `sessions`, only
through a typed SDK operation that takes your storage handle. See
[extension storage](../robot-docs/extensions.md#extension-storage).

The initializer is a `fn(extension.Setup) -> Result(Nil, String)`. It runs
inside the installation transaction, before any startup callback, every time the
daemon starts. Make it idempotent, with `CREATE TABLE IF NOT EXISTS` and
`CREATE INDEX IF NOT EXISTS`.

Pass a generated schema function to `extension.schema_initialise` when setup
only installs the schema, and use `extension.no_initialise` when there are no
tables. An extension whose tables refer to the inbox calls
`setup.inbox.initialise(setup.storage)` first and declares `Inbox`.

The checklist's
[schema SQL](../extensions/checklist/src/albedo_ext_checklist/ledger/sql/initialise_schema.sql)
creates `checklist_items` and an index on `(session, done, id)`. Index every
column a delete or a per-session read filters on. Session deletion runs the
cleaner on the shared writer, where a full table scan holds up every other
write. See
[foreign-key indexes](../robot-docs/migrations.md#foreign-key-indexes).

Run generated queries through
[`sdk/storage`](../packages/albedo_sdk/src/albedo_sdk/storage.gleam), never
`sdk/store`. Use `storage.reading` for a read on a reader, `storage.query` for
work on the writer, and `storage.transaction` inside a `query` for several
statements that commit together. `transaction` takes a body whose error is a
`String`. `storage.transaction_with(db, failed, body)` takes a body that fails
with your own error type, and `failed` turns a failure to begin or commit into
that error type. Any error of the body rolls the transaction back. `ledger.add`
uses it to return `Full` for a full checklist. In outline:

```gleam
storage.query(store, fn(db) {
  use <- storage.transaction_with(db, Storage)
  use open <- result.try(
    ledger_sql.count_open_items(db:, session:)
    |> albedo_sqlite.first(missing: "count answered no row")
    |> result.map_error(Storage),
  )
  use <- bool.guard(open >= max_open, Error(Full))
  ledger_sql.insert_item(db:, session:, text:)
  |> albedo_sqlite.first(missing: "insert answered no row")
  |> result.map(item_from_row)
  |> result.map_error(Storage)
})
```

Bound what each session can store, open and finished rows alike. A transfer
carries every row, and the rows stay until the session is deleted. The checklist
refuses a 51st open item and any text over 500 Unicode scalars. When an item is
checked off, `ledger.check` deletes the session's oldest checked items past 50
in the same transaction, through the `(session, done, id)` index.

Scalars are measured with
[`albedo_bytes/scalars`](../packages/albedo_bytes/src/albedo_bytes/scalars.gleam).
The `albedo_text_scalars` lint refuses the grapheme functions of `gleam/string`,
such as `length`, under `src/`.

To add a column later, use an owner-local generated `ALTER` in a
`MigrationPlugin`, as the checklist does for `completion_order`. A transfer
carries every column, and a daemon refuses a segment with a column its own table
lacks, so a new column on a carried table also stops moves to older daemons.

Bump the table's transfer version when the rows change meaning. A
`MigrationPlugin` names itself and declares `migration.Additive` or
`migration.Breaking`. An older daemon that lacks a breaking migration refuses
the home. See [migrations](../robot-docs/migrations.md#downgrades).

## Add a Python binding

A Python binding is a module the kernel loads into every session that enables
the extension. It has two halves:

1. Write the module in its namespace portion under
   `python/bindings/<group>/albedo_plugins`. Keep module names unique across
   portions. The kernel imports `albedo_plugins.<module>` for each name in a
   `ToolPlugin`'s `python_modules`, then calls its `setup(api)`. `setup` returns
   a dict of the names it adds to the model's namespace. The
   [checklist module](../python/bindings/session/albedo_plugins/checklist.py)
   returns `{"checklist": Checklist()}`. Its `setup` puts `api.host` in the
   module's [`HostSlot`](../python/albedo_api.py), and each method calls through
   the slot, as `await _STATE("checklist.add", {"text": text})`. The slot raises
   `RuntimeError` before `setup` runs, and its `dict_reply`, `list_reply` and
   `records` raise `TypeError` for a reply of the wrong shape.
   [`albedo_api.load_plugins`](../python/albedo_api.py) refuses a name another
   module already bound.
2. Serve the calls with a host route, a `#(namespace, handler)` pair in the same
   `ToolPlugin`. A call whose method starts with `namespace.` reaches the
   handler with a `host.Context`, the method, and the arguments as a `Dynamic`.
   Return `Ok(json)`, which the Python call returns, or
   `Error(#(code, message))`, which it raises as `api.HostError` with that
   message and a `code` attribute. Decode arguments with
   [`rpc.args`](../packages/albedo_sdk/src/albedo_sdk/rpc.gleam). If your
   dispatch function returns a domain error, map it to the pair in the handler,
   as the
   [questions route](../extensions/questions/src/albedo_ext_questions/rpc.gleam)
   does:

   ```gleam
   dispatch(context, method, arguments) |> result.map_error(describe)
   ```

The context's `storage` is the extension's handle, bound to the calling session,
and `session` is that session's ID. Key every row by `context.session`, and
check the session on every change, so one session cannot read or change
another's rows by guessing an ID. `ledger.check` updates
`WHERE id=? AND session=?` for this reason. A route that also needs the loaded
workspace reads `context.workspace`. See
[host route context](../robot-docs/plugins.md#host-route-context).

Tell the model about every call in the `ToolPlugin`'s instructions. Name each
one with its binding, as `checklist.add(text)`, and name the error class `setup`
returns. [`api_docs_test.py`](../e2e/scenarios/extensions/api_docs_test.py)
enables every installed extension on a real daemon. It fails for each public
call in the kernel's namespace that the provider request never names, and for
each shipped module with a `setup` that no extension loaded. It needs no list of
plugins.

A route or module name that another enabled extension already contributes makes
your extension inactive for the session, with a warning. Choose names after the
extension.

## Add a slash command

`CommandPlugin` adds commands to the session's catalog. A
[`command.Command`](../packages/albedo_sdk/src/albedo_sdk/command.gleam) chooses
who may call it and what a call does:

- `model_callable: True` adds a method to the Python `commands` object, such as
  `await commands.greet("Ada")`. Its `run` returns `command.Data(json)`, which
  the call returns. That object comes from the `commands` extension, so list it
  in `requires`.
- `user_turn: True` lets a person send the command as a session input. Its `run`
  returns `command.Turn(display, text)`. The transcript shows `display`, and the
  model reads `text` as the person's message.
- `page: True`, built with `command.resource`, names an HTTP resource operation
  that a `ClientPlugin` declares. See
  [declare client operations](#declare-client-operations).

A person reaches a command only through a `user_turn` input or a client
operation. The daemon refuses an input that names a command without `user_turn`.
It calls a `user_turn` command's `run` while preparing the input, before
admitting it, with a context that refuses every state change. As a result, that
`run` must not write anything, even to the extension's own tables.

The checklist's `/checklist <item>` is a `user_turn` command. It does not add
the row itself. Instead, it submits a turn that asks the model to call
`checklist.add`, and without an item it asks the model to review the list. Its
`model_callable` is `False`, because the model has the Python binding.

An extension declares a `command.Command(command.Invocation)`. Its `run` and
`skill_activation` callbacks receive a
[`command.Invocation`](../packages/albedo_sdk/src/albedo_sdk/command.gleam)
carrying the session ID, a `state` callback that reaches session state through
the session's actor, and the extension's handle in `storage`, bound to that
session. The host builds it for each call, so read the handle there rather than
capturing one.

A command receives no inbox, because commands rarely need one. A command acts on
its own session through `state`, or by returning `command.Turn`, and a
`user_turn` command's `run` must not write at all.

A call from the model that posts to a session belongs in a host route, whose
`host.Context.inbox` the host gates on `Inbox`, as the run extension's `jobs`
route posts a notice of a job result nobody read. A command that must post
anyway builds its closure in a `StartupPlugin`, from the `extension.Startup`
inbox, and returns it as `extension.StartedCommand`.

## Add a hook

Checklist acts on `Stopping`, so its hook asks for no inner Python call reports.

```gleam
extension.HookPlugin(remind, fn() { Some([]) })
```

For a hook that needs `Calling` or `Called` reports from every inner Python
call, use `extension.hook_plugin(ask)`. To receive reports for specific calls,
return `Some(names)` from the filter.

The hook is a `fn(hook.Context, hook.Event) -> hook.Verdict`. Its context
carries the session, the workspace the session loaded, and the extension's
handle, bound to that session. Read them there. Do not capture a handle in the
hook, because the composition is copied between processes. Set `hook` on a
managed contribution instead only when the hook needs something preparation
supplies, as the agents extension's hook needs `Preparation.letters`.

The checklist's `remind` matches `hook.Stopping(held: 0, awaiting: False, ..)`,
when the model is ending a turn that no hook has held yet and no background job
or cell will wake the session again. When an open item was not yet in a
reminder, `remind` returns a `block` verdict that lists every open item, marks
them reminded, and the loop commits the reason as input the model reads and runs
another step. A `hook.Prompted` with a `human` clears the marks, so each request
from the person can end in one reminder, while wakes from jobs and letters
cannot repeat it.

Every other event, and any turn that hooks already held, gets `hook.proceed` so
the reminder cannot loop. `held` is the loop's count of holds in this turn by
every hook, kept in memory only. If another hook holds the turn first, the
checklist does not remind in that turn. A read failure becomes a note the person
sees, and the turn proceeds.

A hook runs in the turn, so keep it to a bounded indexed read. See the
[hook reference](../robot-docs/hooks.md) for every event, the merge rules, and
what the model and the person see.

## Declare capabilities

Some context fields carry authority beyond the extension's own session data,
such as `inbox`, `control`, or `session_state`. List the ones the extension's
code reads in a `pub const uses` of
[`capability.Capability`](../packages/albedo_sdk/src/albedo_sdk/capability.gleam)
constructors, and pass it as `uses`. The host replaces each capability the
extension does not declare with a stand-in that refuses. Pass `uses: []` when
the extension reads none.

The `albedo_extension_capability` lint flags a read that `uses` does not cover,
and a declared capability the extension never reads. The checklist reads only
`inbox` on the `transfer.Activation` its adapter receives, so it declares
`[capability.Inbox]`. The storage handle, session ID, and workspace are plain
data and need no declaration. See
[extension capabilities](../robot-docs/extensions.md#extension-capabilities).

## Carry rows when a session moves

A session can move to another daemon. A `TransferPlugin` declares which of the
extension's rows move with it. Without one, the rows stay behind. Build the
adapter with `transfer.declare(owner, tables, exclusions)` from
[`albedo_sdk/transfer`](../packages/albedo_sdk/src/albedo_sdk/transfer.gleam),
and set the fields you need with a record update:

```gleam
transfer.Adapter(
  ..transfer.declare(
    "checklist",
    [Table("checklist_items", 1, transfer.session_scope)],
    [],
  ),
  shifts: [Shift("checklist_items", "id", RowId("checklist_items"))],
  activate:,
)
```

- A `Table`'s filter is a SQL condition over the table's rows. It may read the
  `transfer_scope(id)` view of the moving sessions, `transfer_workspace(path)`,
  and `transfer_images(hash)`. Use `transfer.session_scope` for rows selected by
  their `session` column, and keep other filters in the owning extension's SQL.
  The target checks the version on import and refuses a segment whose version it
  does not know. Because the target imports owners and each owner's tables in
  declaration order, list a table after the tables its rows refer to.
- An `INTEGER PRIMARY KEY` collides with the target's own rows. Declare a
  `Shift` with `RowId(table)` for it, and for every column that holds one of
  those numbers, so the target renumbers them after its own. Without it, the
  import fails with `transfer_collision`.
- `workspaces` lists `#(table, column)` cells that hold a workspace path. The
  import rewrites them for the destination.
- `redacted` lists `#(table, column)` TEXT cells that hold a secret. The export
  writes a random `credentials` reference that names no secret in their place,
  so the archive carries no secret. `rewrites` change a cell as it imports, such
  as the secret a source from before redaction exported. `disabled` lists
  `#(table, column)` INTEGER flags exported as `0`. Use it to turn off a row
  whose redacted secret a daemon that reads the column as the secret itself
  would act on, because anyone who reads the archive knows that value. See
  [staged extension secrets](../robot-docs/auth.md#staged-extension-secrets).
- `activate` runs on the target as the import goes live, inside the activation's
  transaction. It receives a `transfer.Activation` with the imported `sessions`,
  the extension's `storage` handle, the daemon's `inbox`, and the transaction's
  connection. It answers what must be set up again on the target, such as a
  moved bot's token, and the import's status lists those notes under `lost`. The
  target names them itself, so a move from a source that listed no bindings
  still shows them. Post with `inbox.post_in` on that connection so the input
  commits with the import. The checklist posts each imported session with open
  items a note, keyed `input.Latest`, so a retried activation replaces a note
  still waiting instead of adding another. It ignores a full inbox, because a
  courtesy note must not fail a move.

List a table that should not move in `exclusions`, with the reason. The transfer
code does not read exclusions, but
[`transfer_coverage_test.py`](../test/harness/daemon/transfer_coverage_test.py)
checks them. Every table the daemon creates must be some owner's `Table` or some
owner's `Excluded`, exactly once, so a new table cannot silently stay behind
when its session moves. See
[moving a session](../robot-docs/workspaces.md#moving-a-session).

## Delete rows with the session

A `CleanPlugin` deletes the extension's rows for a session inside the session
delete's transaction. Every installed extension's cleaner runs, enabled for the
session or not.

The checklist registers `extension.CleanPlugin(ledger_sql.delete_session)` with
its generated delete function. An error rolls back the session deletion. See the
[checklist cleanup SQL](../extensions/checklist/src/albedo_ext_checklist/ledger/sql/delete_session.sql).

## Register the extension

Export the constructor from the package's top module,
`src/albedo_ext_<name>.gleam`. Name the package as a path dependency in albedo's
`gleam.toml`, import the top module in
[`apps/albedo/src/albedo/assembly/composition/extensions.gleam`](../apps/albedo/src/albedo/assembly/composition/extensions.gleam),
and add its constructor to the first list in `declared()`. Add its name to the
second list, `default_enabled`, only if every session should have it.

The checklist is installed but not enabled by default, because its hook changes
how every turn ends. A person enables it per session through `/extensions`, or
for every session in the global defaults.

Clients show each built-in extension on a shelf with a one-line summary from
[`shelves.gleam`](../apps/albedo/src/albedo/assembly/composition/shelves.gleam).
An extension without an entry lands on a shelf guessed from its plugins, which
for most features is `reach`. Add an entry for a built-in feature.

Compile, lint, and check the package:

```sh
nix develop -c sh -c 'cd apps/albedo && gleam check'
nix develop -c test/checks/gleam-lint.sh
nix develop -c test/packages.sh check albedo_ext_<name>
```

## Test it through the daemon

Test each contribution in the cheapest place that can see it. The checklist's
ledger and its stop hook's single hold are checked against a model in
[`checklist_ledger_test.gleam`](../apps/albedo/test/albedo/assembly/composition/tools/checklist_ledger_test.gleam),
and its cleaner by the schema-wide deletion check in
[`session_delete_tables_test.gleam`](../apps/albedo/test/albedo/session/session_delete_tables_test.gleam).
[`checklist_test.py`](../e2e/scenarios/storage/checklist_test.py) keeps what
only daemons show: a cell that calls the binding from a live kernel, and a move
to a peer daemon whose own items already use the moved ids. The scripted model
replies to each user message with a Python cell chosen by a marker in the
message. Enable the extension for a test's session with
`app.patch_session(session, {"selection": {"extensions": {"checklist": True}}})`.

The [shared harness](../e2e/harness.py) supplies the daemons. Run an extension's
scenarios from the repository root with the built CLI:

```sh
nix develop -c go -C cli build -o bin/ ./cmd/albedo...
ALBEDO_NO_BROWSER=1 nix develop -c e2e/run.sh extensions/checklist/e2e
```

The run compiles a daemon snapshot of the current checkout once and boots every
scenario's daemon from it. Name the file after the extension, because
`./test.sh` selects an end-to-end file whose name shares a word with a changed
path. Check that each scenario fails when its contribution is removed. Follow
the [test policy](../robot-docs/writing-tests.md).

## Read settings

An extension reads its own section of `extensions.json` through
[`sdk/settings`](../packages/albedo_sdk/src/albedo_sdk/settings.gleam). Declare
the section once, register it with `SettingsPlugin`, and load it when a callback
runs:

```gleam
fn configuration() -> settings.Section(String) {
  let prefix =
    settings.text("prefix", "greeting prefix", "Text before a name.", "Hello")
  settings.section(
    "greeting",
    "greeting",
    settings.Tools,
    [settings.field(prefix)],
    {
      use value <- settings.value(prefix)
      decode.success(value)
    },
    fn(value) { Ok(value) },
  )
}

// In the plugin list:
extension.SettingsPlugin(settings.declaration(configuration()))

// In a route, command, or hook:
use prefix <- result.try(settings.load_section(configuration()))
```

The web and terminal clients use the declared label, descriptions, types, and
bounds to build a [settings pane](../robot-docs/extensions.md#settings-panes)
when this extension is enabled globally. Open **greeting** under **extensions**
in **settings** in either client to edit the prefix.

To add a service account alongside those fields, give the `oauth.Service` login
the same provider ID as the section name, and use the service name for its
label. For example, [Honcho](../extensions/honcho/src/albedo_ext_honcho.gleam)
registers both `SettingsPlugin` and `LoginPlugin` under `honcho`. Both clients
put the account controls beside its workspace and peer fields.

`settings.load_section` validates the saved section and returns the default when
the section or key is missing. Invalid saved settings return an error instead of
being replaced. Load settings in callbacks, not in the constructor, so a sealed
build does not freeze one home's settings. A test that writes settings before
the daemon boots uses `prepare=lambda app: app.write_extensions(...)`. See
[persisted settings](../robot-docs/settings.md).

## Choose the contributions

Choose plugin types from the current `Plugin` definition in
[`extension.gleam`](../packages/albedo_sdk/src/albedo_sdk/extension.gleam)
instead of copying an old inventory:

- Use `ToolPlugin` for static instructions, tools, Python modules, and host
  routes.
- Use `CommandPlugin` for static commands.
- Use `extension.hook_plugin` for an unrestricted static hook, or pass an inner
  call filter to `HookPlugin` (see
  [hooks](../robot-docs/hooks.md#hook-context)).
- Use `ManagedPlugin` when a contribution must be prepared before use.
- Use `OwnedManagedPlugin` when allocated resources must survive preparation
  handoff safely.

If a route needs only the values on `host.Context`, keep the route in
`ToolPlugin` and do not add a managed contribution that only returns routes.

Keep schema, data migrations, deletion cleanup, and transfer behavior with the
extension that owns the data. See [migrations](../robot-docs/migrations.md) and
[extension lifecycle rules](../robot-docs/contributing.md#preserve-extension-lifecycle-boundaries).

## Connect host routes

Use [`host.Route`](../packages/albedo_sdk/src/albedo_sdk/host.gleam) for
Python-to-host calls. A route receives `host.Context`, a method string, and
dynamically typed arguments. It returns JSON or an error pair.

The context supplies the extension's storage handle, the session ID, the loaded
workspace, and the providers from the active composition. Use its supplied
callbacks for progress and captured user-command output. The providers, captured
output, and other authority-bearing fields are
[capabilities](../robot-docs/extensions.md#extension-capabilities) that the
route's extension must declare in `uses`. Other session operations and durable
observations use the
[typed SDK APIs](../robot-docs/extensions.md#session-data-and-effects).

Declare routes that need only context values in `ToolPlugin`. Follow the
[checklist route](../extensions/checklist/src/albedo_ext_checklist/extension.gleam),
which passes `context.storage` and `context.session` to its handler, and the
[work route](../extensions/work/src/albedo_ext_work/extension.gleam), which also
passes `context.workspace`. Use this loaded workspace instead of querying
session settings or reading the process working directory. See the
[context snapshot contract](../robot-docs/plugins.md#host-route-context).

Resolve providers from the supplied context. Do not capture the installation
registry as a substitute for the active session composition. Keep HTTP service
admission separate from session host routes. The
[extension HTTP contract](http-extensions.md) describes caller permissions,
conditional edits, and notifications.

## Declare client operations

Use `ClientPlugin` for human commands that read or change an HTTP resource.
Start with
[`client_api.operation`](../packages/albedo_sdk/src/albedo_sdk/client_api.gleam)
and the generated `albedo_wire_operations` constant
([wire generator](../packages/albedo_wire/generate.sh)). Override the bindings
and result constraints the operation needs. Reserve `operation_defaults` for
custom operations without a single catalog entry. Use `text_field`,
`integer_field`, `choice_field` and `form_body` for common cases. Preserve
custom labels, defaults, validators and success statuses. Use generated
`albedo_wire/common` `FormField` and `Binding` types when constructing fields
and bindings directly. Build page actions with `client_api.actions` and
propagate its error before passing the actions to `client_api.page`. See
[client declaration checks](../robot-docs/plugins.md#client-declarations).

Follow the
[work declaration](../extensions/work/src/albedo_ext_work/extension.gleam) and
its [page actions](../extensions/work/src/albedo_ext_work/service.gleam). Keep
model host routes separate from HTTP operations. Read
[client API ownership](client-api.md) for transport, recovery, and authorization
boundaries.

## Prepare session contributions

Follow the
[schedule extension](../extensions/schedule/src/albedo_ext_schedule/extension.gleam)
for a managed contribution that builds a command from the supplied store and
session ID. Start from `extension.empty()` and fill the contribution fields you
need.

For an `OwnedManagedPlugin` whose worker only observes session events, use
[`worker.observer`](../packages/albedo_sdk/src/albedo_sdk/worker.gleam). Pass
the preparation owner from the `extension.Preparation` it receives, the worker
loop, the message constructor that wraps a session handle and event, and the
startup wait in milliseconds. Wrap its owned result in `Some` and map its
`Error(Nil)` to the extension startup message:

```gleam
worker.observer(preparation.owner, run, Observed, 5000)
|> result.map(Some)
|> result.replace_error("the worker did not start")
```

`observer` builds the managed contribution from `extension.empty()`. Use
`worker.start` when other callbacks need the worker inbox, then attach its
lifecycle with `extension.owned(contribution, started.adopt, started.close)`.
Return `Ok(None)` only when preparation retains no resource or contribution. See
the
[owned worker helper reference](../robot-docs/plugins.md#owned-worker-helper).

Keep event observers short. They run inside the session actor, so send work to
its owner and return instead of blocking. Run command handlers outside the actor
whose state operations they call. See
[plugin contracts](../robot-docs/plugins.md) and
[commands](../robot-docs/commands.md).

Give allocated resources an explicit cleanup owner. Make close callbacks
idempotent. For owned preparation, establish lifecycle monitors before readiness
and complete adoption before publication. Preserve saved selection when applying
it fails. The
[shared lifecycle rules](../robot-docs/contributing.md#preserve-extension-lifecycle-boundaries)
describe the required failure boundaries.

## Report hooks

[Add a hook](#add-a-hook) shows a hook that steers turns. A hook that only
observes work must send the event to its owner and return `hook.proceed`
promptly.

For calls inside Python cells, use
[`albedo_hook`](../python/runtime/wire/albedo_hook.py). Use
`reported(name, fields)` when method parameters map to hook arguments, or
`around(name, arguments, run)` for an asynchronous callback. Execute with the
rewritten arguments, not the original arguments. Use `before` and `after` when
completion must be reported separately.

For command-hook configuration, inspect the parser in
[`albedo_hook_command.py`](../python/runtime/process/albedo_hook_command.py).
The [hook reference](../robot-docs/hooks.md#command-hooks) describes command
execution and failure behavior. Command hooks are not a fail-closed security
boundary.

## Expose a JSON service

Define the operations under `/extensions/{your-extension}/` in
[OpenAPI](openapi.yaml) and [regenerate the clients](contributing-api.md). For
buffered JSON with daemon-token authentication, import
[`albedo_sdk/service`](../packages/albedo_sdk/src/albedo_sdk/service.gleam) as
`http_service`. Register the service with a body limit in bytes.

```gleam
extension.ServicePlugin(http_service.routes(65_536, service.routes()))
```

Return `http_api.Routes("work", handle)` from `service.routes()`, replacing
`work` with your extension's mount name. Match the generated route in
`handle(daemon, request, route, matched)` and use `http_api.matched_schema` with
a generated decoder for a JSON body. Return a response or an `http_api.Failure`.
See the [work service](../extensions/work/src/albedo_ext_work/service.gleam) and
the [SDK helpers](../packages/albedo_sdk/src/albedo_sdk/http_api.gleam).

Read the [HTTP service contract](../robot-docs/plugins.md#http-services) for
negotiation and admission behavior. Use `extension.Service` directly when routes
need streaming, non-JSON responses, different authentication, or different body
limits per route.

## Register and check the extension

Register the constructor as [register the extension](#register-the-extension)
describes. Keep discovery read-only and ensure failed preparation leaves no
callable contributions from the rejected bundle.

Exercise the externally visible change through the
[end-to-end harness](../robot-docs/testing.md). Cover the relevant activation,
failure, and cleanup paths. Update the canonical feature page with the behavior,
limits, and guidance callers need, then follow the
[repository checks](../AGENTS.md#use-the-project-tools).
