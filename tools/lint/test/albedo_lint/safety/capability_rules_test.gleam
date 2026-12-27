//// Parses fixture extensions to check the capability rule: a capability
//// field read from a host context needs the `uses` of every extension that
//// may run it, a declared capability must be read, and only `[]` or a
//// capability constant may name them.

import albedo_lint/capabilities
import albedo_lint/capability_table
import albedo_lint/index
import albedo_lint/layout
import albedo_lint/rules/safety/extension_capability
import argv
import glance
import gleam/bit_array
import gleam/int
import gleam/io
import gleam/list
import gleam/order
import gleam/string
import glinter/rule
import simplifile

const host = "import albedo_sdk/host\n"

const sdk = "import albedo_sdk/extension\n"

const declare = "import albedo_sdk/capability\n"

const prepare =
  "fn prepare(preparation: extension.Preparation) { preparation.editor_overlay() }\n"

/// A function `function` that builds the extension `name` with `plugins`
/// and the `uses` argument `uses`.
fn build(
  function: String,
  name: String,
  plugins: String,
  uses: String,
) -> String {
  "pub fn "
  <> function
  <> "() { extension.Extension(\""
  <> name
  <> "\", \"\", [], ["
  <> plugins
  <> "], extension.no_initialise, tables: [], "
  <> uses
  <> ") }\n"
}

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  // The index reads a workspace package's sources once it has a manifest.
  write(root, "packages/albedo_lcm/gleam.toml", "name = \"albedo_lcm\"\n")

  // The rule reads its table from the real SDK, so the lint and the host
  // gate cannot drift apart. Every capability carries at least one field or
  // function, and every entry names a capability.
  let real = project_sources()
  let assert Ok(table) = capability_table.load(real)
  check_table_fields(table)
  check_nested_reads(table)
  check_table_callbacks(real, table)
  install_sdk_fixtures(root, real, table)
  check_sdk_reads(root)
  check_declarations(root)
  check_shared_plugins(root)
  check_declaration_bindings(root)
  check_callback_contexts(root)
}

fn check_nested_reads(table: capability_table.Table) -> Nil {
  let reads = fn(source) {
    let assert Ok(module) = glance.module(host <> source)
    capabilities.reads(module, table) |> list.map(fn(read) { read.field })
  }
  let assertion =
    "
    pub fn go(context: host.Context, result, explain) {
      let assert Ok(context) = result as explain(context.control)
      context
    }
  "
  let bits =
    "
    pub fn go(context: host.Context, value, width) {
      <<value(context.inbox):size(width(context.control))>>
    }
  "
  let assert ["control"] = reads(assertion)
  let assert ["inbox", "control"] = reads(bits)
  Nil
}

fn check_table_fields(table: capability_table.Table) -> Nil {
  let entries =
    list.flatten([table.fields, table.functions, table.session_functions])
  let assert True =
    list.all(entries, fn(entry) { list.contains(table.names, entry.2) })
  let assert True =
    list.all(table.names, fn(name) {
      list.any(entries, fn(entry) { entry.2 == name })
    })
  let assert True =
    list.contains(table.functions, #(
      "albedo_sdk/history",
      "sessions",
      "Sessions",
    ))

  // The host binds no session to the handle of a context without one.
  let assert True = list.contains(table.sessionless, "extension.Daemon")
  let assert False = list.contains(table.sessionless, "host.Context")

  // The fields `session_functions` names on records the host builds, and
  // the context fields that hold those records.
  let assert True =
    list.contains(table.held, #("input.Inbox", "waiting", "Correspondence"))
  let assert True =
    list.contains(table.held, #("mail.Letters", "open_json", "Correspondence"))
  let assert True =
    list.contains(table.context_holders, #(
      "extension.Daemon",
      "inbox",
      "input.Inbox",
    ))
  let assert True =
    list.contains(table.context_holders, #(
      "host.Context",
      "letters",
      "mail.Letters",
    ))
  // A listed SDK function is not a field.
  let assert False =
    list.any(table.held, fn(entry) { entry.1 == "statuses_in" })

  // Every context `fields` names resolves to the type that defines it, and
  // the storage handle and every record that carries one are contexts too,
  // capability fields or not, inside the SDK or in a module its arguments
  // name.
  let contexts = list.map(table.contexts, fn(entry) { entry.2 })
  let assert True =
    list.all(table.fields, fn(entry) { list.contains(contexts, entry.0) })
  let assert True =
    list.all(
      [
        "storage.Storage", "hook.Context", "command.Invocation",
        "compaction.Context",
      ],
      list.contains(contexts, _),
    )
  // `command.Context` carries no handle, so it is not one.
  let assert False = list.contains(contexts, "command.Context")
  Nil
}

fn check_table_callbacks(
  real: List(#(String, String)),
  table: capability_table.Table,
) -> Nil {
  // The SDK's constructors and functions say where the host calls extension
  // code with a context. Each argument whose type passes a context to a
  // function is a callback or a route list the rule follows, so a new plugin
  // variant cannot escape it.
  let assert [] = capability_table.uncovered(real, table)
  let assert True =
    list.all(
      [
        #("albedo_sdk/extension", "StartupPlugin", "extension.Startup"),
        #("albedo_sdk/extension", "OwnedManagedPlugin", "extension.Preparation"),
        #(
          "albedo_sdk/extension",
          "StartedOwnedManaged",
          "extension.Preparation",
        ),
        #("albedo_sdk/extension", "Service", "extension.Daemon"),
        #("albedo_sdk/service", "json", "extension.Daemon"),
        #("albedo_sdk/service", "routes", "extension.Daemon"),
        #("albedo_sdk/http_api", "Route", "extension.Daemon"),
        #("albedo_sdk/extension", "Extension", "extension.Setup"),
        #("albedo_sdk/transfer", "Adapter", "transfer.BindingsContext"),
        #("albedo_sdk/extension", "HookPlugin", "hook.Context"),
        // An optional callback: `Managed.hook`.
        #("albedo_sdk/extension", "Managed", "hook.Context"),
        #("albedo_sdk/extension", "ManagedPlugin", "extension.Preparation"),
        // A generic constructor, bound where `CommandPlugin` instantiates it.
        #("albedo_sdk/command", "Command", "command.Invocation"),
        #("albedo_sdk/compaction", "Strategy", "compaction.Context"),
      ],
      fn(expected) {
        list.any(table.callbacks, fn(entry) {
          #(entry.0, entry.1, entry.4) == expected
        })
      },
    )
  // A shape the rule cannot follow is uncovered: a context in a callback's
  // second parameter, directly or through a generic type an argument
  // instantiates.
  let shapes =
    string.join(
      [
        "import albedo_sdk/command",
        "import albedo_sdk/hook",
        "pub type Late(c) { Late(run: fn(Int, c) -> Nil) }",
        "pub type Shape {",
        "  HookSecond(ask: fn(Int, hook.Context) -> Nil)",
        "  LateCommand(late: List(Late(command.Invocation)))",
        "  Plain(late: Late(Int))",
        "}",
        "",
      ],
      "\n",
    )
  let shaped = [
    #("packages/albedo_sdk/src/albedo_sdk/zz_shapes.gleam", shapes),
    ..real
  ]
  let assert Ok(shaped_table) = capability_table.load(shaped)
  let assert [
    #("albedo_sdk/zz_shapes", "HookSecond", 0),
    #("albedo_sdk/zz_shapes", "Late", 0),
  ] =
    capability_table.uncovered(shaped, shaped_table)
    |> list.sort(fn(a, b) { string.compare(a.1, b.1) })
  let assert True =
    list.all(["ToolContribution", "Managed"], fn(name) {
      list.any(table.route_lists, fn(entry) {
        entry.0 == "albedo_sdk/extension"
        && entry.1 == name
        && entry.4 == "host.Context"
      })
    })
  let assert True =
    list.contains(table.routes, #("albedo_sdk/host", "Route", "host.Context"))
  Nil
}

fn install_sdk_fixtures(
  root: String,
  real: List(#(String, String)),
  table: capability_table.Table,
) -> Nil {
  // The fixtures import the real SDK, in the packages it lives in.
  list.each(table.sources, fn(path) {
    let assert Ok(text) = list.key_find(real, path)
    write(root, path, text)
    case layout.package_of(path) {
      Ok(#(directory, name)) ->
        write(root, directory <> "/gleam.toml", "name = \"" <> name <> "\"\n")
      Error(Nil) -> Nil
    }
  })
  let assert True = {
    use indexed <- index.scoped(root)
    index.capabilities(indexed) == table
  }

  Nil
}

fn check_sdk_reads(root: String) -> Nil {
  // An SDK function that grants a capability to a caller holding only a
  // store, under any alias, called, captured, or passed as a value.
  check(
    root,
    "alpha/sessions.gleam",
    "import albedo_sdk/history as conversation\npub fn go(db) { conversation.sessions(db, \"\") }",
    1,
  )
  check(
    root,
    "alpha/sessions.gleam",
    sdk
      <> declare
      <> "import albedo_sdk/history as conversation\npub const uses = [capability.Sessions]\npub fn go(db) { conversation.sessions(db, \"\") }\n"
      <> build("alpha", "alpha", "", "uses:"),
    0,
  )
  check(
    root,
    "alpha/sessions.gleam",
    "import albedo_sdk/family\npub fn go(db, ids) { list.map(ids, family.children(db, _)) }",
    1,
  )
  check(
    root,
    "alpha/sessions.gleam",
    "import albedo_sdk/family\npub fn go(db, id) { family.role(db, id) }",
    0,
  )
  // An extension package is held to its declaration as an extension in
  // albedo's `src/` is.
  write(root, "extensions/alpha/gleam.toml", "name = \"albedo_ext_alpha\"\n")
  let extension_dir = "extensions/alpha/src/albedo_ext_alpha/"
  check_at(
    root,
    extension_dir <> "sessions.gleam",
    "import albedo_sdk/history as conversation\npub fn go(db) { conversation.sessions(db, \"\") }",
    1,
  )
  check_at(
    root,
    extension_dir <> "sessions.gleam",
    sdk
      <> declare
      <> "import albedo_sdk/history as conversation\npub const uses = [capability.Sessions]\npub fn go(db) { conversation.sessions(db, \"\") }\n"
      <> build("alpha", "alpha", "", "uses:"),
    0,
  )
  let assert Ok(_) = simplifile.delete(root <> "/extensions/alpha/gleam.toml")
  // A lookup that answers another session's ID is a Sessions read too,
  // outside sdk/ as well.
  check(
    root,
    "alpha/sessions.gleam",
    "import albedo_sdk/family\npub fn go(db, id) { family.resolve(db, id, \"scout\") }",
    1,
  )
  check(
    root,
    "alpha/sessions.gleam",
    "import albedo/workspace/worktree\npub fn go(db) { worktree.list(db, [], \"\", None, True) }",
    1,
  )

  // A history read may read the session its handle is bound to, which the
  // lint cannot tell from a variable, so it needs no declaration; through
  // the handle of a context with no session it reads another session.
  check(
    root,
    "alpha/history.gleam",
    host
      <> "import albedo_sdk/history\npub fn go(context: host.Context, id) { history.get(context.storage, id) }",
    0,
  )
  check(
    root,
    "alpha/history.gleam",
    sdk
      <> "import albedo_sdk/history\npub fn go(daemon: extension.Daemon, id) { history.get(daemon.storage, id) }",
    1,
  )
  // A history read still uses a History declaration.
  check(
    root,
    "alpha/history.gleam",
    sdk
      <> declare
      <> "import albedo_sdk/tool\npub const uses = [capability.History]\npub fn go(db, id) { tool.transcript_read(db, id, 0, None, 0, 10) }\n"
      <> build("alpha", "alpha", "", "uses:"),
    0,
  )
  // Searching every session needs Sessions and History.
  check(
    root,
    "alpha/history.gleam",
    sdk
      <> declare
      <> "import albedo_sdk/search\npub const uses = [capability.Sessions]\npub fn go(db) { search.fold(db, search.Beyond(\"\", \"\"), \"x\", 0, fn(_, _) { True }, fn(a, _) { a }) }\n"
      <> build("alpha", "alpha", "", "uses:"),
    1,
  )

  // A field of a record the host builds that `session_functions` lists,
  // such as the inbox's `waiting`, reads like a session function: through
  // the handle of a context with no session it needs Correspondence, read
  // through the context, through a variable bound to the context's field,
  // or through an annotated parameter.
  let inbox_uses = fn(uses, body) {
    sdk
    <> declare
    <> "import albedo_sdk/input\nimport albedo_sdk/mail\nimport albedo_sdk/command\n"
    <> host
    <> "pub const uses = ["
    <> uses
    <> "]\n"
    <> body
    <> "\n"
    <> build("alpha", "alpha", "", "uses:")
  }
  let unbound_wait =
    "pub fn go(daemon: extension.Daemon, id) { daemon.inbox.waiting(daemon.storage, id, []) }"
  check(
    root,
    "alpha/letters.gleam",
    inbox_uses("capability.Inbox", unbound_wait),
    1,
  )
  check(
    root,
    "alpha/letters.gleam",
    inbox_uses("capability.Correspondence, capability.Inbox", unbound_wait),
    0,
  )
  check(
    root,
    "alpha/letters.gleam",
    inbox_uses(
      "capability.Inbox",
      "pub fn go(daemon: extension.Daemon, id) { let inbox = daemon.inbox\n inbox.withdraw(daemon.storage, id, \"k\") }",
    ),
    1,
  )
  check(
    root,
    "alpha/letters.gleam",
    inbox_uses(
      "",
      "pub fn go(inbox: input.Inbox, daemon: extension.Daemon, id) { inbox.withdraw(daemon.storage, id, \"k\") }",
    ),
    1,
  )
  // Through a handle bound to the calling session it needs nothing more.
  check(
    root,
    "alpha/letters.gleam",
    inbox_uses(
      "capability.Inbox",
      "pub fn go(context: host.Context) { context.inbox.waiting(context.storage, context.session, []) }",
    ),
    0,
  )
  // A field passed as a value uses a Correspondence declaration, which is
  // otherwise unread.
  let passed = "pub fn go(letters: mail.Letters) { letters.open_json }"
  check(
    root,
    "alpha/letters.gleam",
    inbox_uses("capability.Correspondence", passed),
    0,
  )
  check(
    root,
    "alpha/letters.gleam",
    inbox_uses("capability.Correspondence", "pub fn go() { Nil }"),
    1,
  )
  // A queue operation run through `Daemon.session_state` serves a session
  // the service's handle is not bound to; through the calling session's
  // context it does not.
  let drop =
    "pub fn go(daemon: extension.Daemon, id) { daemon.session_state(id).state(command.QueueDrop([])) }"
  check(
    root,
    "alpha/letters.gleam",
    inbox_uses("capability.SessionState", drop),
    1,
  )
  check(
    root,
    "alpha/letters.gleam",
    inbox_uses("capability.Correspondence, capability.SessionState", drop),
    0,
  )
  check(
    root,
    "alpha/letters.gleam",
    inbox_uses(
      "capability.SessionState",
      "pub fn go(context: host.Context) { context.session_state.state(command.QueueDrop([])) }",
    ),
    0,
  )
  // An operation reaches the call bound with `let`, piped, or through a
  // helper in the same module; each needs the declaration, and declaring
  // it settles each.
  let indirect = [
    #(
      "capability.Correspondence",
      "pub fn go(daemon: extension.Daemon, id) { let op = command.QueueDrop([])\n daemon.session_state(id).state(op) }",
    ),
    #(
      "capability.Correspondence",
      "pub fn go(daemon: extension.Daemon, id) { command.QueueDrop([]) |> daemon.session_state(id).state }",
    ),
    #(
      "capability.Correspondence",
      "fn run(daemon: extension.Daemon, id, op: command.StateOp) { daemon.session_state(id).state(op) }\npub fn go(daemon: extension.Daemon, id) { run(daemon, id, command.QueueDrop([])) }",
    ),
    #(
      "capability.History",
      "pub fn go(daemon: extension.Daemon, id) { let op = command.KernelRead\n daemon.session_state(id).state(op) }",
    ),
    // The session's state bound with `let` first.
    #(
      "capability.History",
      "pub fn go(daemon: extension.Daemon, id) { let state = daemon.session_state(id)\n state.state(command.KernelRead) }",
    ),
    // An operation kept in a module constant.
    #(
      "capability.History",
      "const op = command.ContextSummary\npub fn go(daemon: extension.Daemon, id) { daemon.session_state(id).state(op) }",
    ),
    // A constant run through a state bound with `let`.
    #(
      "capability.Correspondence",
      "const op = command.QueueDrop([])\npub fn go(daemon: extension.Daemon, id) { let state = daemon.session_state(id)\n state.state(op) }",
    ),
  ]
  list.each(indirect, fn(entry) {
    let #(needed, body) = entry
    check(
      root,
      "alpha/letters.gleam",
      inbox_uses("capability.SessionState", body),
      1,
    )
    check(
      root,
      "alpha/letters.gleam",
      inbox_uses(needed <> ", capability.SessionState", body),
      0,
    )
  })

  // A local tuple of a name and a three-argument function is not a host
  // route; one in a route list, or returned as routes, is.
  check(
    root,
    "alpha/local.gleam",
    "pub fn go() { #(\"local\", fn(config, a, b) { config.inbox }) }",
    0,
  )
  check(
    root,
    "alpha/local.gleam",
    host
      <> "pub fn routes() -> List(host.Route) { [#(\"alpha\", fn(context, method, args) { context.inbox })] }",
    1,
  )
  check(
    root,
    "alpha/local.gleam",
    sdk
      <> "pub fn go() { extension.Managed(..extension.empty(), routes: [#(\"alpha\", fn(context, method, args) { context.control })]) }",
    1,
  )
}

fn check_declarations(root: String) -> Nil {
  // A constructor passes `[]` or a capability constant of its directory. A
  // constant no extension passes declares nothing.
  let reads_inbox =
    sdk <> "pub fn post(daemon: extension.Daemon) { daemon.inbox }"
  check_with(
    root,
    [
      #("src/albedo_ext_alpha/service.gleam", reads_inbox),
    ],
    "src/albedo_ext_alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const uses = [capability.Inbox]\npub fn build() { extension.Extension(\"alpha\", \"\", [], [], extension.no_initialise, tables: [], uses: []) }",
    1,
  )
  check_with(
    root,
    [
      #("src/albedo_ext_alpha/service.gleam", reads_inbox),
    ],
    "src/albedo_ext_alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const uses = [capability.Inbox]\npub fn build() { #(extension.Extension(\"alpha\", \"\", [], [], extension.no_initialise, tables: [], uses:), extension.Extension(\"beta\", \"\", [], [], extension.no_initialise, tables: [], uses: uses)) }",
    0,
  )
  check_with(
    root,
    [
      #(
        "src/albedo_ext_alpha/declared.gleam",
        declare <> "pub const uses = [capability.Inbox]",
      ),
      #("src/albedo_ext_alpha/service.gleam", reads_inbox),
    ],
    "src/albedo_ext_alpha/extension.gleam",
    sdk
      <> "import albedo_ext_alpha/declared\npub fn build() { extension.Extension(\"alpha\", \"\", [], [], extension.no_initialise, tables: [], uses: declared.uses) }",
    0,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn build(other) { extension.Extension(\"alpha\", \"\", [], [], extension.no_initialise, tables: [], uses: other) }",
    1,
  )

  // A route reads a capability field of its annotated context.
  check(
    root,
    "alpha/route.gleam",
    host
      <> "pub fn route(context: host.Context, method, args) { context.control }",
    1,
  )
  check(
    root,
    "alpha/route.gleam",
    host
      <> sdk
      <> declare
      <> "pub const uses = [capability.SessionControl]\npub fn route(context: host.Context, method, args) { context.control }\n"
      <> build("alpha", "alpha", "", "uses:"),
    0,
  )
  // Plain data needs no declaration.
  check(
    root,
    "alpha/route.gleam",
    host
      <> "pub fn route(context: host.Context, method, args) { #(context.session, context.workspace, context.storage) }",
    0,
  )
  // A read in a module that builds no extension may run under any
  // extension of the directory, so every one of them declares it.
  check_with(
    root,
    [
      #(
        "src/albedo_ext_alpha/extension.gleam",
        sdk
          <> declare
          <> "pub const uses = [capability.Inbox]\n"
          <> build("alpha", "alpha", "", "uses:"),
      ),
    ],
    "src/albedo_ext_alpha/service.gleam",
    sdk <> "pub fn post(daemon: extension.Daemon) { daemon.inbox }",
    0,
  )
  check_with(
    root,
    [
      #(
        "src/albedo_ext_alpha/extension.gleam",
        sdk
          <> declare
          <> "pub const uses = [capability.Inbox]\n"
          <> build("alpha", "alpha", "", "uses:")
          <> build("beta", "beta", "", "uses: []"),
      ),
    ],
    "src/albedo_ext_alpha/service.gleam",
    sdk <> "pub fn post(daemon: extension.Daemon) { daemon.inbox }",
    1,
  )
  // A declared capability the extension never reads, a name that is none,
  // and a constant no extension passes.
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const uses = [capability.Inbox]\n"
      <> build("alpha", "alpha", "", "uses:"),
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const uses = [capability.Everything]\n"
      <> build("alpha", "alpha", "", "uses:"),
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    declare <> "pub const uses = [capability.Inbox]",
    1,
  )
}

fn check_shared_plugins(root: String) -> Nil {
  // Extensions built in one module each declare their own `uses`. A
  // function only one constructor reaches, called or passed as a value,
  // runs only under that extension.
  let startup = "fn post(startup: extension.Startup) { startup.inbox }\n"
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const uses = [capability.Inbox]\npub const editor_uses = [capability.EditorOverlay]\n"
      <> build("alpha", "alpha", "extension.StartupPlugin(post)", "uses:")
      <> build(
      "beta",
      "beta",
      "extension.OwnedManagedPlugin(prepare)",
      "uses: editor_uses",
    )
      <> startup
      <> prepare,
    0,
  )
  // The directory's top module hands each constructor to the registry, so
  // calling them there runs neither under the other extension.
  check_with(
    root,
    [
      #(
        "src/albedo_ext_alpha.gleam",
        sdk
          <> "import albedo_ext_alpha/extension as alpha\npub fn alpha() -> extension.Extension { alpha.alpha() }\npub fn beta() -> extension.Extension { alpha.beta() }\n",
      ),
    ],
    "src/albedo_ext_alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const uses = [capability.Inbox]\npub const editor_uses = [capability.EditorOverlay]\n"
      <> build("alpha", "alpha", "extension.StartupPlugin(post)", "uses:")
      <> build(
      "beta",
      "beta",
      "extension.OwnedManagedPlugin(prepare)",
      "uses: editor_uses",
    )
      <> startup
      <> prepare,
    0,
  )
  // A read attributed to an extension that does not declare it.
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const editor_uses = [capability.EditorOverlay]\n"
      <> build("alpha", "alpha", "extension.StartupPlugin(post)", "uses: []")
      <> build(
      "beta",
      "beta",
      "extension.OwnedManagedPlugin(prepare)",
      "uses: editor_uses",
    )
      <> startup
      <> prepare,
    1,
  )
  // A function both constructors reach is shared, so both declare its
  // capability.
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const uses = [capability.Inbox]\n"
      <> build("alpha", "alpha", "extension.StartupPlugin(post)", "uses:")
      <> build("beta", "beta", "extension.StartupPlugin(post)", "uses: []")
      <> startup,
    1,
  )
  // An extension declares a capability only the other one reads.
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const uses = [capability.Inbox, capability.EditorOverlay]\npub const editor_uses = [capability.EditorOverlay]\n"
      <> build("alpha", "alpha", "extension.StartupPlugin(post)", "uses:")
      <> build(
      "beta",
      "beta",
      "extension.OwnedManagedPlugin(prepare)",
      "uses: editor_uses",
    )
      <> startup
      <> prepare,
    1,
  )
  // A public function another module of the directory references may run
  // under any of its extensions.
  let public =
    sdk
    <> declare
    <> "pub const uses = [capability.Inbox]\n"
    <> build("alpha", "alpha", "extension.StartupPlugin(post)", "uses:")
    <> build("beta", "beta", "", "uses: []")
    <> "pub "
    <> startup
  check(root, "alpha/extension.gleam", public, 0)
  check_with(
    root,
    [
      #(
        "src/albedo_ext_alpha/other.gleam",
        "import albedo_ext_alpha/extension as alpha\npub fn go() { alpha.post }",
      ),
    ],
    "src/albedo_ext_alpha/extension.gleam",
    public,
    1,
  )
  // Plugins moved from one Extension value to another run under the
  // other's `uses`, so a directory that moves them shares every read.
  let moved =
    sdk
    <> declare
    <> "pub const editor_uses = [capability.EditorOverlay]\n"
    <> build(
      "alpha",
      "alpha",
      "extension.OwnedManagedPlugin(prepare)",
      "uses: editor_uses",
    )
    <> build("beta", "beta", "", "uses: []")
    <> prepare
  check(
    root,
    "alpha/extension.gleam",
    moved
      <> "pub fn gamma() { extension.Extension(..beta(), plugins: alpha().plugins) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    moved
      <> "pub fn gamma() { let extension.Extension(plugins:, ..) = alpha() extension.Extension(..beta(), plugins:) }",
    1,
  )
  // Adding plugins to the directory's only extension keeps its reads its own.
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const uses = [capability.Inbox]\n"
      <> build("bundle", "alpha", "extension.StartupPlugin(post)", "uses:")
      <> "pub fn extension() { let bundled = bundle() extension.Extension(..bundled, plugins: [extension.StartupPlugin(post), ..bundled.plugins]) }\n"
      <> startup,
    0,
  )
  // The registry installs extensions as built: the update and the
  // `.plugins` read are each a move.
  check_at_errors(
    root,
    "src/albedo/assembly/composition/extensions.gleam",
    sdk
      <> "import albedo_ext_alpha/extension as alpha\npub fn installed() { [extension.Extension(..alpha.beta(), plugins: alpha.alpha().plugins)] }",
    [
      #(
        "the extension registry moves plugins between extension values",
        "extension.Extension(..alpha.beta(), plugins: alpha.alpha().plugins)",
      ),
      #(
        "the extension registry moves plugins between extension values",
        "alpha.alpha().plugins",
      ),
    ],
  )

  // Code another extension directory reaches runs under that extension's
  // `uses`, so a read in it is a finding whatever this directory declares.
  let feature =
    sdk
    <> "pub fn prepare(preparation: extension.Preparation) { preparation.editor_overlay() }\n"
  let owner = #(
    "src/albedo_ext_alpha/extension.gleam",
    sdk
      <> declare
      <> "import albedo_ext_alpha/catalogue\npub const uses = [capability.EditorOverlay]\n"
      <> build(
      "alpha",
      "alpha",
      "extension.OwnedManagedPlugin(catalogue.prepare)",
      "uses:",
    ),
  )
  let installer = #(
    "src/albedo_ext_beta/extension.gleam",
    sdk
      <> "import albedo_ext_alpha/catalogue\n"
      <> build(
      "beta",
      "beta",
      "extension.OwnedManagedPlugin(catalogue.prepare)",
      "uses: []",
    ),
  )
  check_with(root, [owner], "src/albedo_ext_alpha/catalogue.gleam", feature, 0)
  check_with(
    root,
    [owner, installer],
    "src/albedo_ext_alpha/catalogue.gleam",
    feature,
    1,
  )
  // Through another module of the directory too.
  check_with(
    root,
    [
      owner,
      installer,
      #(
        "src/albedo_ext_alpha/catalogue.gleam",
        "import albedo_ext_alpha/overlay\npub fn prepare(preparation) { overlay.read(preparation) }",
      ),
    ],
    "src/albedo_ext_alpha/overlay.gleam",
    sdk
      <> "pub fn read(preparation: extension.Preparation) { preparation.editor_overlay() }",
    1,
  )

  // A shared library runs under whichever extension calls it, so any read
  // in it is a finding; one with no read passes.
  check_with(
    root,
    [owner],
    "packages/albedo_lcm/src/albedo_lcm.gleam",
    feature,
    1,
  )
  check_with(
    root,
    [owner],
    "packages/albedo_lcm/src/albedo_lcm.gleam",
    sdk
      <> "pub fn prepare(context: extension.Preparation) { context.workspace }",
    0,
  )
}

fn check_declaration_bindings(root: String) -> Nil {
  // A bare `uses:` name bound locally is not the module's constant, so a
  // local `caps` cannot pass for the constant that declares the read. Each
  // case finds the argument, the undeclared read, and the unpassed constant.
  let local =
    sdk <> declare <> "pub const caps = [capability.EditorOverlay]\n" <> prepare
  check_errors(
    root,
    "alpha/extension.gleam",
    local
      <> "pub fn alpha() { let caps = [] extension.Extension(\"alpha\", \"\", [], [extension.OwnedManagedPlugin(prepare)], extension.no_initialise, tables: [], uses: caps) }",
    [
      #("no extension passes caps as its uses", "capability.EditorOverlay"),
      #(
        "extension.Preparation.editor_overlay is the EditorOverlay capability, which the alpha extension does not declare",
        "preparation.editor_overlay",
      ),
      #(
        "the alpha extension's uses is not [] or a capability constant in its directory",
        "caps",
      ),
    ],
  )
  check_errors(
    root,
    "alpha/extension.gleam",
    local
      <> "pub fn alpha(caps) { extension.Extension(\"alpha\", \"\", [], [extension.OwnedManagedPlugin(prepare)], extension.no_initialise, tables: [], uses: caps) }",
    [
      #("no extension passes caps as its uses", "capability.EditorOverlay"),
      #(
        "extension.Preparation.editor_overlay is the EditorOverlay capability, which the alpha extension does not declare",
        "preparation.editor_overlay",
      ),
      #(
        "the alpha extension's uses is not [] or a capability constant in its directory",
        "caps",
      ),
    ],
  )
  check(
    root,
    "alpha/extension.gleam",
    local
      <> "pub fn alpha() { extension.Extension(\"alpha\", \"\", [], [extension.OwnedManagedPlugin(prepare)], extension.no_initialise, tables: [], uses: caps) }",
    0,
  )

  // A record update keeps its record's `uses`.
  check(
    root,
    "alpha/extension.gleam",
    sdk <> "pub fn wrap(e) { extension.Extension(..e, uses: []) }",
    1,
  )
  // Only the declared constant names capabilities.
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "pub fn build() { extension.Extension(\"alpha\", \"\", [], [], extension.no_initialise, tables: [], uses: [capability.Inbox]) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn build() { extension.Extension(\"alpha\", \"\", [], [], extension.no_initialise, tables: [], uses: []) }",
    0,
  )
}

fn check_callback_contexts(root: String) -> Nil {
  // Callbacks the SDK calls with a context need no annotation.
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.StartupPlugin(fn(startup) { startup.invalidate([], [], False) Ok([]) }) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.StartupPlugin(start: fn(startup) { Ok(startup.storage) }) }",
    0,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.OwnedManagedPlugin(fn(preparation) { preparation.editor_overlay() }) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    "import albedo_sdk/service\npub fn plugin() { service.json(1024, fn(daemon, path, request) { daemon.sessions() }) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    "import albedo_sdk/service\nimport albedo_sdk/http_api\nimport gleam/http\npub fn plugin() { service.routes(1024, fn(daemon) { [http_api.Route(http.Get, [], http_api.JsonRepresentation, http_api.Query([]), http_api.EmptyBody, fn(d, _, _) { d.sessions() })] }) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "import albedo_sdk/command\npub fn plugin() { extension.CommandPlugin([command.Command(\"/x\", \"\", [], False, False, False, None, fn(ctx, _, _) { ctx.invalidate([], [], False) Ok(command.Data(todo)) })]) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.ToolPlugin(extension.ToolContribution(..extension.empty_tool_contribution, routes: [#(\"alpha\", fn(context, method, args) { context.invalidate([], [], False) Ok(todo) })])) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.ToolPlugin(extension.ToolContribution(..extension.empty_tool_contribution, routes: [#(\"alpha\", fn(context, method, args) { context.read_shell_output(\"\", 0, 1) })])) }",
    1,
  )
  check(
    root,
    "alpha/transfer.gleam",
    "import albedo_sdk/transfer\npub fn adapter(a) { transfer.Adapter(..a, bindings: fn(context) { context.intake_url(\"/\") }) }",
    1,
  )
  // The selection, the job book and recorded processes are capabilities on
  // the contexts that carry them, a command's `Invocation` included.
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "import albedo_sdk/command\npub fn plugin() { extension.CommandPlugin([command.Command(\"/x\", \"\", [], False, False, False, None, fn(ctx, _, _) { ctx.selection.raise_cap(\"m\", True) })]) }",
    1,
  )
  check(
    root,
    "alpha/command.gleam",
    "import albedo_sdk/command\npub fn go(ctx: command.Invocation) { ctx.selection.raised_caps() }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.StartupPlugin(fn(startup) { startup.selection.enabled_by_default(\"alpha\") Ok([]) }) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    "import albedo_sdk/service\npub fn plugin() { service.json(1024, fn(daemon, path, request) { daemon.kernel_jobs.list(\"s\", None) }) }",
    1,
  )
  check_errors(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.ToolPlugin(extension.ToolContribution(..extension.empty_tool_contribution, routes: [#(\"alpha\", fn(context, method, args) { context.kernel_resources.recorded(context.storage) })])) }",
    [
      #(
        "host.Context.kernel_resources is the KernelResources capability, and no extension in the alpha directory declares it",
        "context.kernel_resources",
      ),
      #(
        "host.Context.kernel_resources is the Sessions capability, and no extension in the alpha directory declares it",
        "context.kernel_resources",
      ),
    ],
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const uses = [capability.KernelResources]\n"
      <> build(
      "alpha",
      "alpha",
      "extension.ToolPlugin(extension.ToolContribution(..extension.empty_tool_contribution, routes: [#(\"alpha\", fn(context, method, args) { context.kernel_resources.recorded(context.storage) })]))",
      "uses:",
    ),
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "import albedo_sdk/command\npub const uses = [capability.Selection]\n"
      <> build(
      "alpha",
      "alpha",
      "extension.CommandPlugin([command.Command(\"/x\", \"\", [], False, False, False, None, fn(ctx, _, _) { ctx.selection.raise_cap(\"m\", True) })])",
      "uses:",
    ),
    0,
  )
  // The hosts workspaces live on are a capability on a service's `Daemon`
  // and on a preparation, a legacy `ManagedPlugin`'s included.
  check(
    root,
    "alpha/extension.gleam",
    "import albedo_sdk/service\npub fn plugin() { service.json(1024, fn(daemon, path, request) { daemon.hosts.observe(\"h\", False) }) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.ManagedPlugin(fn(preparation) { preparation.hosts.workspace(\"/\") Ok(extension.empty()) }) }",
    1,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const uses = [capability.Hosts]\n"
      <> build(
      "alpha",
      "alpha",
      "extension.ManagedPlugin(fn(preparation) { preparation.hosts.workspace(\"/\") Ok(extension.empty()) })",
      "uses:",
    ),
    0,
  )
  // The worktree service is a capability on a route's `host.Context` and on
  // a preparation, and a worktree names the session in it, so it needs
  // `Sessions` as well as `Worktrees`. Its origins are plain.
  check_errors(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.ToolPlugin(extension.ToolContribution(..extension.empty_tool_contribution, routes: [#(\"alpha\", fn(context, method, args) { context.worktrees.get(context.storage, \"/\", \"x\") })])) }",
    [
      #(
        "host.Context.worktrees is the Worktrees capability, and no extension in the alpha directory declares it",
        "context.worktrees",
      ),
      #(
        "host.Context.worktrees is the Sessions capability, and no extension in the alpha directory declares it",
        "context.worktrees",
      ),
    ],
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> declare
      <> "pub const uses = [capability.Sessions, capability.Worktrees]\n"
      <> build(
      "alpha",
      "alpha",
      "extension.ManagedPlugin(fn(preparation) { preparation.worktrees.for_session(preparation.storage, \"s\", \"/\") Ok(extension.empty()) })",
      "uses:",
    ),
    0,
  )
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.ManagedPlugin(fn(preparation) { preparation.origins Ok(extension.empty()) }) }",
    0,
  )
  // A session's own preferences, project files and instructions are plain.
  check(
    root,
    "alpha/extension.gleam",
    sdk
      <> "pub fn plugin() { extension.ManagedPlugin(fn(preparation) { preparation.instructions(\"/\") preparation.project_files() preparation.preferences() Ok(extension.empty()) }) }",
    0,
  )

  // A record pattern of a context, an alias of a context variable, an
  // aliased module, and an unqualified type each read it.
  check(
    root,
    "alpha/service.gleam",
    sdk
      <> "pub fn go(daemon: extension.Daemon) { let extension.Daemon(control:, ..) = daemon control }",
    1,
  )
  check(
    root,
    "alpha/service.gleam",
    sdk <> "pub fn go(daemon: extension.Daemon) { let d = daemon d.upstream }",
    1,
  )
  check(
    root,
    "alpha/route.gleam",
    "import albedo_sdk/host as h\npub fn go(c: h.Context) { c.send_mail }",
    1,
  )
  check(
    root,
    "alpha/service.gleam",
    "import albedo_sdk/extension.{type Daemon}\npub fn go(d: Daemon) { d.models }",
    1,
  )

  // Another record's field of the same name is not a capability, and a
  // shadowed name no longer holds the context.
  check(
    root,
    "alpha/owned.gleam",
    "pub fn go(handle: Handle) { handle.control }",
    0,
  )
  check(
    root,
    "alpha/route.gleam",
    host
      <> "pub fn go(context: host.Context) { let context = other(context) context.control }",
    0,
  )
  check(
    root,
    "alpha/route.gleam",
    host
      <> "pub fn go(context: host.Context) { case lookup() { Ok(context) -> context.control _ -> 0 } }",
    0,
  )

  // Core code is not an extension.
  check_at(
    root,
    "src/albedo/session/routes.gleam",
    host <> "pub fn go(context: host.Context) { context.control }",
    0,
  )
}

fn check_with(
  root: String,
  others: List(#(String, String)),
  path: String,
  source: String,
  count: Int,
) -> Nil {
  list.each(others, fn(other) { write(root, other.0, other.1) })
  check_at(root, path, source, count)
  list.each(others, fn(other) {
    let assert Ok(_) = simplifile.delete(root <> "/" <> other.0)
  })
  Nil
}

fn check(root: String, relative: String, source: String, count: Int) -> Nil {
  check_at(root, "src/albedo_ext_" <> relative, source, count)
}

/// Check a source written at a path relative to the fixture root, then
/// remove it.
fn check_at(root: String, path: String, source: String, count: Int) -> Nil {
  write(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors =
    rule.run_on_module(extension_capability.rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(root <> "/" <> path)
  case list.length(errors) == count {
    True -> Nil
    False -> {
      io.println_error(
        path
        <> ": expected "
        <> int.to_string(count)
        <> ", found "
        <> string.inspect(list.map(errors, rule.error_message)),
      )
      panic as "unexpected finding count"
    }
  }
}

fn check_errors(
  root: String,
  relative: String,
  source: String,
  expected: List(#(String, String)),
) -> Nil {
  check_at_errors(root, "src/albedo_ext_" <> relative, source, expected)
}

fn check_at_errors(
  root: String,
  path: String,
  source: String,
  expected: List(#(String, String)),
) -> Nil {
  write(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors =
    rule.run_on_module(extension_capability.rule(indexed), module, source)
  let assert Ok(_) = simplifile.delete(root <> "/" <> path)
  let actual =
    errors
    |> list.sort(fn(a, b) {
      let sa = rule.error_location(a)
      let sb = rule.error_location(b)
      order.break_tie(
        int.compare(sa.start, sb.start),
        int.compare(sa.end, sb.end),
      )
    })
    |> list.map(fn(err) {
      #(rule.error_message(err), slice_span(source, rule.error_location(err)))
    })
  case actual == expected {
    True -> Nil
    False -> {
      io.println_error(
        path
        <> ": expected "
        <> string.inspect(expected)
        <> ", found "
        <> string.inspect(actual),
      )
      panic as "unexpected findings"
    }
  }
}

fn slice_span(source: String, span: glance.Span) -> String {
  let bytes = bit_array.from_string(source)
  case bit_array.slice(bytes, span.start, span.end - span.start) {
    Ok(sliced) ->
      case bit_array.to_string(sliced) {
        Ok(text) -> text
        Error(_) -> ""
      }
    Error(_) -> ""
  }
}

fn write(root: String, path: String, source: String) -> Nil {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  Nil
}

/// Every Gleam source of the checkout, albedo's `src/` and each workspace
/// package's, by its path from the repository root, as the lint reads them.
fn project_sources() -> List(#(String, String)) {
  index.workspace_packages("../../")
  |> list.map(fn(package) { package <> "/src" })
  |> list.flat_map(fn(directory) {
    let assert Ok(paths) = simplifile.get_files("../../" <> directory)
    paths
  })
  |> list.filter_map(fn(path) {
    case string.ends_with(path, ".gleam"), simplifile.read(path) {
      True, Ok(text) -> Ok(#(string.drop_start(path, 6), text))
      _, _ -> Error(Nil)
    }
  })
}
