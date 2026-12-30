//// An artifact's frame address and the bridge script it serves. The
//// defects: an entry path whose reserved characters, spaces or non-ASCII
//// text break the address or decode to another file, folder separators
//// escaped, and the bridge placed inside the head's opening tag (a quoted
//// `>` in an attribute), before the doctype, or anywhere it changes the
//// page's own bytes. Both are pure functions over generated paths and
//// pages.

import albedo_clock
import albedo_ext_artifacts/extension
import albedo_ext_artifacts/frame
import albedo_ext_artifacts/generated/sql/ledger_sql
import albedo_ext_artifacts/ledger
import albedo_ext_artifacts/rpc
import albedo_ext_artifacts/service
import albedo_process/parallel
import albedo_property
import albedo_sdk/command
import albedo_sdk/core_tables
import albedo_sdk/extension as sdk_extension
import albedo_sdk/host
import albedo_sdk/hosts
import albedo_sdk/input
import albedo_sdk/kernel
import albedo_sdk/location
import albedo_sdk/mail
import albedo_sdk/peers
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/worktree
import gleam/bit_array
import gleam/bytes_tree
import gleam/crypto
import gleam/dict
import gleam/dynamic
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/uri
import gleeunit
import mist
import qcheck.{type Generator}

pub fn main() -> Nil {
  gleeunit.main()
}

fn artifact(entry: String) -> ledger.Artifact {
  ledger_sql.ArtifactRow("id", "key", "title", 2, 2, entry, "", "", 0, 0, 0)
}

fn segment() -> Generator(String) {
  let piece =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return(" "),
      qcheck.return("?"),
      qcheck.return("#"),
      qcheck.return("%"),
      qcheck.return("%20"),
      qcheck.return("+"),
      qcheck.return("&"),
      qcheck.return("λ"),
      qcheck.return("🐺"),
      qcheck.return("."),
      qcheck.return("index.html"),
      qcheck.map(qcheck.printable_ascii_codepoint(), fn(point) {
        string.from_utf_codepoints([point])
      }),
    ])
  use pieces <- qcheck.map(qcheck.generic_list(piece, qcheck.bounded_int(1, 4)))
  string.concat(pieces) |> string.replace("/", "_")
}

pub fn an_entry_path_survives_its_address_test() -> Nil {
  use segments <- albedo_property.run(
    500,
    qcheck.generic_list(segment(), qcheck.bounded_int(1, 4)),
  )
  let entry = string.join(segments, "/")
  let version = ledger.Version(1, entry, [], None, 0, 0)
  let address = frame.address(artifact(entry), Some(version))
  let assert Ok(path) = case string.split_once(address, "/frame/id.key/1/") {
    Ok(#("", path)) -> Ok(path)
    _ -> Error(Nil)
  }
  // Folders stay folders, and each decodes back to its own name.
  let decoded =
    string.split(path, "/")
    |> list.map(fn(part) {
      let assert Ok(text) = uri.percent_decode(part)
      text
    })
  assert decoded == segments
  // Nothing a browser or router would read as a query, fragment or space.
  list.each([" ", "?", "#"], fn(raw) {
    assert !string.contains(path, raw)
  })
  assert frame.address(artifact(entry), None) == "/frame/id.key/latest/"
}

/// The worked example: reserved characters in a folder and a file name.
pub fn pinned_address_keeps_reserved_characters_in_the_entry_path_test() -> Nil {
  let entry = "a folder/x?#λ%.html"
  let version = ledger.Version(1, entry, [], None, 0, 0)
  assert frame.address(artifact(entry), Some(version))
    == "/frame/id.key/1/a%20folder/x%3F%23%CE%BB%25.html"
}

type Page {
  Page(
    before: String,
    doctype: Option(String),
    head: Option(String),
    after: String,
  )
}

fn mixed_case(word: String) -> Generator(String) {
  let letters = string.to_graphemes(word)
  use upper <- qcheck.map(qcheck.fixed_length_list_from(
    qcheck.bool(),
    list.length(letters),
  ))
  list.zip(letters, upper)
  |> list.map(fn(pair) {
    case pair.1 {
      True -> string.uppercase(pair.0)
      False -> pair.0
    }
  })
  |> string.concat
}

fn attribute() -> Generator(String) {
  qcheck.from_generators(qcheck.return(""), [
    qcheck.return(" lang=en"),
    qcheck.return(" data-a='>'"),
    qcheck.return(" data-b=\">\""),
    qcheck.return(" data-c=\"'>'\""),
    qcheck.return("\n data-d='\">\"'"),
    qcheck.return("\tprofile=x"),
  ])
}

fn page() -> Generator(Page) {
  let space =
    qcheck.from_generators(qcheck.return(""), [
      qcheck.return("  \n"),
      qcheck.return("\u{FEFF}"),
      qcheck.return("\u{FEFF}\t"),
    ])
  use before <- qcheck.bind(space)
  use doctype <- qcheck.bind(
    qcheck.from_generators(qcheck.return(None), [
      qcheck.map(mixed_case("doctype"), fn(word) {
        Some("<!" <> word <> " html>")
      }),
      qcheck.return(Some("<!DOCTYPE html PUBLIC \"a>b\">")),
    ]),
  )
  use head <- qcheck.bind(
    qcheck.from_generators(qcheck.return(None), [
      {
        use word <- qcheck.bind(mixed_case("head"))
        use attributes <- qcheck.map(qcheck.generic_list(
          attribute(),
          qcheck.bounded_int(0, 3),
        ))
        Some("<" <> word <> string.concat(attributes) <> ">")
      },
    ]),
  )
  use after <- qcheck.map(
    qcheck.from_generators(qcheck.return(""), [
      qcheck.return("<title>t</title></head><body>é</body>"),
      qcheck.return("<header>x</header>"),
      qcheck.return("<p>héad > <hea d></p>"),
    ]),
  )
  Page(before, doctype, head, after)
}

pub fn the_bridge_follows_the_head_opening_tag_and_changes_nothing_else_test() -> Nil {
  use page <- albedo_property.run(500, page())
  let doctype = option.unwrap(page.doctype, "")
  // Before the head: on the html element, which may hold a `<header>`-like
  // tag only after the head.
  let prefix = case page.head {
    Some(head) -> page.before <> doctype <> "<html>" <> head
    None -> page.before <> doctype
  }
  let html = prefix <> page.after
  let injected =
    frame.inject(
      <<html:utf8>>,
      "/* bridge */",
      artifact("i.html"),
      1,
      False,
      "{}",
    )
  // The script sits right after the head's opening tag, or after the
  // doctype when there is no head, or first of all.
  let at = case page.head, page.doctype {
    Some(_), _ -> string.code_unit_size(prefix)
    None, Some(_) -> string.code_unit_size(page.before <> doctype)
    None, None -> 0
  }
  let assert Ok(start) = bit_array.slice(injected, 0, at)
  assert start == <<html:utf8>> |> slice(0, at)
  let assert Ok(rest) =
    bit_array.slice(injected, at, bit_array.byte_size(injected) - at)
  let assert Ok(rest) = bit_array.to_string(rest)
  assert string.starts_with(rest, "<script>window.__albedo=")
  let assert Ok(#(_, tail)) = string.split_once(rest, "\n</script>")
  assert <<start:bits, tail:utf8>> == <<html:utf8>>
}

fn slice(bytes: BitArray, from: Int, size: Int) -> BitArray {
  let assert Ok(part) = bit_array.slice(bytes, from, size)
  part
}

/// The worked example: quoted `>` in the head's attributes.
pub fn bridge_follows_the_whole_head_opening_tag_test() -> Nil {
  let opening = "<!doctype html><html><head data-single='>' data-double=\">\">"
  let page = opening <> "<script>window.example=1</script></head></html>"
  let assert Ok(injected) =
    frame.inject(
      <<page:utf8>>,
      "/* bridge */",
      artifact("i.html"),
      1,
      False,
      "{}",
    )
    |> bit_array.to_string
  assert string.starts_with(injected, opening <> "<script>window.__albedo=")
}

@external(erlang, "erlang", "put")
fn pd_put(key: String, value: a) -> a

@external(erlang, "erlang", "get")
fn pd_get(key: String) -> List(#(List(String), List(String), Bool))

@external(erlang, "erlang", "erase")
fn pd_erase(key: String) -> a

fn reset_invalidations() -> Nil {
  let _ = pd_erase("artifacts_test_invalidations")
  let _ = pd_put("artifacts_test_invalidations", [])
  Nil
}

fn push_invalidation(
  urls: List(String),
  sessions: List(String),
  dirty: Bool,
) -> Nil {
  let prev = pd_get("artifacts_test_invalidations")
  let _ =
    pd_put("artifacts_test_invalidations", [#(urls, sessions, dirty), ..prev])
  Nil
}

fn take_invalidations() -> List(#(List(String), List(String), Bool)) {
  let items = list.reverse(pd_get("artifacts_test_invalidations"))
  reset_invalidations()
  items
}

fn dummy_tables() -> core_tables.Tables {
  core_tables.Tables(
    sessions: core_tables.Sessions(
      names: fn(_, _) { Ok([]) },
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

fn unused_one(_a: a) -> Result(value, String) {
  Error("unused")
}

fn unused_two(_a: a, _b: b) -> Result(value, String) {
  Error("unused")
}

fn unused_three(_a: a, _b: b, _c: c) -> Result(value, String) {
  Error("unused")
}

fn unused_four(_a: a, _b: b, _c: c, _d: d) -> Result(value, String) {
  Error("unused")
}

fn unused_five(_a: a, _b: b, _c: c, _d: d, _e: e) -> Result(value, String) {
  Error("unused")
}

fn test_daemon(ledger_store: store.Store) -> sdk_extension.Daemon {
  let scoped =
    storage.new(ledger_store, "artifacts", ledger.tables)
    |> storage.declare(extension.uses)
  sdk_extension.Daemon(
    "/tmp",
    test_inbox(),
    unused_three,
    fn(_, _) { [] },
    fn(_) { no_efforts },
    fn(_) { fn(_, _) { None } },
    fn(_) { True },
    fn() { Ok([]) },
    fn() { Ok([]) },
    fn() { Error("unused") },
    push_invalidation,
    fn(_, _) { Nil },
    fn(_) { Ok(None) },
    test_command_context,
    unused_one,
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

fn test_hosts() -> hosts.Hosts {
  hosts.Hosts(
    observe: fn(t, _) {
      hosts.Observation(t, "unknown", None, None, None, None)
    },
    exists: fn(_, _) { Error(hosts.Warming) },
    workspace: fn(_) { Error(location.Invalid("/missing")) },
  )
}

fn test_jobs() -> kernel.Jobs {
  kernel.Jobs(list: fn(_, _) { Ok([]) }, read: fn(_, _, _, _, _) {
    Error(kernel.Unavailable("unused"))
  })
}

fn test_command_context(s: String) -> command.Context {
  command.Context(fn(_) { Ok(command.JsonState(json.null())) }, s, fn() {
    Error(Nil)
  })
}

fn no_efforts(_profile: String, _model: String) -> List(effort) {
  []
}

fn expired_token(secret: String, binding: String) -> String {
  let payload =
    json.object([
      #("binding", json.string(binding)),
      #("expires", json.int(0)),
      #("state", json.string("1:art")),
    ])
    |> json.to_string
  let encoded = bit_array.base64_url_encode(<<payload:utf8>>, False)
  let mac = crypto.hmac(<<encoded:utf8>>, crypto.Sha256, <<secret:utf8>>)
  encoded <> "." <> bit_array.base64_url_encode(mac, False)
}

fn body_text(resp: response.Response(mist.ResponseData)) -> String {
  let assert mist.Bytes(bytes) = resp.body
  let assert Ok(text) = bit_array.to_string(bytes_tree.to_bit_array(bytes))
  text
}

/// The host context of a cell in session `sess-1`.
fn rpc_context(daemon: sdk_extension.Daemon) -> host.Context {
  host.Context(
    inbox: daemon.inbox,
    letters: mail.Letters(
      owed_requesters: unused_two,
      owes_reply: unused_three,
      crossed: unused_three,
      open_json: unused_two,
    ),
    session: "sess-1",
    workspace: "/tmp/ws",
    searches: [],
    finders: fn() { Error("unused") },
    worktrees: worktree.Worktrees(
      create: unused_two,
      create_for_agent: unused_four,
      attach_session: unused_three,
      get: unused_three,
      for_session: fn(_, _, _) { None },
      list: unused_four,
      remove: unused_four,
      running_occupant: fn(_, _) { None },
      for_sessions: fn(_, _) { dict.new() },
    ),
    imagegens: [],
    progress: fn(_) { Nil },
    read_shell_output: unused_three,
    send_mail: unused_three,
    ask_moved: unused_three,
    correspondents: unused_two,
    session_state: daemon.session_state("sess-1"),
    control: unused_one,
    stage_media: unused_two,
    kernel_resources: kernel.Resources(recorded: unused_one),
    origins: worktree.no_origins(),
    peers: peers.empty(),
    invalidate: push_invalidation,
    storage: daemon.storage,
    intake_port: fn() { Error(Nil) },
  )
}

pub fn service_routes_dispatch_contract_and_invalidate_test() -> Nil {
  reset_invalidations()
  let assert Ok(ledger_store) =
    store.start(":memory:", ledger_sql.initialise_schema, dummy_tables())
  let daemon = test_daemon(ledger_store)

  // Save an artifact via rpc.handle and assert invalidate fires
  let html = <<"<!doctype html><p>hi</p>":utf8>>
  let data = <<"hello":utf8>>
  let hash =
    crypto.hash(crypto.Sha256, html)
    |> bit_array.base16_encode
    |> string.lowercase
  let data_hash =
    crypto.hash(crypto.Sha256, data)
    |> bit_array.base16_encode
    |> string.lowercase
  let assert Ok(_) = ledger.put(daemon.storage, hash, html)
  let assert Ok(_) = ledger.put(daemon.storage, data_hash, data)
  let ctx = rpc_context(daemon)
  let args =
    dynamic.properties([
      #(dynamic.string("title"), dynamic.string("demo")),
      #(dynamic.string("entry"), dynamic.string("index.html")),
      #(
        dynamic.string("files"),
        dynamic.list([
          dynamic.properties([
            #(dynamic.string("path"), dynamic.string("index.html")),
            #(dynamic.string("hash"), dynamic.string(hash)),
            #(dynamic.string("size"), dynamic.int(bit_array.byte_size(html))),
          ]),
          dynamic.properties([
            #(dynamic.string("path"), dynamic.string("data.txt")),
            #(dynamic.string("hash"), dynamic.string(data_hash)),
            #(dynamic.string("size"), dynamic.int(bit_array.byte_size(data))),
          ]),
        ]),
      ),
    ])
  let assert Ok(_) = rpc.handle(ctx, "artifacts.save", args)
  let assert [#(rpc_urls, ["sess-1"], True)] = take_invalidations()
  assert list.contains(rpc_urls, "/extensions/artifacts/items")

  // Fetch the created item to get its id and key
  let list_req =
    request.new() |> request.set_method(http.Get) |> request.set_body(<<>>)
  let list_resp = service.dispatch(daemon, ["items"], list_req)
  assert list_resp.status == 200
  let text = body_text(list_resp)
  let assert Ok(#(_, after_id)) = string.split_once(text, "\"id\":\"")
  let assert Ok(#(id, after_key)) = string.split_once(after_id, "\"")
  let assert Ok(#(_, after_k)) = string.split_once(after_key, "\"key\":\"")
  let assert Ok(#(key, _)) = string.split_once(after_k, "\"")
  let id_key = #(id, key)
  let cap = id_key.0 <> "." <> id_key.1

  // 404 on unknown route
  let not_found_resp =
    service.dispatch(
      daemon,
      ["unknown"],
      request.new() |> request.set_method(http.Get) |> request.set_body(<<>>),
    )
  assert not_found_resp.status == 404

  // 405 + Allow on known path wrong method
  let bad_method_resp =
    service.dispatch(
      daemon,
      ["items"],
      request.new() |> request.set_method(http.Post) |> request.set_body(<<>>),
    )
  assert bad_method_resp.status == 405
  assert response.get_header(bad_method_resp, "allow") == Ok("GET")

  // limit=0 -> 400
  let zero_limit_resp =
    service.dispatch(
      daemon,
      ["items"],
      request.new()
        |> request.set_method(http.Get)
        |> request.set_query([#("limit", "0")])
        |> request.set_body(<<>>),
    )
  assert zero_limit_resp.status == 400

  // Expired continuation token -> 400 continuation_expired
  let expired_resp =
    service.dispatch(
      daemon,
      ["items"],
      request.new()
        |> request.set_method(http.Get)
        |> request.set_query([
          #("next", expired_token(daemon.home, "artifacts")),
        ])
        |> request.set_body(<<>>),
    )
  assert expired_resp.status == 400
  assert string.contains(body_text(expired_resp), "continuation_expired")

  // The literal `.albedo/state` route names the resource, not the asset
  // wildcard that also matches it: a read is 405, allowing only POST.
  list.each([http.Get, http.Put], fn(method) {
    let resp =
      service.dispatch(
        daemon,
        ["frame", cap, "1", ".albedo", "state"],
        request.new() |> request.set_method(method) |> request.set_body(<<>>),
      )
    assert resp.status == 405
    assert response.get_header(resp, "allow") == Ok("POST")
  })

  // POST .albedo/state with text/plain;charset=UTF-8 -> 204 and invalidate
  let state_resp =
    service.dispatch(
      daemon,
      ["frame", cap, "1", ".albedo", "state"],
      request.new()
        |> request.set_method(http.Post)
        |> request.set_header("content-type", "text/plain;charset=UTF-8")
        |> request.set_body(<<"{\"k\":\"v\"}":utf8>>),
    )
  assert state_resp.status == 204
  assert list.length(take_invalidations()) == 1

  // POST .albedo/state with text/html -> 415
  let bad_ct_resp =
    service.dispatch(
      daemon,
      ["frame", cap, "1", ".albedo", "state"],
      request.new()
        |> request.set_method(http.Post)
        |> request.set_header("content-type", "text/html")
        |> request.set_body(<<"{\"k\":\"v\"}":utf8>>),
    )
  assert bad_ct_resp.status == 415

  // A paired frame loaded before its transport labelled saves posts none.
  let untyped_resp =
    service.dispatch(
      daemon,
      ["frame", cap, "1", ".albedo", "state"],
      request.new()
        |> request.set_method(http.Post)
        |> request.set_body(<<"{\"k\":\"w\"}":utf8>>),
    )
  assert untyped_resp.status == 204
  assert list.length(take_invalidations()) == 1

  // POST .albedo/errors with text/plain;charset=UTF-8 -> 204 and invalidate; unknown field -> 400
  let err_resp =
    service.dispatch(
      daemon,
      ["frame", cap, "1", ".albedo", "errors"],
      request.new()
        |> request.set_method(http.Post)
        |> request.set_header("content-type", "text/plain;charset=UTF-8")
        |> request.set_body(<<"{\"message\":\"boom\",\"line\":3}":utf8>>),
    )
  assert err_resp.status == 204
  assert list.length(take_invalidations()) == 1
  let bad_err_resp =
    service.dispatch(
      daemon,
      ["frame", cap, "1", ".albedo", "errors"],
      request.new()
        |> request.set_method(http.Post)
        |> request.set_header("content-type", "application/json")
        |> request.set_body(<<"{\"message\":\"boom\",\"extra\":1}":utf8>>),
    )
  assert bad_err_resp.status == 400

  // HEAD answers as GET does. The server drops the body itself, so the
  // handler keeps it for the server to measure into content-length.
  let get_resp =
    service.dispatch(
      daemon,
      ["frame", cap, "1", "data.txt"],
      request.new() |> request.set_method(http.Get) |> request.set_body(<<>>),
    )
  let head_resp =
    service.dispatch(
      daemon,
      ["frame", cap, "1", "data.txt"],
      request.new() |> request.set_method(http.Head) |> request.set_body(<<>>),
    )
  assert get_resp.status == 200
  assert body_text(get_resp) == "hello"
  assert head_resp.status == 200
  assert response.get_header(head_resp, "etag")
    == response.get_header(get_resp, "etag")
  assert body_text(head_resp) == body_text(get_resp)

  // A cache-busting query does not change which file an address names.
  list.each([http.Get, http.Head], fn(method) {
    let resp =
      service.dispatch(
        daemon,
        ["frame", cap, "1", "data.txt"],
        request.new()
          |> request.set_method(method)
          |> request.set_query([#("v", "2")])
          |> request.set_body(<<>>),
      )
    assert resp.status == 200
    assert body_text(resp) == "hello"
  })

  // DELETE /items/:id returns 204 and emits invalidate
  let del_resp =
    service.dispatch(
      daemon,
      ["items", id_key.0],
      request.new() |> request.set_method(http.Delete) |> request.set_body(<<>>),
    )
  assert del_resp.status == 204
  assert list.length(take_invalidations()) == 1

  assert store.close(ledger_store) == Ok(Nil)
}

/// Saves `files` as a new artifact (`id` None) or a new version of `id`, as
/// the Python module does after uploading them, and returns the id.
fn save_files(
  daemon: sdk_extension.Daemon,
  id: Option(String),
  files: List(#(String, String)),
) -> String {
  let manifest =
    list.map(files, fn(file) {
      let data = <<{ file.1 }:utf8>>
      let hash =
        crypto.hash(crypto.Sha256, data)
        |> bit_array.base16_encode
        |> string.lowercase
      let assert Ok(_) = ledger.put(daemon.storage, hash, data)
      dynamic.properties([
        #(dynamic.string("path"), dynamic.string(file.0)),
        #(dynamic.string("hash"), dynamic.string(hash)),
        #(dynamic.string("size"), dynamic.int(bit_array.byte_size(data))),
      ])
    })
  let named = case id {
    Some(id) -> [#(dynamic.string("id"), dynamic.string(id))]
    None -> [
      #(dynamic.string("title"), dynamic.string("counter")),
      #(dynamic.string("entry"), dynamic.string("index.html")),
    ]
  }
  let args =
    dynamic.properties([
      #(dynamic.string("files"), dynamic.list(manifest)),
      ..named
    ])
  let assert Ok(saved) = rpc.handle(rpc_context(daemon), "artifacts.save", args)
  let assert Ok(#(_, after_id)) =
    string.split_once(json.to_string(saved), "\"id\":\"")
  let assert Ok(#(saved_id, _)) = string.split_once(after_id, "\"")
  saved_id
}

fn get(
  daemon: sdk_extension.Daemon,
  path: List(String),
  query: List(#(String, String)),
  headers: List(#(String, String)),
) -> response.Response(mist.ResponseData) {
  let req =
    list.fold(
      headers,
      request.new()
        |> request.set_method(http.Get)
        |> request.set_query(query)
        |> request.set_body(<<>>),
      fn(req, header) { request.set_header(req, header.0, header.1) },
    )
  service.dispatch(daemon, path, req)
}

/// `latest/` names whatever the newest version holds, so its files are
/// revalidated while a numbered version's keep for good; a tab asking for a
/// version past the one it shows is answered once the agent saves one, and at
/// once when one exists already; a file a browser cannot put in a path is
/// read by name.
pub fn latest_follows_the_newest_version_test() -> Nil {
  reset_invalidations()
  let assert Ok(ledger_store) =
    store.start(":memory:", ledger_sql.initialise_schema, dummy_tables())
  let daemon = test_daemon(ledger_store)
  let id =
    save_files(daemon, None, [#("index.html", "<p>one</p>"), #("app.js", "1")])
  let assert Ok(found) = ledger.get(daemon.storage, id)
  let cap = id <> "." <> found.key
  let latest = get(daemon, ["frame", cap, "latest", "app.js"], [], [])
  assert #(latest.status, body_text(latest)) == #(200, "1")
  assert response.get_header(latest, "cache-control") == Ok("no-cache")
  let assert Ok(etag) = response.get_header(latest, "etag")
  let fresh =
    get(daemon, ["frame", cap, "latest", "app.js"], [], [
      #("if-none-match", etag),
    ])
  assert fresh.status == 304
  let pinned = get(daemon, ["frame", cap, "1", "app.js"], [], [])
  let assert Ok(cache) = response.get_header(pinned, "cache-control")
  assert string.contains(cache, "immutable")
  let bare = get(daemon, ["frame", cap, "latest"], [], [])
  assert #(bare.status, response.get_header(bare, "location"))
    == #(302, Ok("latest/"))

  let version = ["frame", cap, "1", ".albedo", "version"]
  let started = albedo_clock.monotonic_ms()
  let assert [Ok(waited), Ok(_)] =
    parallel.map([True, False], 2, fn(waiter) {
      case waiter {
        True -> Ok(body_text(get(daemon, version, [#("after", "1")], [])))
        False -> {
          albedo_clock.sleep(300)
          Ok(
            save_files(daemon, Some(id), [
              #("index.html", "<p>two</p>"),
              #("app.js", "2"),
            ]),
          )
        }
      }
    })
  assert waited == "{\"version\":2}"
  assert albedo_clock.monotonic_ms() - started < 10_000
  assert body_text(get(daemon, version, [#("after", "1")], []))
    == "{\"version\":2}"
  assert body_text(get(daemon, ["frame", cap, "latest", "app.js"], [], []))
    == "2"
  assert body_text(get(daemon, ["frame", cap, "1", "app.js"], [], [])) == "1"

  let selector = ["frame", cap, "1", ".albedo", "file"]
  let query = [#("raw", "true"), #("name", "index.html")]
  let raw = get(daemon, selector, query, [])
  assert #(raw.status, body_text(raw)) == #(200, "<p>one</p>")
  assert response.get_header(raw, "content-type")
    == Ok("application/octet-stream")
  assert response.get_header(raw, "content-disposition") == Ok("attachment")
  assert response.get_header(raw, "x-content-type-options") == Ok("nosniff")
  assert response.get_header(raw, "cache-control") == Ok("no-store")
  let bad = ["frame", id <> ".wrong", "1", ".albedo", "file"]
  assert get(daemon, bad, query, []).status == 404
  assert get(daemon, selector, [#("raw", "true"), ..query], []).status == 400

  let odd = "50% off/a?b#c.txt"
  let _ =
    save_files(daemon, Some(id), [#("index.html", "<p>3</p>"), #(odd, "odd")])
  let named =
    get(daemon, ["frame", cap, "3", ".albedo", "file"], [#("name", odd)], [])
  assert #(named.status, body_text(named)) == #(200, "odd")
  let missing =
    get(
      daemon,
      ["frame", cap, "3", ".albedo", "file"],
      [#("name", "app.js")],
      [],
    )
  assert missing.status == 404
  assert store.close(ledger_store) == Ok(Nil)
}
