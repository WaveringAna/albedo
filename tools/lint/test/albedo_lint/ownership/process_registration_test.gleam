//// Runs both process-wide registration checks on fixture sources: the glinter
//// rule over Gleam bindings and APIs, and the Erlang text scan. Daemon
//// scenarios cannot exercise lint policy.

import albedo_lint/erlang_registrations.{
  IncludedHeader, ScanError, Stale, UnreadableFile, Unreviewed,
}
import albedo_lint/index
import albedo_lint/registrations.{Allowed, Cache, DaemonService, Facility, Lock}
import albedo_lint/rules/ownership/process_registration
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

const extension = "extensions/alpha/src/albedo_ext_alpha/"

const package = "packages/beta/"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  gleam_rule(root <> "/gleam")
  erlang_check(root <> "/erlang")
  erlang_includes_check(root <> "/erlang_includes")
}

fn gleam_rule(root: String) -> Nil {
  write(root, "extensions/alpha/gleam.toml", "name = \"albedo_ext_alpha\"\n")
  let allowed = [
    Allowed(extension <> "cache.gleam", "persistent_term:get", Cache, "test"),
    Allowed(
      extension <> "cache.gleam",
      "gleam/erlang/process.named_subject",
      Cache,
      "test",
    ),
  ]
  // Bindings to each facility, including ets:new whose options are not visible.
  gleam_errors(
    root,
    allowed,
    extension <> "bindings.gleam",
    "@external(erlang, \"erlang\", \"register\")\nfn a() -> Nil\n@external(erlang, \"erlang\", \"whereis\")\nfn b() -> Nil\n@external(erlang, \"global\", \"whereis_name\")\nfn c() -> Nil\n@external(erlang, \"persistent_term\", \"put\")\nfn d() -> Nil\n@external(erlang, \"ets\", \"new\")\nfn e() -> Nil\n@external(erlang, \"application\", \"get_env\")\nfn f() -> Nil\n@external(erlang, \"albedo_process@registry\", \"lookup\")\nfn g() -> Nil\n@external(erlang, \"gen_server\", \"start_link\")\nfn h() -> Nil\n@external(erlang, \"supervisor\", \"start_link\")\nfn i() -> Nil\n@external(erlang, \"erlang\", \"registered\")\nfn j() -> Nil\n@external(erlang, \"ets\", \"lookup\")\nfn k() -> Nil\n@external(erlang, \"ets\", \"insert\")\nfn l() -> Nil\n@external(erlang, \"ets\", \"whereis\")\nfn m() -> Nil\n@external(erlang, \"ets\", \"tab2list\")\nfn n() -> Nil\n@external(erlang, \"pg\", \"join\")\nfn o() -> Nil\n@external(erlang, \"sqlight_ffi\", \"exec\")\nfn p() -> Nil",
    [
      #("erlang:register reaches a process-wide registration", "fn a() -> Nil"),
      #("erlang:whereis reaches a process-wide registration", "fn b() -> Nil"),
      #(
        "global:whereis_name reaches a process-wide registration",
        "fn c() -> Nil",
      ),
      #(
        "persistent_term:put reaches a process-wide registration",
        "fn d() -> Nil",
      ),
      #("ets:new reaches a process-wide registration", "fn e() -> Nil"),
      #(
        "application:get_env reaches a process-wide registration",
        "fn f() -> Nil",
      ),
      #(
        "albedo_process@registry:lookup reaches a process-wide registration",
        "fn g() -> Nil",
      ),
      #(
        "gen_server:start_link reaches a process-wide registration",
        "fn h() -> Nil",
      ),
      #(
        "supervisor:start_link reaches a process-wide registration",
        "fn i() -> Nil",
      ),
      #(
        "erlang:registered reaches a process-wide registration",
        "fn j() -> Nil",
      ),
      #("ets:lookup reaches a process-wide registration", "fn k() -> Nil"),
      #("ets:insert reaches a process-wide registration", "fn l() -> Nil"),
      #("ets:whereis reaches a process-wide registration", "fn m() -> Nil"),
      #("ets:tab2list reaches a process-wide registration", "fn n() -> Nil"),
      #("pg:join reaches a process-wide registration", "fn o() -> Nil"),
      #("sqlight_ffi:exec reaches a process-wide registration", "fn p() -> Nil"),
    ],
  )
  // Ordinary natives and process-dictionary access are not registrations.
  gleam(
    root,
    allowed,
    extension <> "bindings.gleam",
    "@external(erlang, \"erlang\", \"put\")\nfn a() -> Nil\n@external(erlang, \"ets\", \"info\")\nfn b() -> Nil\n@external(erlang, \"lists\", \"sort\")\nfn c() -> Nil\n@external(javascript, \"global\", \"x\")\nfn d() -> Nil\n@external(erlang, \"gen_server\", \"call\")\nfn e() -> Nil",
    0,
  )
  // gleam_erlang and gleam_otp naming APIs, through aliases and unqualified
  // imports.
  gleam_errors(
    root,
    allowed,
    "src/albedo_sdk/names.gleam",
    "import gleam/erlang/process\nimport gleam/otp/actor as otp\npub fn a(n) { process.named_subject(n) }\npub fn b(n, builder) { builder |> otp.named(n) }",
    [
      #(
        "gleam/erlang/process.named_subject reaches a process-wide registration",
        "process.named_subject",
      ),
      #(
        "gleam/otp/actor.named reaches a process-wide registration",
        "otp.named",
      ),
    ],
  )
  gleam_errors(
    root,
    allowed,
    "src/albedo_sdk/names_alias.gleam",
    "import gleam/erlang/process.{named} as p\npub fn c(n) { p.register(p.self(), n) }",
    [
      #(
        "gleam/erlang/process.named reaches a process-wide registration",
        "import gleam/erlang/process.{named} as p",
      ),
      #(
        "gleam/erlang/process.register reaches a process-wide registration",
        "p.register",
      ),
    ],
  )
  // Every keyed registry operation counts; building a handle does not.
  gleam_errors(
    root,
    allowed,
    "src/albedo_sdk/keyed.gleam",
    "import albedo_process/registry as keyed\npub fn a(t) { keyed.new(t) }\npub fn b(r, k) { keyed.register(r, k, 1) }\npub fn c(r, k) { keyed.lookup(r, k) }\npub fn d(r, k) { keyed.forget(r, k) }\npub fn e(r, k) { keyed.call(r, k, missing: 0, crashed: 0) }",
    [
      #(
        "albedo_process/registry.register reaches a process-wide registration",
        "keyed.register",
      ),
      #(
        "albedo_process/registry.lookup reaches a process-wide registration",
        "keyed.lookup",
      ),
      #(
        "albedo_process/registry.forget reaches a process-wide registration",
        "keyed.forget",
      ),
      #(
        "albedo_process/registry.call reaches a process-wide registration",
        "keyed.call",
      ),
    ],
  )
  gleam_errors(
    root,
    allowed,
    "src/albedo_sdk/keyed_unqualified.gleam",
    "import albedo_process/registry.{call_with}\npub fn a() { call_with }",
    [
      #(
        "albedo_process/registry.call_with reaches a process-wide registration",
        "import albedo_process/registry.{call_with}",
      ),
    ],
  )
  // factory_supervisor.get_by_name builds a handle from a registered name.
  gleam(
    root,
    allowed,
    extension <> "factory.gleam",
    "import gleam/otp/factory_supervisor as factory\npub fn a(n) { factory.get_by_name(n) }",
    1,
  )
  gleam(
    root,
    allowed,
    extension <> "factory.gleam",
    "import gleam/otp/factory_supervisor.{get_by_name}\npub fn a(n) { get_by_name(n) }",
    1,
  )
  // A local module that happens to share a final segment is not gleam_erlang.
  gleam(
    root,
    allowed,
    extension <> "names.gleam",
    "import alpha/process\nimport gleam/erlang/process as erlang_process\npub fn a(n) { process.named_subject(n) }\npub fn b() { erlang_process.self() }",
    0,
  )
  // Reviewed uses pass only at their own path and for their own target.
  gleam(
    root,
    allowed,
    extension <> "cache.gleam",
    "import gleam/erlang/process\n@external(erlang, \"persistent_term\", \"get\")\nfn a() -> Nil\npub fn b(n) { process.named_subject(n) }",
    0,
  )
  gleam(
    root,
    allowed,
    extension <> "cache.gleam",
    "@external(erlang, \"persistent_term\", \"put\")\nfn a() -> Nil",
    1,
  )
  gleam(
    root,
    allowed,
    extension <> "other.gleam",
    "@external(erlang, \"persistent_term\", \"get\")\nfn a() -> Nil",
    1,
  )
  // Strings and comments are not bindings or calls.
  gleam(
    root,
    allowed,
    extension <> "text.gleam",
    "import gleam/erlang/process\n// process.named_subject(name)\npub fn a() { \"@external(erlang, \\\"global\\\", \\\"register_name\\\")\" }",
    0,
  )
  // Daemon sources under apps/albedo/src are in scope; reviewed uses pass,
  // and tests under apps/albedo/test are out of scope.
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  let daemon_allowed = [
    Allowed(
      "apps/albedo/src/albedo/session/reviewed.gleam",
      "gleam/erlang/process.named_subject",
      DaemonService,
      "test",
    ),
    ..allowed
  ]
  gleam(
    root,
    daemon_allowed,
    "apps/albedo/src/albedo/session/names.gleam",
    "import gleam/erlang/process\n@external(erlang, \"global\", \"register_name\")\nfn a() -> Nil\npub fn b(n) { process.named_subject(n) }",
    2,
  )
  gleam(
    root,
    daemon_allowed,
    "apps/albedo/src/albedo/session/reviewed.gleam",
    "import gleam/erlang/process\npub fn b(n) { process.named_subject(n) }",
    0,
  )
  gleam(
    root,
    daemon_allowed,
    "apps/albedo/test/albedo/session/names_test.gleam",
    "@external(erlang, \"persistent_term\", \"erase\")\nfn forget() -> Nil",
    0,
  )
  // Stale Gleam allow-list entries are reported; matching entries and Erlang
  // entries are left alone.
  let stale_target =
    Allowed(
      "apps/albedo/src/albedo/session/reviewed.gleam",
      "persistent_term:put",
      Cache,
      "stale target",
    )
  let missing_file =
    Allowed(
      "apps/albedo/src/albedo/session/deleted.gleam",
      "persistent_term:get",
      Cache,
      "missing file",
    )
  let erlang_entry =
    Allowed(
      "apps/albedo/src/albedo/runtime/albedo_runtime_admission.erl",
      "ets:lookup",
      Facility,
      "erlang entry",
    )
  let assert True =
    process_registration.stale_entries(root, [
      Allowed(
        "apps/albedo/src/albedo/session/reviewed.gleam",
        "gleam/erlang/process.named_subject",
        DaemonService,
        "test",
      ),
      stale_target,
      missing_file,
      erlang_entry,
    ])
    == [
      process_registration.StaleEntry(stale_target),
      process_registration.StaleEntry(missing_file),
    ]
  let assert True =
    string.contains(
      process_registration.describe_stale(process_registration.StaleEntry(
        stale_target,
      )),
      "registrations.gleam",
    )
  // A parse error is reported distinctly instead of telling the caller to
  // delete a valid allow-list entry.
  write(root, "apps/albedo/src/albedo/session/broken.gleam", "pub fn (\n")
  let broken_entry =
    Allowed(
      "apps/albedo/src/albedo/session/broken.gleam",
      "gleam/erlang/process.named_subject",
      DaemonService,
      "broken file",
    )
  let assert True =
    process_registration.stale_entries(root, [broken_entry])
    == [
      process_registration.ParseError(
        "apps/albedo/src/albedo/session/broken.gleam",
      ),
    ]
  let assert True =
    !string.contains(
      process_registration.describe_stale(process_registration.ParseError(
        "apps/albedo/src/albedo/session/broken.gleam",
      )),
      "Delete it",
    )
  // A typed local record parameter whose field matches a registration function
  // name is resolved as a record field, while non-field labels still fall back
  // to the imported module.
  gleam_errors(
    root,
    [],
    "apps/albedo/src/albedo/session/record_field.gleam",
    "import gleam/erlang/process\npub type Local { Local(named: String) }\npub fn ok(process: Local) { process.named }\npub fn bad(process: Local, n) { #(process.named, process.named_subject(n)) }",
    [
      #(
        "gleam/erlang/process.named_subject reaches a process-wide registration",
        "process.named_subject",
      ),
    ],
  )
  // A workspace package's sources are in scope, and its tests are not.
  write(root, package <> "gleam.toml", "name = \"beta\"\n")
  gleam(
    root,
    allowed,
    package <> "src/beta.gleam",
    "import gleam/erlang/process\n@external(erlang, \"persistent_term\", \"put\")\nfn a() -> Nil\npub fn b(n) { process.named_subject(n) }",
    2,
  )
  gleam(
    root,
    allowed,
    package <> "test/beta_test.gleam",
    "@external(erlang, \"persistent_term\", \"erase\")\nfn forget() -> Nil",
    0,
  )
}

fn gleam(
  root: String,
  allowed: List(registrations.Allowed),
  path: String,
  source: String,
  count: Int,
) -> Nil {
  write(root, path, source)
  let assert Ok(module) = glance.module(source)
  use indexed <- index.scoped(root)
  let errors =
    rule.run_on_module(
      process_registration.rule_with(indexed, allowed),
      module,
      source,
    )
  let assert True = list.length(errors) == count
  Nil
}

fn gleam_errors(
  root: String,
  allowed: List(registrations.Allowed),
  path: String,
  source: String,
  expected: List(#(String, String)),
) -> Nil {
  write(root, path, source)
  let assert Ok(module) = glance.module(source)
  use indexed <- index.scoped(root)
  let errors =
    rule.run_on_module(
      process_registration.rule_with(indexed, allowed),
      module,
      source,
    )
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

fn erlang_check(root: String) -> Nil {
  write(root, "extensions/alpha/gleam.toml", "name = \"albedo_ext_alpha\"\n")
  // The SDK is a workspace package, so its natives are read there.
  let sdk = "packages/albedo_sdk/src/albedo_sdk/"
  write(root, "packages/albedo_sdk/gleam.toml", "name = \"albedo_sdk\"\n")
  write(
    root,
    extension <> "calls.erl",
    "-module(calls).
start() ->
    register(owner, self()),
    erlang:whereis(owner),
    unregister(owner),
    global:register_name({?MODULE, gate}, self()),
    persistent_term:put(key, value),
    application:set_env(albedo, key, value),
    'albedo_process@registry':lookup(table, key),
    ets:new(table, [set,
                    named_table]),
    'global':register_name(gate, self()),
    ets:new(table, ['named_table']),
    apply(global, register_name, [gate, self()]),
    erlang:apply('global', 'register_name', [gate, self()]),
    apply(ets, new, [table, [named_table]]),
    gen_server:start({local, ?MODULE}, ?MODULE, [], []),
    gen_server:start_link({global, gate}, ?MODULE, [], []),
    gen_statem:start_link({via, via_module, gate}, ?MODULE, [], []),
    gen_event:start({local, events}),
    supervisor:start_link({'local', sup}, ?MODULE, []),
    apply(gen_server, start_link, [{local, x}, ?MODULE, [], []]),
    'register'(owner, self()),
    [N || N <- registered()],
    Spec = #{id => child, start => {gen_server, start_link, [{local, x}, m, [], []]}},
    ets:lookup(registered, key),
    ets:insert(registered, {key, 1}),
    ets:whereis(registered),
    ets:tab2list(registered),
    pg:join(group, self()),
    sqlight_ffi:exec(\"SELECT 1\", Db).
",
  )
  // proc_lib starts no named process itself; the started process's register
  // call is the registration.
  write(
    root,
    extension <> "proc.erl",
    "-module(proc).
start() -> proc_lib:start_link(?MODULE, init, [self()]).
init(Parent) ->
    register(owner, self()),
    proc_lib:init_ack(Parent, {ok, self()}).
",
  )
  write(
    root,
    extension <> "quiet.erl",
    "-module(quiet).
%% register(owner, self()), global:trans(lock, Fun)
start() ->
    io:format(\"register(~p) persistent_term:get(x)\\\" global:trans(\", [x]),
    'global trans':register_name(x),
    'glob\\\\al':register_name(x),
    '':register(x),
    gen_server:start(?MODULE, [], []),
    gen_server:start_link(?MODULE, [], []),
    supervisor:start_link(?MODULE, []),
    Spec = #{id => {local, child}, start => {gen_server, start_link, [m, [], []]}},
    gen_server:call(registered, ping),
    apply(Module, register_name, [x]),
    apply(global, Function, [x]),
    apply(lists, reverse, [[x]]),
    registered(Plan, Redirect),
    ets:new(table, [set]), named_table,
    C = $%, D = $\", E = $\\\\,
    ets:new(table, [set, private]),
    ets:info(registered),
    'albedo_process@registry_extra':register(x),
    ?MODULE:register(x),
    application:get_all_env(albedo),
    {C, D, E}.
",
  )
  write(
    root,
    sdk <> "reviewed.erl",
    "-module(reviewed).
start() ->
    persistent_term:get(key),
    global:trans(lock, fun() -> ok end).
",
  )
  // Unqualified calls resolved via -import(Module, [Function/Arity, ...]).
  write(
    root,
    extension <> "imports.erl",
    "-module(imports).
-import(ets, [lookup/2, new/2]).
-import('albedo_process@registry', [insert/3]).
-import(lists, [reverse/1]).
start(T, K, V) ->
    lookup(T, K),
    new(T, [set, named_table]),
    new(T, [set, private]),
    insert(T, K, V),
    reverse([K]),
    Mod:lookup(T, K),
    ?MODULE:lookup(T, K),
    register(owner, self()),
    unregister(owner),
    whereis(owner),
    registered().
",
  )
  // apps/albedo/src Erlang natives are scanned too; reviewed uses pass.
  let admission = "apps/albedo/src/albedo/runtime/albedo_runtime_admission.erl"
  let daemon_native = "apps/albedo/src/albedo/runtime/daemon_native.erl"
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  write(
    root,
    admission,
    "-module(albedo_runtime_admission).
lookup(Table, Key) -> ets:lookup(Table, Key).
",
  )
  write(
    root,
    daemon_native,
    "-module(daemon_native).\nstart() -> register(x, self()).\n",
  )
  // A workspace package's natives are in scope; what its build/ holds is not.
  write(root, package <> "gleam.toml", "name = \"beta\"\n")
  write(
    root,
    package <> "src/beta_ffi.erl",
    "-module(beta_ffi).\nstart() -> register(x, self()).\n",
  )
  write(
    root,
    package <> "build/dev/erlang/beta/_gleam_artefacts/beta.erl",
    "-module(beta).\nstart() -> register(x, self()).\n",
  )
  let allowed = [
    Allowed(sdk <> "reviewed.erl", "persistent_term:get", Cache, "test"),
    Allowed(sdk <> "reviewed.erl", "global:trans", Lock, "test"),
    Allowed(sdk <> "reviewed.erl", "persistent_term:put", Cache, "test"),
    Allowed(admission, "ets:lookup", Facility, "test"),
    Allowed(extension <> "alpha.gleam", "gleam/otp/actor.named", Cache, "test"),
  ]
  let findings = erlang_registrations.check(root, allowed)
  let calls = extension <> "calls.erl"
  let imports = extension <> "imports.erl"
  let assert True =
    findings
    == [
      Unreviewed(daemon_native, 2, "erlang:register"),
      Unreviewed(calls, 3, "erlang:register"),
      Unreviewed(calls, 4, "erlang:whereis"),
      Unreviewed(calls, 5, "erlang:unregister"),
      Unreviewed(calls, 6, "global:register_name"),
      Unreviewed(calls, 7, "persistent_term:put"),
      Unreviewed(calls, 8, "application:set_env"),
      Unreviewed(calls, 9, "albedo_process@registry:lookup"),
      Unreviewed(calls, 10, "ets:new"),
      Unreviewed(calls, 12, "global:register_name"),
      Unreviewed(calls, 13, "ets:new"),
      Unreviewed(calls, 14, "global:register_name"),
      Unreviewed(calls, 15, "global:register_name"),
      Unreviewed(calls, 16, "ets:new"),
      Unreviewed(calls, 17, "gen_server:start"),
      Unreviewed(calls, 18, "gen_server:start_link"),
      Unreviewed(calls, 19, "gen_statem:start_link"),
      Unreviewed(calls, 20, "gen_event:start"),
      Unreviewed(calls, 21, "supervisor:start_link"),
      Unreviewed(calls, 22, "gen_server:start_link"),
      Unreviewed(calls, 23, "erlang:register"),
      Unreviewed(calls, 24, "erlang:registered"),
      Unreviewed(calls, 25, "gen_server:start_link"),
      Unreviewed(calls, 26, "ets:lookup"),
      Unreviewed(calls, 27, "ets:insert"),
      Unreviewed(calls, 28, "ets:whereis"),
      Unreviewed(calls, 29, "ets:tab2list"),
      Unreviewed(calls, 30, "pg:join"),
      Unreviewed(calls, 31, "sqlight_ffi:exec"),
      Unreviewed(imports, 6, "ets:lookup"),
      Unreviewed(imports, 7, "ets:new"),
      Unreviewed(imports, 9, "albedo_process@registry:insert"),
      Unreviewed(imports, 13, "erlang:register"),
      Unreviewed(imports, 14, "erlang:unregister"),
      Unreviewed(imports, 15, "erlang:whereis"),
      Unreviewed(imports, 16, "erlang:registered"),
      Unreviewed(extension <> "proc.erl", 4, "erlang:register"),
      Unreviewed(package <> "src/beta_ffi.erl", 2, "erlang:register"),
      Stale(Allowed(sdk <> "reviewed.erl", "persistent_term:put", Cache, "test")),
    ]
  let assert True =
    list.all(findings, fn(finding) {
      string.contains(
        erlang_registrations.describe(finding),
        "registrations.gleam",
      )
    })
  // In Erlang syntax, \\a inside a quoted atom evaluates to a, whereas \\\\
  // evaluates to a literal backslash; scan errors return [].
  let assert [#("global:register_name", 1)] =
    erlang_registrations.calls("'glob\\al':register_name(x).")
  let assert [#("albedo_process@registry:lookup", 2)] =
    erlang_registrations.calls(
      "-import('albedo_process@registry', ['lookup'/2]).\nf(T, K) -> lookup(T, K).",
    )
  let assert [#("gen_server:start_link", 2)] =
    erlang_registrations.calls(
      "-import(gen_server, [start_link/4]).\nf() -> start_link({local, x}, m, [], []).",
    )
  // Imports resolve by name and arity, before auto-imported BIFs: a later
  // same-named import of another arity does not hide the earlier one, and an
  // explicit ets:whereis/1 import is not erlang:whereis.
  let assert [#("ets:insert", 3)] =
    erlang_registrations.calls(
      "-import(ets, [insert/2]).\n-import(gb_trees, [insert/3]).\nf(T) -> insert(T, {key, fun(X) -> X, ok end}).",
    )
  let assert [] =
    erlang_registrations.calls(
      "-import(ets, [insert/2]).\n-import(gb_trees, [insert/3]).\nf(T) -> insert(k, v, T).",
    )
  let assert [#("ets:whereis", 2)] =
    erlang_registrations.calls(
      "-import(ets, [whereis/1]).\nf() -> whereis(tab).",
    )
  // A named recursive fun opens a block closed by `end`, so its commas do not
  // count as the call's arguments.
  let assert [#("ets:lookup", 2)] =
    erlang_registrations.calls(
      "-import(ets, [lookup/2]).\nf(Tab) -> lookup(Tab, fun F(0) -> ok; F(N) -> erlang:display(N), F(N - 1) end).",
    )
  // Without a preprocessor, a macro argument may expand to any arity, and an
  // import in an inactive conditional branch does not hide the active one.
  let assert [#("ets:lookup", 3)] =
    erlang_registrations.calls(
      "-import(ets, [lookup/2]).\n-define(ARGS, tab, key).\nf() -> lookup(?ARGS).",
    )
  let assert [#("ets:lookup", 6)] =
    erlang_registrations.calls(
      "-ifdef(TEST).\n-import(ets, [lookup/2]).\n-else.\n-import(gb_trees, [lookup/2]).\n-endif.\nf(T, K) -> lookup(K, T).",
    )
  // A function clause's head is not a call, and a local function that
  // no_auto_import lets shadow a BIF is not the BIF.
  let assert [] =
    erlang_registrations.calls("whereis(Name) -> Name;\nwhereis(_) -> none.")
  let assert [#("erlang:whereis", 4)] =
    erlang_registrations.calls(
      "-compile({no_auto_import, [whereis/1]}).\nwhereis(Name) -> Name.\nf() -> whereis(name).\ng() -> erlang:whereis(name).",
    )
  // A shadow or import that only some builds compile cannot hide the BIF
  // from the builds without it.
  let assert [#("erlang:whereis", 5)] =
    erlang_registrations.calls(
      "-ifdef(TEST).\n-compile({no_auto_import, [whereis/1]}).\nwhereis(_) -> undefined.\n-endif.\nf(Name) -> whereis(Name).",
    )
  let assert [#("erlang:whereis", 4)] =
    erlang_registrations.calls(
      "-ifndef(PROD).\n-import(lookup, [whereis/1]).\n-endif.\nf(Name) -> whereis(Name).",
    )
  let assert [] =
    erlang_registrations.calls(
      "-ifdef(TEST).\n-define(X, 1).\n-endif.\n-compile({no_auto_import, [whereis/1]}).\nwhereis(_) -> undefined.\nf(Name) -> whereis(Name).",
    )
  // A shadow covers calls in its own branch and those nested inside it, but
  // not those in a sibling branch.
  let assert [] =
    erlang_registrations.calls(
      "-ifdef(TEST).\n-compile({no_auto_import, [whereis/1]}).\nwhereis(_) -> undefined.\n-ifdef(DEEP).\n-endif.\nf(Name) -> whereis(Name).\n-ifndef(X).\ng(Name) -> whereis(Name).\n-endif.\n-endif.",
    )
  let assert [#("erlang:whereis", 6)] =
    erlang_registrations.calls(
      "-ifdef(TEST).\n-compile({no_auto_import, [whereis/1]}).\nwhereis(_) -> undefined.\n-else.\n-define(Y, 1).\nf(Name) -> whereis(Name).\n-endif.",
    )
  let assert [] = erlang_registrations.calls("f() -> register(a, b, c).")
  let assert [] = erlang_registrations.calls("\"unterminated")
  Nil
}

fn erlang_includes_check(root: String) -> Nil {
  // Direct `-include(...)` and `-include_lib("*_records.hrl")` are flagged;
  // OTP `-include_lib(...)` headers, comments, strings, and expressions are
  // allowed.
  let assert [#("albedo_foo_records.hrl", 2)] =
    erlang_registrations.includes(
      "-module(bad).\n-include(\"albedo_foo_records.hrl\").\n",
    )
  let assert [#("local.hrl", 2)] =
    erlang_registrations.includes("-module(bad).\n-include(\"local.hrl\").\n")
  let assert [#("<non-literal>", 2)] =
    erlang_registrations.includes("-module(bad).\n-include(?HDR).\n")
  let assert [#("albedo/include/albedo_foo_records.hrl", 2)] =
    erlang_registrations.includes(
      "-module(bad).\n-include_lib(\"albedo/include/albedo_foo_records.hrl\").\n",
    )
  // Adjacent string literals in `-include` and `-include_lib` are joined before
  // checking `_records.hrl`.
  let assert [#("pkg/include/sample_records.hrl", 2)] =
    erlang_registrations.includes(
      "-module(bad).\n-include_lib(\"pkg/include/sample\" \"_records.hrl\").\n",
    )
  let assert [#("local_records.hrl", 2)] =
    erlang_registrations.includes(
      "-module(bad).\n-include(\"local\" \"_records.hrl\").\n",
    )
  let assert [#("albedo_bar_records.hrl", 3)] =
    erlang_registrations.includes(
      "-module(cond).\n-ifdef(TEST).\n-include(\"albedo_bar_records.hrl\").\n-endif.\n",
    )
  let assert [] =
    erlang_registrations.includes(
      "-module(ok).\n-include_lib(\"kernel/include/file.hrl\").\n-include_lib(\"stdlib/include/assert.hrl\").\n%% -include(\"albedo_foo_records.hrl\").\nf() -> \"-include(\\\"foo_records.hrl\\\").\".\ng() -> 1 - include(\"x.hrl\").\n",
    )

  // Both `src/` and `test/` Erlang modules in workspace packages are checked.
  write(root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  write(root, "packages/albedo_file/gleam.toml", "name = \"albedo_file\"\n")
  let bad_src = "apps/albedo/src/albedo/bad_ffi.erl"
  let bad_test = "apps/albedo/test/albedo/bad_test_ffi.erl"
  let ok_src = "packages/albedo_file/src/albedo_file_info_ffi.erl"
  write(
    root,
    bad_src,
    "-module(bad_ffi).\n-include(\"albedo_session_records.hrl\").\n",
  )
  write(
    root,
    bad_test,
    "-module(bad_test_ffi).\n-include(\"albedo_session_records.hrl\").\n",
  )
  write(
    root,
    ok_src,
    "-module(albedo_file_info_ffi).\n-include_lib(\"kernel/include/file.hrl\").\n",
  )
  let findings = erlang_registrations.check(root, [])
  let assert True =
    findings
    == [
      IncludedHeader(bad_src, 2, "albedo_session_records.hrl"),
      IncludedHeader(bad_test, 2, "albedo_session_records.hrl"),
    ]
  let assert True =
    list.all(findings, fn(finding) {
      let text = erlang_registrations.describe(finding)
      string.contains(text, "-include") && string.contains(text, "-include_lib")
    })

  // Malformed/unscannable and unreadable Erlang files are reported explicitly
  // instead of being silently dropped, and do not mark entries on them stale.
  let err_root = root <> "/errors"
  write(err_root, "apps/albedo/gleam.toml", "name = \"albedo\"\n")
  let broken_erl = "apps/albedo/src/albedo/broken_ffi.erl"
  write(err_root, broken_erl, "-module(broken_ffi).\nf() -> \"unterminated\n")
  let unreadable_dir = err_root <> "/apps/albedo/test"
  write(err_root, "apps/albedo/test", "not a directory")
  let _ = unreadable_dir
  let err_findings =
    erlang_registrations.check(err_root, [
      Allowed(broken_erl, "ets:lookup", Facility, "entry on broken file"),
    ])
  let assert True = list.contains(err_findings, ScanError(broken_erl))
  let assert True =
    list.any(err_findings, fn(finding) {
      case finding {
        UnreadableFile(path: "apps/albedo/test", ..) -> True
        _ -> False
      }
    })
  let assert False =
    list.any(err_findings, fn(finding) {
      case finding {
        Stale(_) -> True
        _ -> False
      }
    })
  let assert True =
    string.contains(
      erlang_registrations.describe(ScanError(broken_erl)),
      "tokenize",
    )
  Nil
}

fn write(root: String, path: String, source: String) -> Nil {
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  Nil
}
