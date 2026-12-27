//// A broken extension must cost only itself. Albedo loads third-party
//// extensions into the same session as its own, and a plugin that fails or
//// raises used to take the whole session with it: no tools, no turn, no
//// reply, and for a tool error a dead subagent. E2E cannot reach this,
//// because the daemon only loads albedo's own registry, so the rule is
//// checked here against deliberately broken extensions.

import albedo_ext_artifacts/extension as artifacts
import albedo_ext_checklist/extension as checklist
import albedo_ext_honcho
import albedo_ext_mcp/extension as mcp
import albedo_ext_schedule/extension as schedule
import albedo_ext_webhooks/extension as webhooks

import albedo/assembly/composition/selection
import albedo/records/storage/sessions/family as core_family
import albedo/runtime/services/core_store
import albedo_sdk/editor_mcp
import albedo_sdk/session_info
import albedo_sqlite

import albedo/assembly/composition/composition
import albedo/assembly/composition/extensions
import albedo/kernel/commands/base
import albedo/kernel/commands/python_tool
import albedo/records/history/conversation
import albedo/records/storage/inbox
import albedo/runtime
import albedo/support/store_fixture
import albedo/workspace/worktree
import albedo_model as types
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/peers
import albedo_sdk/settings
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/tool
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleeunit/should

/// A session over `installed`, every one of them enabled.
fn host(
  installed: List(extension.Extension),
) -> #(runtime.Runtime, runtime.Session) {
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(
        installed,
        list.map(installed, fn(extension) { extension.name }),
      ),
    )
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        "broken-extension-test",
        "new session",
        "/tmp",
        "provider",
        "model",
        types.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  let assert Ok(session) =
    runtime.open_session(host, "broken-extension-test", "/tmp")
  #(host, session)
}

/// An extension whose only tool answers, named after it.
fn healthy(name: String) -> extension.Extension {
  extension.Extension(
    name,
    "answers",
    [],
    [
      extension.ToolPlugin(
        extension.ToolContribution(..extension.empty_tool_contribution, tools: [
          answering(name),
        ]),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn answering(name: String) -> extension.Tool {
  tool.text(
    name,
    "answers",
    False,
    [],
    [],
    decode.success(Nil),
    "usage",
    fn(_, _) { Ok("answered") },
  )
}

fn tool_only(name: String, value: extension.Tool) -> extension.Extension {
  extension.Extension(
    name,
    "one tool",
    [],
    [
      extension.ToolPlugin(
        extension.ToolContribution(..extension.empty_tool_contribution, tools: [
          value,
        ]),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn plugin_only(name: String, plugin: extension.Plugin) -> extension.Extension {
  extension.Extension(
    name,
    "one plugin",
    [],
    [plugin],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// The session's tools: python, which every session has whatever fails, then
/// the extensions' own.
fn tool_names(session: runtime.Session) -> List(String) {
  runtime.tools(runtime.prepared(session)) |> list.map(fn(tool) { tool.name })
}

fn warned_about(session: runtime.Session, name: String) -> Bool {
  runtime.warnings(session)
  |> list.any(fn(warning) { string.contains(warning, name) })
}

fn answer(
  host: runtime.Runtime,
  session: runtime.Session,
  name: String,
) -> String {
  let assert Ok(#(types.ToolOutput(_, body, _), _)) =
    runtime.invoke(
      host,
      session,
      "turn",
      types.ToolCall("call_1", name, "{}"),
      types.any_images,
      types.request_clip_budget,
    )
  body
}

pub fn a_failed_or_crashed_context_load_keeps_the_session_test() -> Nil {
  let #(host, session) =
    host([
      plugin_only("sulky", extension.ContextPlugin(fn(_) { Error("no root") })),
      plugin_only("exploding", extension.ContextPlugin(fn(_) { panic as "bug" })),
      healthy("working"),
    ])
  tool_names(session) |> should.equal(["python", "working"])
  warned_about(session, "sulky") |> should.be_true
  warned_about(session, "exploding") |> should.be_true
  runtime.stop(host)
}

pub fn a_failed_or_crashed_prepare_keeps_the_session_test() -> Nil {
  let #(host, session) =
    host([
      plugin_only(
        "sulky",
        extension.ManagedPlugin(fn(_) { Error("no server") }),
      ),
      plugin_only("exploding", extension.ManagedPlugin(fn(_) { panic as "bug" })),
      healthy("working"),
    ])
  tool_names(session) |> should.equal(["python", "working"])
  warned_about(session, "sulky") |> should.be_true
  warned_about(session, "exploding") |> should.be_true
  runtime.stop(host)
}

/// A static collision is refused when the extension is selected; one a
/// managed plugin only discovers while preparing, as an MCP server's tool
/// list does, reaches the session and must lose there.
pub fn a_colliding_extension_loses_only_itself_test() -> Nil {
  let #(host, session) =
    host([
      healthy("echo"),
      plugin_only(
        "squatter",
        extension.ManagedPlugin(fn(_) {
          Ok(extension.Managed(..extension.empty(), tools: [answering("echo")]))
        }),
      ),
    ])
  tool_names(session) |> should.equal(["python", "echo"])
  warned_about(session, "squatter") |> should.be_true
  answer(host, session, "echo") |> should.equal("answered")
  runtime.stop(host)
}

pub fn a_crashing_tool_answers_instead_of_ending_the_turn_test() -> Nil {
  let #(host, session) =
    host([
      tool_only(
        "exploding",
        extension.Tool(
          types.Tool("boom", "crashes", tool.schema([], []), False),
          fn(_, _) { panic as "tool bug" },
          fn(_) { None },
        ),
      ),
    ])
  let reason = error_of(answer(host, session, "boom"))
  string.contains(reason, "boom crashed") |> should.be_true
  string.contains(reason, "inspect") |> should.be_true
  runtime.stop(host)
}

pub fn a_fatal_tool_still_ends_the_turn_test() -> Nil {
  let #(host, session) =
    host([
      tool_only(
        "strict",
        extension.Tool(
          types.Tool("record", "cannot record", tool.schema([], []), False),
          fn(_, _) { Error(extension.Fatal("transcript storage failed")) },
          fn(_) { None },
        ),
      ),
    ])
  runtime.invoke(
    host,
    session,
    "turn",
    types.ToolCall("call_1", "record", "{}"),
    types.any_images,
    types.request_clip_budget,
  )
  |> should.equal(Error("transcript storage failed"))
  runtime.stop(host)
}

pub fn a_crashing_observer_leaves_the_session_working_test() -> Nil {
  let #(host, session) =
    host([
      plugin_only(
        "exploding",
        extension.ManagedPlugin(fn(_) {
          Ok(
            extension.Managed(..extension.empty(), observe: fn(_, _) {
              panic as "observer bug"
            }),
          )
        }),
      ),
      healthy("working"),
    ])
  runtime.observe(
    runtime.prepared(session),
    extension.Session(
      "broken-extension-test",
      fn(_, _) { Error("no upstream") },
      fn(_) { Nil },
      fn() { False },
    ),
    extension.Stirred,
  )
  answer(host, session, "working") |> should.equal("answered")
  runtime.stop(host)
}

fn error_of(body: String) -> String {
  let assert Ok(reason) =
    json.parse(body, decode.field("error", decode.string, decode.success))
  reason
}

/// An extension whose initialiser `fails`, for the quarantine cases.
fn uninstallable(name: String, fails: fn() -> Nil) -> extension.Extension {
  extension.Extension(
    name,
    "will not install",
    [],
    [
      extension.ToolPlugin(
        extension.ToolContribution(..extension.empty_tool_contribution, tools: [
          answering(name),
        ]),
      ),
    ],
    fn(_) {
      fails()
      Error("no tables")
    },
    tables: [],
    uses: [],
  )
}

fn summary(
  host: runtime.Runtime,
  name: String,
) -> Result(extension.Summary, Nil) {
  let assert Ok(summaries) =
    runtime.extension_summaries(host, "broken-extension-test")
  list.find(summaries, fn(summary) { summary.name == name })
}

pub fn an_extension_that_cannot_install_is_quarantined_test() -> Nil {
  let #(host, session) =
    host([
      uninstallable("sulky", fn() { Nil }),
      uninstallable("exploding", fn() { panic as "initialiser bug" }),
      healthy("working"),
    ])
  tool_names(session) |> should.equal(["python", "working"])
  let assert Ok(extension.Summary(quarantined: Some(reason), enabled: False, ..)) =
    summary(host, "sulky")
  string.contains(reason, "no tables") |> should.be_true
  let assert Ok(extension.Summary(quarantined: Some(crash), ..)) =
    summary(host, "exploding")
  string.contains(crash, "initialiser bug") |> should.be_true
  runtime.stop(host)
}

/// An extension whose settings declaration the daemon could not serve: its
/// defaults break its own rules, it declares another extension's section, or
/// its section is one the daemon declares itself.
fn misdeclared(
  name: String,
  section: String,
  default: Int,
) -> extension.Extension {
  let limit = settings.whole("limit", "Limit", "a limit", default, 1, 9)
  extension.Extension(
    name,
    "declares settings",
    [],
    [
      extension.SettingsPlugin(
        settings.declaration(settings.section(
          section,
          "Misdeclared",
          settings.Tools,
          [settings.field(limit)],
          settings.value(limit, decode.success),
          Ok,
        )),
      ),
      extension.ToolPlugin(
        extension.ToolContribution(..extension.empty_tool_contribution, tools: [
          answering(name),
        ]),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

pub fn an_extension_that_misdeclares_its_settings_is_quarantined_test() -> Nil {
  let #(host, session) =
    host([
      misdeclared("unreachable", "unreachable", 0),
      misdeclared("squatter", "working", 5),
      misdeclared("subagents", "subagents", 5),
      misdeclared("working", "working", 5),
    ])
  tool_names(session) |> should.equal(["python", "working"])
  let assert Ok(extension.Summary(quarantined: Some(_), ..)) =
    summary(host, "unreachable")
  let assert Ok(extension.Summary(quarantined: Some(_), ..)) =
    summary(host, "squatter")
  let assert Ok(extension.Summary(quarantined: Some(_), ..)) =
    summary(host, "subagents")
  runtime.stop(host)
}

pub fn a_quarantined_requirement_takes_its_dependents_with_it_test() -> Nil {
  let #(host, session) =
    host([
      uninstallable("engine", fn() { Nil }),
      extension.Extension(
        "rider",
        "needs the engine",
        ["engine"],
        [
          extension.ToolPlugin(
            extension.ToolContribution(
              ..extension.empty_tool_contribution,
              tools: [answering("rider")],
            ),
          ),
        ],
        extension.no_initialise,
        tables: [],
        uses: [],
      ),
      healthy("working"),
    ])
  tool_names(session) |> should.equal(["python", "working"])
  let assert Ok(extension.Summary(quarantined: Some(reason), ..)) =
    summary(host, "rider")
  string.contains(reason, "it requires engine") |> should.be_true
  runtime.stop(host)
}

pub fn a_quarantined_extension_cannot_be_enabled_test() -> Nil {
  let #(host, _) =
    host([uninstallable("sulky", fn() { Nil }), healthy("working")])
  let assert Error(refusal) =
    runtime.reload_extension(
      host,
      "broken-extension-test",
      "/tmp",
      "sulky",
      True,
    )
  string.contains(refusal, "quarantined") |> should.be_true
  runtime.stop(host)
}

/// Mixed plugins and transitive failures require synthetic registry entries;
/// the daemon only installs its compiled registry.
pub fn a_failed_bundle_removes_all_capabilities_and_dependents_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let closed = process.new_subject()
  let managed = fn(name) {
    extension.ManagedPlugin(fn(_) {
      Ok(
        extension.Managed(
          ..extension.empty(),
          tools: [answering(name)],
          close: fn() { process.send(closed, name) },
        ),
      )
    })
  }
  let extensions = [
    extension.Extension(
      "dependent",
      "dependent",
      ["broken"],
      [managed("dependent")],
      extension.no_initialise,
      tables: [],
      uses: [],
    ),
    extension.Extension(
      "transitive",
      "transitive",
      ["dependent"],
      [managed("transitive")],
      extension.no_initialise,
      tables: [],
      uses: [],
    ),
    extension.Extension(
      "broken",
      "mixed",
      [],
      [
        extension.ToolPlugin(
          extension.ToolContribution(
            ..extension.empty_tool_contribution,
            instructions: "must disappear",
            tools: [answering("static")],
          ),
        ),
        managed("prepared"),
        extension.ManagedPlugin(fn(_) { Error("prepare refused") }),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    ),
    healthy("working"),
  ]
  let composed =
    composition.compose(
      base.contribution(),
      extensions,
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
      Ok("/tmp"),
      selection.capability([], []),
      worktree.capability([], []),
    )
  composition.tools(composed)
  |> list.map(fn(tool) { tool.definition.name })
  |> should.equal(["python", "working"])
  composition.extensions(composed)
  |> list.map(fn(item) { item.name })
  |> should.equal(["working"])
  composition.requested(composed) |> list.length |> should.equal(4)
  composition.inactive(composed) |> list.length |> should.equal(3)
  // The broken bundle's instructions go with it; the python tool's stay.
  let instructions = string.join(composition.instruction_blocks(composed), "\n")
  string.contains(instructions, "must disappear") |> should.be_false
  string.ends_with(instructions, python_tool.instructions) |> should.be_true
  process.receive(closed, 100) |> should.equal(Ok("prepared"))
  // Dependents of the broken bundle are never prepared, so none closes.
  process.receive(closed, 0) |> should.equal(Error(Nil))
  composition.close(composed)
  process.receive(closed, 0) |> should.equal(Error(Nil))
  assert store.close(ledger) == Ok(Nil)
}

pub fn context_failure_never_prepares_the_rest_of_the_bundle_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let prepared = process.new_subject()
  let composed =
    composition.compose(
      base.contribution(),
      [
        extension.Extension(
          "broken",
          "context",
          [],
          [
            extension.ContextPlugin(fn(_) { Error("context refused") }),
            extension.ManagedPlugin(fn(_) {
              process.send(prepared, Nil)
              Ok(extension.empty())
            }),
          ],
          extension.no_initialise,
          tables: [],
          uses: [],
        ),
      ],
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
      Ok("/tmp"),
      selection.capability([], []),
      worktree.capability([], []),
    )
  composition.extensions(composed) |> should.equal([])
  process.receive(prepared, 0) |> should.equal(Error(Nil))
  composition.close(composed)
  assert store.close(ledger) == Ok(Nil)
}

pub fn registry_order_resolves_whole_bundle_collisions_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let closed = process.new_subject()
  let composed =
    composition.compose(
      base.contribution(),
      [
        plugin_only(
          "first",
          extension.ManagedPlugin(fn(_) {
            Ok(
              extension.Managed(..extension.empty(), tools: [
                answering("claimed"),
              ]),
            )
          }),
        ),
        extension.Extension(
          "loser",
          "mixed",
          [],
          [
            extension.ToolPlugin(
              extension.ToolContribution(
                ..extension.empty_tool_contribution,
                tools: [answering("claimed"), answering("extra")],
              ),
            ),
            extension.ManagedPlugin(fn(_) {
              Ok(
                extension.Managed(..extension.empty(), close: fn() {
                  process.send(closed, Nil)
                }),
              )
            }),
          ],
          extension.no_initialise,
          tables: [],
          uses: [],
        ),
      ],
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
      Ok("/tmp"),
      selection.capability([], []),
      worktree.capability([], []),
    )
  composition.tools(composed)
  |> list.map(fn(tool) { tool.definition.name })
  |> should.equal(["python", "claimed"])
  composition.extensions(composed)
  |> list.map(fn(item) { item.name })
  |> should.equal(["first"])
  process.receive(closed, 100) |> should.equal(Ok(Nil))
  composition.close(composed)
  process.receive(closed, 0) |> should.equal(Error(Nil))
  assert store.close(ledger) == Ok(Nil)
}

/// A module name is its file, so only a module listed as shared may come from
/// two extensions; any other repeat costs the later extension, by name.
pub fn only_a_shared_python_module_may_come_from_two_extensions_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let module = fn(name, module) {
    plugin_only(
      name,
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          python_modules: [module],
        ),
      ),
    )
  }
  let shared = fn(name, module) {
    plugin_only(
      name,
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          shared_python_modules: [module],
        ),
      ),
    )
  }
  let composed =
    composition.compose(
      base.contribution(),
      [
        shared("configured", "mcp"),
        shared("editor", "mcp"),
        module("first", "vent"),
        module("copycat", "vent"),
      ],
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
      Ok("/tmp"),
      selection.capability([], []),
      worktree.capability([], []),
    )
  composition.extensions(composed)
  |> list.map(fn(item) { item.name })
  |> should.equal(["configured", "editor", "first"])
  composition.python_modules(composed) |> should.equal(["mcp", "vent"])
  let assert [#("copycat", reason)] = composition.inactive(composed)
  string.contains(
    reason,
    "python module albedo_plugins.vent comes from both first and copycat",
  )
  |> should.be_true
  composition.close(composed)
  assert store.close(ledger) == Ok(Nil)
}

pub fn workers_start_after_schema_commit_and_failed_schema_rolls_back_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let worker =
    extension.Extension(
      "worker",
      "reads committed schemas",
      [],
      [
        extension.StartupPlugin(fn(host) {
          store.snapshot(storage.ledger(host.storage), fn(db) {
            store_fixture.one(
              db,
              "SELECT COUNT(*) FROM sqlite_master WHERE name IN ('worker_schema','later_schema')",
              [],
              decode.field(0, decode.int, decode.success),
              "missing",
            )
          })
          |> should.equal(Ok(2))
          Ok([])
        }),
      ],
      extension.storage_initialise(fn(scope) {
        let ledger = storage.ledger(scope)
        store.query(ledger, albedo_sqlite.exec(
          "CREATE TABLE worker_schema(value)",
          on: _,
        ))
      }),
      tables: [],
      uses: [],
    )
  let failed =
    extension.Extension(
      "failed",
      "partial DDL",
      [],
      [],
      extension.storage_initialise(fn(scope) {
        let ledger = storage.ledger(scope)
        let assert Ok(_) =
          store.query(ledger, albedo_sqlite.exec(
            "CREATE TABLE partial_schema(value)",
            on: _,
          ))
        Error("schema failed")
      }),
      tables: [],
      uses: [],
    )
  let later =
    extension.Extension(
      "later",
      "later schema",
      [],
      [],
      extension.storage_initialise(fn(scope) {
        let ledger = storage.ledger(scope)
        store.query(ledger, albedo_sqlite.exec(
          "CREATE TABLE later_schema(value)",
          on: _,
        ))
      }),
      tables: [],
      uses: [],
    )
  let assert Ok(#(installed, quarantined)) =
    extension.install([worker, failed, later], [], [], startup(ledger))
  list.map(installed, fn(extension) { extension.name })
  |> should.equal(["worker", "later"])
  list.length(quarantined) |> should.equal(1)
  store.query(ledger, fn(db) {
    store_fixture.one(
      db,
      "SELECT COUNT(*) FROM sqlite_master WHERE name='partial_schema'",
      [],
      decode.field(0, decode.int, decode.success),
      "missing",
    )
  })
  |> should.equal(Ok(0))
  assert store.close(ledger) == Ok(Nil)
}

/// A startup callback runs after its extension's schema commits, so a
/// startup failure cannot roll that schema back. The daemon only loads its
/// own registry, whose startups do not fail on demand, so E2E cannot reach
/// this: install must quarantine the failed extension and its dependents,
/// keep an earlier independent startup, and keep the committed schema.
pub fn a_failed_startup_quarantines_its_extension_and_dependents_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let started = process.new_subject()
  let early =
    extension.Extension(
      "early",
      "starts first",
      [],
      [
        extension.StartupPlugin(fn(_) {
          process.send(started, "early")
          Ok([])
        }),
      ],
      extension.storage_initialise(fn(scope) {
        let ledger = storage.ledger(scope)
        store.query(ledger, albedo_sqlite.exec(
          "CREATE TABLE early_schema(value)",
          on: _,
        ))
      }),
      tables: [],
      uses: [],
    )
  let broken =
    extension.Extension(
      "broken",
      "will not start",
      [],
      [
        extension.StartupPlugin(fn(_) { Error("manager refused to start") }),
      ],
      extension.storage_initialise(fn(scope) {
        let ledger = storage.ledger(scope)
        store.query(ledger, albedo_sqlite.exec(
          "CREATE TABLE broken_schema(value)",
          on: _,
        ))
      }),
      tables: [],
      uses: [],
    )
  let dependent =
    extension.Extension(
      "dependent",
      "needs the broken one",
      ["broken"],
      [
        extension.ToolPlugin(
          extension.ToolContribution(
            ..extension.empty_tool_contribution,
            tools: [answering("dependent")],
          ),
        ),
        extension.StartupPlugin(fn(_) {
          process.send(started, "dependent")
          Ok([])
        }),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let assert Ok(#(installed, quarantined)) =
    extension.install(
      [early, broken, dependent, healthy("working")],
      [],
      [],
      startup(ledger),
    )
  list.map(installed, fn(extension) { extension.name })
  |> should.equal(["early", "working"])
  let assert Ok(failed) =
    list.find(quarantined, fn(item) { item.name == "broken" })
  string.contains(failed.reason, "manager refused to start") |> should.be_true
  let assert Ok(cascaded) =
    list.find(quarantined, fn(item) { item.name == "dependent" })
  string.contains(cascaded.reason, "it requires broken") |> should.be_true
  // Startup callbacks run in registry order before dependency filtering, so
  // the dependent's startup has already run when it is quarantined. The host
  // does not roll it back; the callback owns what it started.
  process.receive(started, 100) |> should.equal(Ok("early"))
  process.receive(started, 100) |> should.equal(Ok("dependent"))
  store.query(ledger, fn(db) {
    store_fixture.one(
      db,
      "SELECT COUNT(*) FROM sqlite_master WHERE name IN ('early_schema','broken_schema')",
      [],
      decode.field(0, decode.int, decode.success),
      "missing",
    )
  })
  |> should.equal(Ok(2))
  assert store.close(ledger) == Ok(Nil)
}

/// An explicit reload that cannot prepare a selected extension must fail
/// without closing the composition already loaded, and the saved selection
/// must stay in place so the same reload succeeds once the extension can
/// prepare again. No built-in extension fails preparation on its second
/// attempt, so the daemon API cannot reach this with its own registry.
pub fn a_failed_reload_keeps_the_loaded_composition_for_retry_test() -> Nil {
  let closed = process.new_subject()
  let flaky =
    plugin_only(
      "flaky",
      extension.ManagedPlugin(fn(preparation) {
        let ledger = storage.ledger(preparation.storage)
        let refused =
          store.query(ledger, fn(db) {
            store_fixture.one(
              db,
              "SELECT COUNT(*) FROM reload_flag",
              [],
              decode.field(0, decode.int, decode.success),
              "missing",
            )
          })
        case refused {
          Ok(0) ->
            Ok(
              extension.Managed(
                ..extension.empty(),
                tools: [answering("flaky")],
                close: fn() { process.send(closed, "flaky") },
              ),
            )
          Ok(_) -> Error("flaky refused to prepare")
          Error(reason) -> Error(reason)
        }
      }),
    )
  let partner =
    plugin_only(
      "partner",
      extension.ManagedPlugin(fn(_) {
        Ok(
          extension.Managed(
            ..extension.empty(),
            tools: [answering("partner")],
            close: fn() { process.send(closed, "partner") },
          ),
        )
      }),
    )
  let with_schema =
    extension.Extension(
      ..flaky,
      initialise: extension.storage_initialise(fn(scope) {
        let ledger = storage.ledger(scope)
        store.query(ledger, albedo_sqlite.exec(
          "CREATE TABLE reload_flag(value)",
          on: _,
        ))
      }),
      tables: [],
      uses: [],
    )
  let #(host, session) = host([with_schema, partner, healthy("working")])
  tool_names(session) |> should.equal(["python", "working", "flaky", "partner"])
  let ledger = runtime.ledger(host)
  store.query(ledger, fn(db) {
    albedo_sqlite.exec("INSERT INTO reload_flag VALUES(1)", on: db)
  })
  |> should.equal(Ok(Nil))
  let assert Error(reason) =
    runtime.reload_desired(host, "broken-extension-test", "/tmp")
  string.contains(reason, "flaky") |> should.be_true
  // The failed attempt's own allocations close exactly once. The loaded
  // composition stays open and callable.
  process.receive(closed, 100) |> should.equal(Ok("partner"))
  process.receive(closed, 0) |> should.equal(Error(Nil))
  answer(host, session, "flaky") |> should.equal("answered")
  answer(host, session, "partner") |> should.equal("answered")
  store.query(ledger, fn(db) {
    albedo_sqlite.exec("DELETE FROM reload_flag", on: db)
  })
  |> should.equal(Ok(Nil))
  // The saved selection still names flaky, so the retry prepares it again.
  let assert Ok(Some(retried)) =
    runtime.reload_desired(host, "broken-extension-test", "/tmp")
  tool_names(retried) |> should.equal(["python", "working", "flaky", "partner"])
  answer(host, retried, "flaky") |> should.equal("answered")
  // The successful retry replaces the loaded composition and closes it,
  // newest first.
  process.receive(closed, 100) |> should.equal(Ok("partner"))
  process.receive(closed, 100) |> should.equal(Ok("flaky"))
  process.receive(closed, 0) |> should.equal(Error(Nil))
  runtime.stop(host)
}

/// A resource that monitors its preparer and runtime owner before it is
/// ready, and ends when either goes down until the runtime adopts it.
/// Composition tests need a controlled allocator because the production
/// registry cannot gate plugins.
type Owned {
  Owned(pid: process.Pid, adoptions: process.Subject(Adoption))
}

/// A request from `caller` to adopt the resource, answered on `reply`.
type Adoption {
  Adoption(caller: process.Pid, reply: process.Subject(Result(Nil, String)))
}

type OwnedEvent {
  OwnerDown
  Adopt(Adoption)
}

fn start_owned(preparer: process.Pid, runtime: process.Pid) -> Owned {
  let started = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let preparation = process.monitor(preparer)
      let host = process.monitor(runtime)
      let adoptions = process.new_subject()
      process.send(started, adoptions)
      owned_loop(adoptions, Some(preparation), host, runtime)
    })
  let assert Ok(adoptions) = process.receive(started, 10_000)
    as "resource start timeout"
  Owned(pid, adoptions)
}

fn owned_loop(
  adoptions: process.Subject(Adoption),
  preparation: Option(process.Monitor),
  host: process.Monitor,
  runtime: process.Pid,
) -> Nil {
  let events =
    process.new_selector()
    |> process.select_specific_monitor(host, fn(_) { OwnerDown })
    |> process.select_map(adoptions, Adopt)
  let events = case preparation {
    Some(monitor) ->
      process.select_specific_monitor(events, monitor, fn(_) { OwnerDown })
    None -> events
  }
  case process.selector_receive_forever(events) {
    OwnerDown -> Nil
    Adopt(Adoption(caller, reply)) if caller == runtime -> {
      option.map(preparation, process.demonitor_process)
      process.send(reply, Ok(Nil))
      owned_loop(adoptions, None, host, runtime)
    }
    Adopt(Adoption(_, reply)) -> {
      process.send(reply, Error("wrong runtime"))
      owned_loop(adoptions, preparation, host, runtime)
    }
  }
}

fn adopt_owned(resource: Owned) -> Result(Nil, String) {
  let monitor = process.monitor(resource.pid)
  let reply = process.new_subject()
  process.send(resource.adoptions, Adoption(process.self(), reply))
  let answer =
    process.new_selector()
    |> process.select(reply)
    |> process.select_specific_monitor(monitor, fn(_) {
      Error("resource ended")
    })
    |> process.selector_receive(10_000)
  process.demonitor_process(monitor)
  case answer {
    Ok(answer) -> answer
    Error(Nil) -> Error("adoption timeout")
  }
}

fn close_owned(resource: Owned) -> Nil {
  kill_preparer(resource.pid)
}

/// Whether the resource goes down within 10 s; a loaded host can take
/// seconds to deliver the monitor.
fn resource_down(resource: Owned) -> Bool {
  let monitor = process.monitor(resource.pid)
  let down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(10_000)
  process.demonitor_process(monitor)
  down == Ok(Nil)
}

/// Kills `pid` and waits up to 10 s for it to go down.
fn kill_preparer(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(10_000)
    as "resource close timeout"
  Nil
}

fn owned_plugin(
  allocated: process.Subject(Owned),
  adopted: process.Subject(String),
  name: String,
) -> extension.Plugin {
  extension.OwnedManagedPlugin(fn(preparation) {
    let owner = preparation.owner
    let resource =
      start_owned(extension.preparer(owner), extension.runtime_owner(owner))
    process.send(allocated, resource)
    Ok(
      Some(
        extension.owned(
          extension.Managed(..extension.empty(), tools: [answering(name)]),
          fn() {
            process.send(adopted, name)
            adopt_owned(resource)
          },
          fn() { close_owned(resource) },
        ),
      ),
    )
  })
}

pub fn a_later_owned_prepare_failure_terminates_the_first_resource_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let allocated = process.new_subject()
  let adopted = process.new_subject()
  let composed =
    composition.compose(
      base.contribution(),
      [
        extension.Extension(
          "bundle",
          "two owned plugins",
          [],
          [
            owned_plugin(allocated, adopted, "first"),
            extension.OwnedManagedPlugin(fn(_) { Error("refused") }),
          ],
          extension.no_initialise,
          tables: [],
          uses: [],
        ),
      ],
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
      Ok("/tmp"),
      selection.capability([], []),
      worktree.capability([], []),
    )
  let assert Ok(resource) = process.receive(allocated, 10_000)
  resource_down(resource) |> should.be_true
  composition.adopt(composed) |> should.equal(Ok(Nil))
  process.receive(adopted, 0) |> should.equal(Error(Nil))
  assert store.close(ledger) == Ok(Nil)
}

pub fn a_later_adoption_refusal_terminates_earlier_adopted_resources_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let allocated = process.new_subject()
  let adopted = process.new_subject()
  let composed =
    composition.compose(
      base.contribution(),
      [
        plugin_only("first", owned_plugin(allocated, adopted, "first")),
        plugin_only(
          "refuser",
          extension.ManagedPlugin(fn(_) {
            Ok(
              extension.Managed(..extension.empty(), adopt: fn() {
                process.send(adopted, "refuser")
                Error("refused")
              }),
            )
          }),
        ),
        plugin_only("last", owned_plugin(allocated, adopted, "last")),
      ],
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
      Ok("/tmp"),
      selection.capability([], []),
      worktree.capability([], []),
    )
  let assert Ok(first) = process.receive(allocated, 10_000)
  let assert Ok(last) = process.receive(allocated, 10_000)
  let assert Error(reason) = composition.adopt(composed)
  string.contains(reason, "refuser") |> should.be_true
  process.receive(adopted, 10_000) |> should.equal(Ok("first"))
  process.receive(adopted, 10_000) |> should.equal(Ok("refuser"))
  process.receive(adopted, 0) |> should.equal(Error(Nil))
  resource_down(first) |> should.be_true
  resource_down(last) |> should.be_true
  assert store.close(ledger) == Ok(Nil)
}

pub fn collision_and_dependency_rejections_never_adopt_resources_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let allocated = process.new_subject()
  let adopted = process.new_subject()
  let dependent =
    plugin_only("dependent", owned_plugin(allocated, adopted, "other"))
  let composed =
    composition.compose(
      base.contribution(),
      [
        healthy("claimed"),
        plugin_only("collision", owned_plugin(allocated, adopted, "claimed")),
        extension.Extension(..dependent, requires: ["missing"]),
      ],
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
      Ok("/tmp"),
      selection.capability([], []),
      worktree.capability([], []),
    )
  let assert Ok(collision) = process.receive(allocated, 10_000)
  // The dependent's requirement is absent, so it is never prepared.
  process.receive(allocated, 0) |> should.equal(Error(Nil))
  composition.adopt(composed) |> should.equal(Ok(Nil))
  process.receive(adopted, 0) |> should.equal(Error(Nil))
  resource_down(collision) |> should.be_true
  assert store.close(ledger) == Ok(Nil)
}

/// Killing preparation while its next plugin is blocked loses accumulated
/// values. The resource must end without a returned composition to close.
pub fn preparer_death_during_second_plugin_terminates_accumulated_resource_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let allocated = process.new_subject()
  let adopted = process.new_subject()
  let gated = process.new_subject()
  let runtime = process.self()
  let preparer =
    process.spawn_unlinked(fn() {
      let gate = process.new_subject()
      let _ =
        composition.compose(
          base.contribution(),
          [
            extension.Extension(
              "bundle",
              "gated second plugin",
              [],
              [
                owned_plugin(allocated, adopted, "first"),
                extension.OwnedManagedPlugin(fn(_) {
                  process.send(gated, Nil)
                  process.receive_forever(gate)
                  Ok(None)
                }),
              ],
              extension.no_initialise,
              tables: [],
              uses: [],
            ),
          ],
          extension.preparation_owner(runtime),
          ledger,
          "s",
          "/tmp",
          Ok("/tmp"),
          selection.capability([], []),
          worktree.capability([], []),
        )
      Nil
    })
  let assert Ok(resource) = process.receive(allocated, 10_000)
  process.receive(gated, 10_000) |> should.equal(Ok(Nil))
  kill_preparer(preparer)
  resource_down(resource) |> should.be_true
  process.receive(adopted, 0) |> should.equal(Error(Nil))
  assert store.close(ledger) == Ok(Nil)
}

pub fn malformed_client_commands_quarantine_the_owner_before_initialisation_test() -> Nil {
  let invalid =
    extension.Extension(
      "bad_form",
      "broken client command",
      [],
      [
        extension.ClientPlugin([
          client_api.Command(
            "/broken",
            client_api.Mutation,
            [client_api.choice_field("mode", True, [])],
            client_api.operation_defaults("broken", http.Post, "/broken", 200),
          ),
        ]),
      ],
      fn(_) { panic as "initializer must not run" },
      tables: [],
      uses: [],
    )
  let #(host, session) = host([invalid, healthy("working")])
  tool_names(session) |> should.equal(["python", "working"])
  let assert Ok(extension.Summary(quarantined: Some(reason), enabled: False, ..)) =
    summary(host, "bad_form")
  string.contains(
    reason,
    "command /broken: field mode: a choice field needs choices",
  )
  |> should.be_true
  runtime.stop(host)
}

fn client_binding(name: String) -> extension.Plugin {
  extension.ClientPlugin([
    client_api.Command(
      name,
      client_api.Read,
      [],
      client_api.operation_defaults("read", http.Get, "/resource", 200),
    ),
  ])
}

pub fn client_bindings_require_their_owners_prepared_commands_test() -> Nil {
  let closed = process.new_subject()
  let peer = healthy("peer")
  let peer =
    extension.Extension(..peer, plugins: [
      extension.CommandPlugin([command.resource("/shared", "peer command")]),
      ..peer.plugins
    ])
  let broken =
    extension.Extension(
      "broken",
      "missing its own command",
      [],
      [
        client_binding("/shared"),
        extension.ManagedPlugin(fn(_) {
          Ok(
            extension.Managed(
              ..extension.empty(),
              tools: [answering("broken")],
              close: fn() { process.send(closed, Nil) },
            ),
          )
        }),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let dynamic =
    extension.Extension(
      "dynamic",
      "prepared command",
      [],
      [
        client_binding("/prepared"),
        extension.ManagedPlugin(fn(_) {
          Ok(
            extension.Managed(..extension.empty(), commands: [
              command.resource("/prepared", "prepared command"),
            ]),
          )
        }),
      ],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  let #(host, session) = host([peer, broken, dynamic])
  tool_names(session) |> should.equal(["python", "peer"])
  runtime.warnings(session)
  |> list.any(fn(warning) {
    string.contains(warning, "broken") && string.contains(warning, "/shared")
  })
  |> should.be_true
  composition.client_commands(session.composition)
  |> list.map(fn(entry) { #(entry.0, entry.1.slash_name) })
  |> should.equal([
    #("python", "/kernel"),
    #("python", "/kernel"),
    #("dynamic", "/prepared"),
  ])
  process.receive(closed, 10_000) |> should.equal(Ok(Nil))
  runtime.stop(host)
}

/// Plugins a startup returns carry what it started to the rest of the
/// extension, so install must splice them in and check them as declared
/// ones. The registry's own startups never return a clashing tool, so E2E
/// cannot reach that refusal.
pub fn startup_plugins_join_their_extension_or_quarantine_it_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let started = fn(name, plugins) {
    extension.Extension(
      name,
      "returns plugins",
      [],
      [extension.StartupPlugin(fn(_) { Ok(plugins) })],
      extension.no_initialise,
      tables: [],
      uses: [],
    )
  }
  let assert Ok(#(installed, quarantined)) =
    extension.install(
      [
        started("joined", [
          extension.StartedTool(
            extension.ToolContribution(
              ..extension.empty_tool_contribution,
              tools: [answering("from_startup")],
            ),
          ),
        ]),
        healthy("taken"),
        started("clashing", [
          extension.StartedTool(
            extension.ToolContribution(
              ..extension.empty_tool_contribution,
              tools: [answering("taken")],
            ),
          ),
        ]),
      ],
      ["taken", "clashing"],
      [],
      startup(ledger),
    )
  list.map(installed, fn(extension) { extension.name })
  |> should.equal(["joined", "taken"])
  let assert Ok(joined) = extension.named(installed, "joined")
  extension.declared(joined)
  |> list.flat_map(fn(value) { value.tools })
  |> list.map(fn(tool) { tool.definition.name })
  |> should.equal(["from_startup"])
  list.map(quarantined, fn(item) { item.name })
  |> should.equal(["clashing"])
  assert store.close(ledger) == Ok(Nil)
}

/// A startup context whose notifications go nowhere.
fn startup(ledger: store.Store) -> extension.Startup {
  extension.Startup(
    inbox.extension_inbox(),
    fn(_, _, _) { Nil },
    selection.capability([], []),
    peers.empty(),
    extension.unscoped(ledger),
    sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
    editor_mcp.no_servers(),
  )
}

/// One generated extension: whether its preparation fails, whether it owns
/// the shared tool `t`, and the names it requires.
type Spec {
  Spec(name: String, fails: Bool, owns: Bool, requires: List(String))
}

/// An extension built from `spec` that reports each preparation on `prepared`.
fn specified(
  spec: Spec,
  prepared: process.Subject(String),
) -> extension.Extension {
  extension.Extension(
    ..plugin_only(
      spec.name,
      extension.ManagedPlugin(fn(_) {
        process.send(prepared, spec.name)
        case spec.fails, spec.owns {
          True, _ -> Error("refused")
          False, True ->
            Ok(extension.Managed(..extension.empty(), tools: [answering("t")]))
          False, False -> Ok(extension.empty())
        }
      }),
    ),
    requires: spec.requires,
  )
}

/// The composition contract for extensions listed after their requirements:
/// one whose requirement is not active is neither prepared nor claims a name;
/// otherwise it is prepared, and kept unless it fails or its tool is taken.
fn expected(specs: List(Spec)) -> #(List(String), List(String), List(String)) {
  let #(active, prepared, tools) =
    list.fold(specs, #([], [], []), fn(state, spec) {
      let #(active, prepared, tools) = state
      case list.all(spec.requires, list.contains(active, _)) {
        False -> state
        True -> {
          let prepared = [spec.name, ..prepared]
          case spec.fails || spec.owns && list.contains(tools, "t") {
            True -> #(active, prepared, tools)
            False -> #([spec.name, ..active], prepared, case spec.owns {
              True -> ["t", ..tools]
              False -> tools
            })
          }
        }
      }
    })
  #(list.reverse(active), list.reverse(prepared), tools)
}

fn drain(subject: process.Subject(String), seen: List(String)) -> List(String) {
  case process.receive(subject, 0) {
    Ok(name) -> drain(subject, [name, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

fn composed(
  specs: List(Spec),
  ledger: store.Store,
) -> #(List(String), List(String), List(String)) {
  let prepared = process.new_subject()
  let composed =
    composition.compose(
      base.contribution(),
      list.map(specs, specified(_, prepared)),
      extension.preparation_owner(process.self()),
      ledger,
      "s",
      "/tmp",
      Ok("/tmp"),
      selection.capability([], []),
      worktree.capability([], []),
    )
  let active =
    list.map(composition.extensions(composed), fn(item) { item.name })
  let tools =
    composition.tools(composed)
    |> list.map(fn(tool) { tool.definition.name })
    |> list.filter(fn(name) { name == "t" })
  composition.close(composed)
  #(active, drain(prepared, []), tools)
}

/// Every subset of `items`.
fn subsets(items: List(a)) -> List(List(a)) {
  case items {
    [] -> [[]]
    [first, ..rest] ->
      list.flat_map(subsets(rest), fn(subset) { [subset, [first, ..subset]] })
  }
}

/// Every spec for `name` whose requirements come from `pool`.
fn variants(name: String, pool: List(String)) -> List(Spec) {
  use requires <- list.flat_map(subsets(pool))
  use fails <- list.flat_map([False, True])
  use owns <- list.map([False, True])
  Spec(name, fails, owns, requires)
}

/// Exhaustive over three extensions that share one tool name, fail or not,
/// and require any earlier extension or an absent one: the composition keeps
/// exactly the model's extensions, prepares exactly the model's, and a
/// dependent that is dropped never takes a name from a later extension.
pub fn composition_matches_the_dependency_model_for_every_small_selection_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let selections = {
    use first <- list.flat_map(variants("e0", ["absent"]))
    use second <- list.flat_map(variants("e1", ["e0"]))
    use third <- list.map(variants("e2", ["e0", "e1"]))
    [first, second, third]
  }
  list.each(selections, fn(specs) {
    #(specs, composed(specs, ledger)) |> should.equal(#(specs, expected(specs)))
  })
  assert store.close(ledger) == Ok(Nil)
}

/// A requirement listed after its dependent is composed first, so its
/// failure also stops the dependent before it claims a name.
pub fn a_dependent_of_a_failed_requirement_claims_no_name_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let dependent = Spec("a", False, True, ["x"])
  let rival = Spec("b", False, True, [])
  let failed = Spec("x", True, False, [])
  composed([failed, dependent, rival], ledger)
  |> should.equal(#(["b"], ["x", "b"], ["t"]))
  composed([dependent, rival, failed], ledger)
  |> should.equal(#(["b"], ["b", "x"], ["t"]))
  assert store.close(ledger) == Ok(Nil)
}

pub fn spare_preloads_static_modules_without_preparing_editor_servers_test() -> Nil {
  let installed = [
    artifacts.extension(),
    schedule.extension(),
    webhooks.extension(),
    mcp.editor_extension(),
  ]
  let defaults = list.map(installed, fn(item) { item.name })
  let modules =
    selection.preload_modules(base.contribution(), installed, defaults)
  assert list.contains(modules, "artifacts")
  assert list.contains(modules, "webhooks")
  assert list.contains(modules, "mcp")
  let assert [part] = extension.declared(schedule.extension())
  assert list.any(part.commands, fn(command) { command.name == "/schedule" })
}

pub fn lifecycle_hooks_preserve_inner_call_filter_test() -> Nil {
  let probe =
    plugin_only(
      "probe",
      extension.HookPlugin(fn(_, _) { hook.proceed }, fn() {
        Some(["probe.run"])
      }),
    )
  let #(runtime, session) =
    host([checklist.extension(), albedo_ext_honcho.extension(), probe])
  let active = composition.extensions(session.composition)
  assert list.any(active, fn(owner) { owner.name == "honcho" })
  assert list.any(active, fn(owner) { owner.name == "checklist" })
  assert composition.inner_hook_calls(session.composition)
    == Some(["probe.run"])
  runtime.stop(runtime)
}
