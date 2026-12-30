//// The persona catalog service, driven through its HTTP routes against an
//// in-memory store and real source files, compared after every step with a
//// model of each persona's head, file-import baseline and source file.
////
//// Defects: an import, edit or archive that ignores a stale or missing
//// precondition, or creates over a live head; a refused request (stale,
//// invalid source, invalid edit) that changes the head; an unchanged
//// import or edit that still bumps the revision; a reload that overwrites
//// a head edited since its file import instead of reporting a conflict,
//// resurrects an archived persona, or reports a broken file without
//// keeping the head; a preview that writes; a revision that is reused
//// after an archive. The routes are plain functions over the extension's
//// store, so no daemon is needed.

import albedo_bytes/ids
import albedo_ext_personas/extension
import albedo_ext_personas/generated/sql/ledger_sql
import albedo_ext_personas/ledger
import albedo_ext_personas/service
import albedo_file
import albedo_property
import albedo_sdk/command
import albedo_sdk/core_tables
import albedo_sdk/extension as sdk_extension
import albedo_sdk/hosts
import albedo_sdk/http_api
import albedo_sdk/input
import albedo_sdk/kernel
import albedo_sdk/location
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/worktree
import albedo_sqlite
import gleam/bit_array
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import mist
import qcheck

const ids_domain = ["alpha", "beta"]

type FileState {
  Absent
  Valid(Int)
  Broken
}

type Content {
  FromFile(Int)
  FromEdit(Int)
}

type Head {
  Head(revision: Int, content: Content, archived: Bool)
}

type Entry {
  Entry(head: Option(Head), baseline: Option(Int), file: FileState)
}

type Pre {
  /// What a well-behaved client sends: the validator it last read, or a
  /// creation precondition when it read none.
  Proper
  Stale
  ForceCreate
}

type Op {
  Write(id: String, file: FileState)
  Import(id: String, pre: Pre)
  Edit(id: String, n: Int, pre: Pre)
  EditInvalid(id: String)
  Archive(id: String, stale: Bool)
  Preview(id: String, n: Int)
  Reload
}

type Fixture {
  Fixture(
    ledger: store.Store,
    daemon: sdk_extension.Daemon,
    workspace: String,
    root: String,
  )
}

pub fn catalog_service_follows_its_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use ops <- albedo_property.run(40, albedo_property.sequence(choices(), 1, 24))
  use fixture <- with_fixture
  let model =
    dict.from_list(
      list.map(ids_domain, fn(id) { #(id, Entry(None, None, Absent)) }),
    )
  list.fold(ops, model, fn(model, op) {
    let model = step(fixture, model, op)
    check(fixture, model, op)
    model
  })
  Nil
}

fn choices() -> List(#(Int, qcheck.Generator(Op))) {
  let id =
    qcheck.from_generators(qcheck.return("alpha"), [qcheck.return("beta")])
  let n = qcheck.bounded_int(0, 1)
  let pre =
    qcheck.from_weighted_generators(#(6, qcheck.return(Proper)), [
      #(1, qcheck.return(Stale)),
      #(1, qcheck.return(ForceCreate)),
    ])
  let file =
    qcheck.from_weighted_generators(#(5, qcheck.map(n, Valid)), [
      #(1, qcheck.return(Broken)),
      #(1, qcheck.return(Absent)),
    ])
  [
    #(4, qcheck.map2(id, file, Write)),
    #(3, qcheck.map2(id, pre, Import)),
    #(3, qcheck.map3(id, n, pre, Edit)),
    #(1, qcheck.map(id, EditInvalid)),
    #(2, qcheck.map2(id, qcheck.bool(), Archive)),
    #(1, qcheck.map2(id, n, Preview)),
    #(4, qcheck.return(Reload)),
  ]
}

fn step(
  fixture: Fixture,
  model: dict.Dict(String, Entry),
  op: Op,
) -> dict.Dict(String, Entry) {
  case op {
    Write(id, file) -> {
      let path = source(fixture, id)
      case file {
        Absent -> {
          let _ = albedo_file.delete(path)
          Nil
        }
        Valid(n) -> write(path, file_text(n))
        Broken -> write(path, "---\nunknown: value\n---\nBroken.")
      }
      dict.insert(model, id, Entry(..entry(model, id), file:))
    }
    Import(id, pre) -> step_import(fixture, model, id, pre)
    Edit(id, n, pre) -> step_edit(fixture, model, id, n, pre)
    EditInvalid(id) -> {
      let resp =
        send(
          fixture,
          http.Put,
          ["items", id],
          header(observed_etag(fixture, id), Proper),
          edit_body(fixture, ""),
        )
      assert resp.status == 400
      model
    }
    Archive(id, stale) -> step_archive(fixture, model, id, stale)
    Preview(id, n) -> {
      let text = "Edit body " <> int.to_string(n) <> "."
      let resp =
        send(
          fixture,
          http.Post,
          ["items", id, "preview"],
          [],
          edit_body(fixture, text),
        )
      assert resp.status == 200
      assert field(resp, "instructions", decode.string) == text
      model
    }
    Reload -> step_reload(fixture, model)
  }
}

fn step_import(
  fixture: Fixture,
  model: dict.Dict(String, Entry),
  id: String,
  pre: Pre,
) -> dict.Dict(String, Entry) {
  let current = entry(model, id)
  let etag = observed_etag(fixture, id)
  let body =
    json.object([
      #("workspace", json.string(fixture.workspace)),
      #("path", json.string(source(fixture, id))),
    ])
  let resp = send(fixture, http.Post, ["import"], header(etag, pre), body)
  case current.file {
    Valid(n) ->
      case admits(current.head, etag, pre) {
        True -> {
          assert resp.status == 200
          let saved = saved(current.head, FromFile(n))
          dict.insert(
            model,
            id,
            Entry(..current, head: Some(saved), baseline: Some(saved.revision)),
          )
        }
        False -> {
          assert resp.status == 412
          model
        }
      }
    Absent | Broken -> {
      assert resp.status == 400
      model
    }
  }
}

fn step_edit(
  fixture: Fixture,
  model: dict.Dict(String, Entry),
  id: String,
  n: Int,
  pre: Pre,
) -> dict.Dict(String, Entry) {
  let current = entry(model, id)
  let etag = observed_etag(fixture, id)
  let resp =
    send(
      fixture,
      http.Put,
      ["items", id],
      header(etag, pre),
      edit_body(fixture, "Edit body " <> int.to_string(n) <> "."),
    )
  case admits(current.head, etag, pre) {
    True -> {
      assert resp.status == 200
      dict.insert(
        model,
        id,
        Entry(..current, head: Some(saved(current.head, FromEdit(n)))),
      )
    }
    False -> {
      assert resp.status == 412
      model
    }
  }
}

fn step_archive(
  fixture: Fixture,
  model: dict.Dict(String, Entry),
  id: String,
  stale: Bool,
) -> dict.Dict(String, Entry) {
  let current = entry(model, id)
  let validator = case stale, observed_etag(fixture, id) {
    False, Some(etag) -> etag
    _, _ -> "\"stale\""
  }
  let resp =
    send_query(
      fixture,
      http.Delete,
      ["items", id],
      [#("if-match", validator)],
      None,
    )
  case current.head {
    Some(Head(archived: False, ..) as head) if !stale -> {
      assert resp.status == 204
      dict.insert(
        model,
        id,
        Entry(..current, head: Some(Head(..head, archived: True))),
      )
    }
    Some(Head(archived: False, ..)) -> {
      assert resp.status == 412
      model
    }
    _ -> {
      assert resp.status == 404
      model
    }
  }
}

fn step_reload(
  fixture: Fixture,
  model: dict.Dict(String, Entry),
) -> dict.Dict(String, Entry) {
  let resp =
    send(
      fixture,
      http.Post,
      ["reload"],
      [],
      json.object([#("workspace", json.string(fixture.workspace))]),
    )
  assert resp.status == 200
  let #(model, expected) = reload_model(fixture, model)
  let names = fn(key, inner) {
    field(resp, key, decode.list(inner)) |> list.sort(string.compare)
  }
  let id_field = decode.at(["id"], decode.string)
  let path_field = decode.at(["path"], decode.string)
  assert #(
      names("imported", id_field),
      names("unchanged", decode.string),
      names("conflicts", id_field),
      names("errors", path_field),
    )
    == expected
  model
}

/// Apply a reload to the model, returning the sorted ids it imports, leaves
/// unchanged and reports in conflict, and the sorted paths it refuses.
fn reload_model(
  fixture: Fixture,
  model: dict.Dict(String, Entry),
) -> #(
  dict.Dict(String, Entry),
  #(List(String), List(String), List(String), List(String)),
) {
  list.fold(ids_domain, #(model, #([], [], [], [])), fn(acc, id) {
    let #(model, #(imported, unchanged, conflicts, errors)) = acc
    let current = entry(model, id)
    case current.file, current.head {
      Absent, _ -> acc
      Broken, _ -> #(
        model,
        #(imported, unchanged, conflicts, [source(fixture, id), ..errors]),
      )
      Valid(_), Some(Head(archived: True, ..)) -> #(
        model,
        #(imported, [id, ..unchanged], conflicts, errors),
      )
      Valid(n), head -> {
        let follows = case head {
          None -> True
          Some(head) -> current.baseline == Some(head.revision)
        }
        let same = case head {
          Some(head) -> head.content == FromFile(n)
          None -> False
        }
        case follows, same {
          False, _ -> #(
            model,
            #(imported, unchanged, [id, ..conflicts], errors),
          )
          True, True -> #(
            model,
            #(imported, [id, ..unchanged], conflicts, errors),
          )
          True, False -> {
            let saved = saved(head, FromFile(n))
            #(
              dict.insert(
                model,
                id,
                Entry(
                  ..current,
                  head: Some(saved),
                  baseline: Some(saved.revision),
                ),
              ),
              #([id, ..imported], unchanged, conflicts, errors),
            )
          }
        }
      }
    }
  })
  |> fn(result) {
    let #(model, #(a, b, c, d)) = result
    let sort = list.sort(_, string.compare)
    #(model, #(sort(a), sort(b), sort(c), sort(d)))
  }
}

/// The head after a successful save of `content`: unchanged when a live
/// head already holds it, otherwise the next revision, live.
fn saved(head: Option(Head), content: Content) -> Head {
  case head {
    Some(Head(archived: False, content: held, ..) as head) if held == content ->
      head
    Some(head) -> Head(head.revision + 1, content, False)
    None -> Head(1, content, False)
  }
}

/// Whether the service's precondition admits the request `header` builds.
fn admits(head: Option(Head), etag: Option(String), pre: Pre) -> Bool {
  let live = case head {
    Some(Head(archived: False, ..)) -> True
    _ -> False
  }
  case pre, etag {
    Stale, _ -> False
    ForceCreate, _ -> !live
    Proper, Some(_) -> live
    Proper, None -> !live
  }
}

fn header(etag: Option(String), pre: Pre) -> List(#(String, String)) {
  case pre, etag {
    Stale, _ -> [#("if-match", "\"stale\"")]
    Proper, Some(etag) -> [#("if-match", etag)]
    Proper, None | ForceCreate, _ -> [#("if-none-match", "*")]
  }
}

/// After every step, each persona reads back as the model's live head, and
/// an archived or missing one is absent.
fn check(fixture: Fixture, model: dict.Dict(String, Entry), op: Op) -> Nil {
  list.each(ids_domain, fn(id) {
    let resp = get(fixture, id)
    case entry(model, id).head {
      Some(Head(revision, content, False)) -> {
        assert resp.status == 200
        assert #(
            field(resp, "revision", decode.int),
            field(resp, "instructions", decode.string),
          )
          == #(revision, instructions(content))
          as string.inspect(op)
      }
      _ -> {
        assert resp.status == 404 as string.inspect(op)
      }
    }
  })
}

fn instructions(content: Content) -> String {
  case content {
    FromFile(n) -> "File body " <> int.to_string(n) <> "."
    FromEdit(n) -> "Edit body " <> int.to_string(n) <> "."
  }
}

fn file_text(n: Int) -> String {
  "---\nname: File Guide\n---\nFile body " <> int.to_string(n) <> "."
}

fn observed_etag(fixture: Fixture, id: String) -> Option(String) {
  let resp = get(fixture, id)
  case resp.status, response.get_header(resp, "etag") {
    200, Ok(etag) -> Some(etag)
    _, _ -> None
  }
}

fn get(fixture: Fixture, id: String) -> response.Response(mist.ResponseData) {
  send_query(fixture, http.Get, ["items", id], [], None)
}

/// Reload refuses a scan of more than 200 source files before importing any
/// of them.
pub fn reload_refuses_an_oversized_scan_before_importing_test() -> Nil {
  use fixture <- with_fixture
  list.index_map(list.repeat(Nil, 201), fn(_, index) {
    write(source(fixture, "bounded-" <> int.to_string(index)), "Candidate.")
  })
  let resp =
    send(
      fixture,
      http.Post,
      ["reload"],
      [],
      json.object([#("workspace", json.string(fixture.workspace))]),
    )
  assert resp.status == 400
  assert get(fixture, "bounded-0").status == 404
}

/// The personal scope is this daemon's home, and a workspace reload reads
/// it beside the workspace's own directory, each into its own scope.
pub fn reload_reads_the_daemon_home_and_the_workspace_scopes_test() -> Nil {
  use fixture <- with_fixture
  write(
    albedo_file.join_all([fixture.daemon.home, "personas", "scope.md"]),
    "Personal instructions.",
  )
  write(source(fixture, "scope"), "Workspace instructions.")
  let resp =
    send(
      fixture,
      http.Post,
      ["reload"],
      [],
      json.object([#("workspace", json.string(fixture.workspace))]),
    )
  assert resp.status == 200
  let scopes =
    field(
      resp,
      "imported",
      decode.list(decode.at(["workspace"], decode.string)),
    )
    |> list.sort(string.compare)
  assert scopes == list.sort(["", fixture.workspace], string.compare)
  assert field(get(fixture, "scope"), "instructions", decode.string)
    == "Workspace instructions."
  let personal =
    send_query(
      fixture,
      http.Get,
      ["items", "scope"],
      [],
      Some([#("workspace", "")]),
    )
  assert field(personal, "instructions", decode.string)
    == "Personal instructions."
}

pub fn persona_writes_require_one_valid_condition_test() -> Nil {
  use fixture <- with_fixture
  let put = fn(headers) {
    let response =
      send(
        fixture,
        http.Put,
        ["items", "guide"],
        headers,
        edit_body(fixture, "Body."),
      )
    #(response.status, field(response, "code", decode.string))
  }
  assert put([]) == #(428, "precondition_required")
  assert put([#("if-none-match", "other")]) == #(400, "invalid_request")
  assert put([#("if-match", "unquoted")]) == #(400, "invalid_request")
  assert put([#("if-match", "\"old\""), #("if-none-match", "*")])
    == #(400, "invalid_request")
  assert get(fixture, "guide").status == 404
}

/// Includes compose in their listed order before the persona's own body.
pub fn includes_compose_in_order_before_the_body_test() -> Nil {
  use fixture <- with_fixture
  let blocks = albedo_file.join(fixture.workspace, ".albedo/persona-blocks")
  write(albedo_file.join(blocks, "first.md"), "First.")
  write(albedo_file.join(blocks, "second.md"), "Second.")
  write(
    source(fixture, "ordered"),
    "---\nincludes: [../persona-blocks/second.md, ../persona-blocks/first.md]\n---\nBody.",
  )
  let resp =
    send(
      fixture,
      http.Post,
      ["import"],
      [#("if-none-match", "*")],
      json.object([
        #("workspace", json.string(fixture.workspace)),
        #("path", json.string(source(fixture, "ordered"))),
      ]),
    )
  assert resp.status == 200
  assert field(resp, "instructions", decode.string)
    == "Second.\n\nFirst.\n\nBody."
}

/// A catalog written before file baselines existed: schema initialisation
/// gives a file-imported head (one stored without `includes`) a baseline at
/// its current revision, so a later reload imports its changed file, while
/// an editor head keeps none and its file stays a conflict.
pub fn legacy_file_heads_gain_a_baseline_and_editor_heads_do_not_test() -> Nil {
  use fixture <- with_fixture
  let legacy = fn(id, includes) {
    json.object([
      #("id", json.string(id)),
      #("revision", json.int(1)),
      #("name", json.string(id)),
      #("description", json.string("")),
      #("workspace", json.string(fixture.workspace)),
      #("model", json.null()),
      #("effort", json.null()),
      #("source", json.string(source(fixture, id))),
      #("instructions", json.string("Stored.")),
      #("archived", json.bool(False)),
      ..includes
    ])
    |> json.to_string
  }
  let assert Ok(Nil) =
    storage.query(fixture.daemon.storage, fn(db) {
      let row = fn(id, definition) {
        let assert Ok(Nil) =
          ledger_sql.insert_definition(
            db:,
            workspace: fixture.workspace,
            id:,
            revision: 1,
            definition:,
            metadata: "{}",
          )
        let assert Ok(Nil) =
          ledger_sql.upsert_head(
            db:,
            workspace: fixture.workspace,
            id:,
            revision: 1,
          )
        Nil
      }
      row("legacy", legacy("legacy", []))
      row(
        "editor",
        legacy("editor", [#("includes", json.array([], json.string))]),
      )
      albedo_sqlite.exec("DELETE FROM persona_file_baselines;", on: db)
    })
  let assert Ok(Nil) =
    storage.query(fixture.daemon.storage, fn(db) {
      ledger_sql.initialise_schema(db:)
    })
  write(source(fixture, "legacy"), "Changed legacy file.")
  write(source(fixture, "editor"), "Independent file.")
  let resp =
    send(
      fixture,
      http.Post,
      ["reload"],
      [],
      json.object([#("workspace", json.string(fixture.workspace))]),
    )
  assert resp.status == 200
  assert field(resp, "imported", decode.list(decode.at(["id"], decode.string)))
    == ["legacy"]
  assert field(resp, "conflicts", decode.list(decode.at(["id"], decode.string)))
    == ["editor"]
  assert field(get(fixture, "legacy"), "instructions", decode.string)
    == "Changed legacy file."
}

// Fixture plumbing.

fn with_fixture(run: fn(Fixture) -> Nil) -> Nil {
  let root = "/tmp/albedo-personas-service-" <> ids.random_hex(16)
  let home = albedo_file.join(root, "home")
  let workspace = albedo_file.join(root, "ws")
  assert albedo_file.ensure_directory(albedo_file.join(home, "personas"))
    == Ok(Nil)
  assert albedo_file.ensure_directory(albedo_file.join(
      workspace,
      ".albedo/personas",
    ))
    == Ok(Nil)
  let assert Ok(ledger_store) =
    store.start(":memory:", ledger_sql.initialise_schema, dummy_tables())
  let fixture =
    Fixture(ledger_store, test_daemon(ledger_store, home), workspace, root)
  run(fixture)
  let _ = store.close(fixture.ledger)
  let _ = albedo_file.delete_tree(fixture.root)
  Nil
}

fn entry(model: dict.Dict(String, Entry), id: String) -> Entry {
  let assert Ok(found) = dict.get(model, id)
  found
}

fn source(fixture: Fixture, id: String) -> String {
  albedo_file.join_all([fixture.workspace, ".albedo/personas", id <> ".md"])
}

fn write(path: String, text: String) -> Nil {
  assert albedo_file.make_parent(path) == Ok(Nil)
  assert albedo_file.write(path, <<text:utf8>>) == Ok(Nil)
}

fn edit_body(fixture: Fixture, body: String) -> json.Json {
  json.object([
    #("workspace", json.string(fixture.workspace)),
    #("name", json.string("Catalog Guide")),
    #("description", json.string("")),
    #("model", json.null()),
    #("effort", json.null()),
    #("body", json.string(body)),
    #("includes", json.array([], json.string)),
  ])
}

fn send(
  fixture: Fixture,
  method: http.Method,
  path: List(String),
  headers: List(#(String, String)),
  body: json.Json,
) -> response.Response(mist.ResponseData) {
  let req =
    request.new()
    |> request.set_method(method)
    |> request.set_header("accept", "application/json")
    |> request.set_header("content-type", "application/json")
    |> request.set_body(bit_array.from_string(json.to_string(body)))
  dispatch(
    fixture,
    path,
    list.fold(headers, req, fn(req, h) { request.set_header(req, h.0, h.1) }),
  )
}

fn send_query(
  fixture: Fixture,
  method: http.Method,
  path: List(String),
  headers: List(#(String, String)),
  query: Option(List(#(String, String))),
) -> response.Response(mist.ResponseData) {
  let req =
    request.new()
    |> request.set_method(method)
    |> request.set_header("accept", "application/json")
    |> request.set_query(
      option.unwrap(query, [#("workspace", fixture.workspace)]),
    )
    |> request.set_body(<<>>)
  dispatch(
    fixture,
    path,
    list.fold(headers, req, fn(req, h) { request.set_header(req, h.0, h.1) }),
  )
}

fn dispatch(
  fixture: Fixture,
  path: List(String),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  http_api.dispatch(service.routes(), fixture.daemon, path, req)
}

fn field(
  resp: response.Response(mist.ResponseData),
  key: String,
  decoder: decode.Decoder(a),
) -> a {
  let assert mist.Bytes(bytes) = resp.body
  let assert Ok(text) = bit_array.to_string(bytes_tree.to_bit_array(bytes))
  let assert Ok(value) = json.parse(text, decode.at([key], decoder))
  value
}

fn test_daemon(
  ledger_store: store.Store,
  home: String,
) -> sdk_extension.Daemon {
  let scoped =
    storage.new(ledger_store, "personas", ledger.tables)
    |> storage.declare(extension.uses)
  sdk_extension.Daemon(
    home,
    test_inbox(),
    unused_upstream,
    fn(_, _) { [] },
    no_efforts,
    fn(_) { fn(_, _) { None } },
    fn(_) { True },
    fn() { Ok([]) },
    fn() { Ok([]) },
    fn() { Error("unused") },
    fn(_, _, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { Ok(None) },
    test_context,
    fn(_) { Error("unused") },
    fn() { Error(Nil) },
    test_jobs(),
    test_hosts(),
    worktree.no_origins(),
    fn(_) { Error("no worktrees") },
    fn(_) { dict.new() },
    fn() { Error("no agent relay") },
    scoped,
  )
}

fn test_inbox() -> input.Inbox {
  input.Inbox(
    initialise: fn(_) { Ok(Nil) },
    post: fn(_, _) { Ok(False) },
    post_in: fn(_, _) { Ok(False) },
    post_image_event_in: fn(_, _) { Ok(False) },
    defer_events_in: fn(_, _, _, _) { Ok(Nil) },
    withdraw: fn(_, _, _) { Ok(False) },
    waiting: fn(_, _, _) { Ok([]) },
  )
}

fn test_context(s: String) -> command.Context {
  command.Context(fn(_) { Ok(command.JsonState(json.null())) }, s, fn() {
    Error(Nil)
  })
}

fn test_jobs() -> kernel.Jobs {
  kernel.Jobs(list: fn(_, _) { Ok([]) }, read: fn(_, _, _, _, _) {
    Error(kernel.Unavailable("unused"))
  })
}

fn test_hosts() -> hosts.Hosts {
  hosts.Hosts(
    observe: fn(t, _) {
      hosts.Observation(t, "unknown", None, None, None, None)
    },
    exists: fn(_, _) { Error(hosts.Warming) },
    workspace: fn(_) { Error(location.Invalid("/missing")) },
  )
}

fn unused_upstream(
  _: String,
  _: String,
  _: String,
) -> Result(sdk_extension.Upstream, String) {
  Error("unused")
}

fn no_efforts(_: a) -> fn(String, String) -> List(b) {
  fn(_, _) { [] }
}

fn dummy_tables() -> core_tables.Tables {
  core_tables.Tables(
    sessions: core_tables.Sessions(
      names: unused_two,
      summaries: unused_two,
      find: unused_two,
      all: unused_one,
      occupied: unused_two,
      standing: unused_two,
      importing: unused_two,
      info: unused_two,
      listing: unused_four,
      acp_marker: unused_two,
      context_use: unused_two,
      prompts_metadata: unused_two,
      prompt_snapshot: unused_two,
      assistant_name: unused_two,
      agent_snapshots: unused_two,
      counts_by_cwd: unused_two,
      in_origins: unused_two,
    ),
    family: core_tables.Family(
      member: unused_two,
      children: unused_two,
      named: unused_three,
      address: unused_two,
      remote: unused_three,
      started_by: unused_two,
      role: unused_two,
      set_role: unused_three,
      verifier: unused_two,
      set_verifier: unused_three,
      peer_closed: unused_two,
    ),
    transcript: core_tables.Transcript(
      snapshot: unused_two,
      source_stats: unused_three,
      latest_user_seq: unused_four,
      rows_before: unused_three,
      seqs: unused_four,
      span: unused_three,
      image_fits: unused_four,
      sources: unused_five,
      conversation_page: unused_four,
      user_payload: unused_three,
      uploads: unused_four,
      newest: unused_three,
      bounds: unused_two,
      window: unused_two,
      candidates: unused_three,
      holding: unused_four,
      payloads: unused_four,
    ),
    mail: core_tables.Mail(
      statuses: unused_two,
      queued: unused_two,
      filed: unused_five,
      unfiled_recipients: unused_two,
      file: unused_three,
      requested: unused_two,
      open_counts: fn(_, _) { Ok([]) },
    ),
    images: core_tables.Images(payload: unused_two, insert: unused_two),
    requests: core_tables.Requests(last_turn: unused_two, outputs: unused_three),
    trace: core_tables.untraced(),
    transfers: core_tables.Transfers(occurrence: unused_four),
  )
}

fn unused_one(_: a) -> Result(value, String) {
  Error("unused")
}

fn unused_two(_: a, _: b) -> Result(value, String) {
  Error("unused")
}

fn unused_three(_: a, _: b, _: c) -> Result(value, String) {
  Error("unused")
}

fn unused_four(_: a, _: b, _: c, _: d) -> Result(value, String) {
  Error("unused")
}

fn unused_five(_: a, _: b, _: c, _: d, _: e) -> Result(value, String) {
  Error("unused")
}
