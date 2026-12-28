import albedo_bytes/ids
import albedo_clock
import albedo_ext_honcho/client
import albedo_ext_honcho/config
import albedo_ext_honcho/delivery
import albedo_ext_honcho/discord
import albedo_ext_honcho/generated/sql/discord_sql
import albedo_ext_honcho/generated/sql/ledger_sql as sql
import albedo_ext_honcho/ledger
import albedo_ext_honcho/oauth
import albedo_ext_honcho/worker
import albedo_file
import albedo_sdk/capabilities
import albedo_sdk/capability
import albedo_sdk/conversation_text
import albedo_sdk/core_tables
import albedo_sdk/credentials
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/hook
import albedo_sdk/hosts
import albedo_sdk/input
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/location
import albedo_sdk/mail
import albedo_sdk/peers
import albedo_sdk/selection
import albedo_sdk/session_info.{type Standing, Standing}
import albedo_sdk/settings_documents
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sdk/worktree
import albedo_sqlite
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import honcho_test_support
import sqlight

type Socket

type SocketOption {
  Binary
  Active(Bool)
  Packet(Atom)
  Reuseaddr(Bool)
  Ip(#(Int, Int, Int, Int))
}

@external(erlang, "gen_tcp", "listen")
fn tcp_listen(port: Int, options: List(SocketOption)) -> Result(Socket, Dynamic)

@external(erlang, "inet", "sockname")
fn sockname(socket: Socket) -> Result(#(Dynamic, Int), Dynamic)

@external(erlang, "gen_tcp", "accept")
fn tcp_accept(listener: Socket, timeout_ms: Int) -> Result(Socket, Dynamic)

@external(erlang, "gen_tcp", "recv")
fn tcp_recv(
  socket: Socket,
  length: Int,
  timeout_ms: Int,
) -> Result(BitArray, Dynamic)

@external(erlang, "gen_tcp", "send")
fn tcp_send(socket: Socket, bytes: BitArray) -> Dynamic

@external(erlang, "gen_tcp", "close")
fn tcp_close(socket: Socket) -> Dynamic

@external(erlang, "os", "getenv")
fn os_getenv(name: Charlist) -> Dynamic

@external(erlang, "os", "putenv")
fn os_putenv(name: Charlist, value: Charlist) -> Bool

@external(erlang, "os", "unsetenv")
fn os_unsetenv(name: Charlist) -> Bool

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

fn finally(run: fn() -> a, cleanup: fn() -> Nil) -> a {
  let reply = process.new_subject()
  let pid = process.spawn_unlinked(fn() { process.send(reply, run()) })
  let mon = process.monitor(pid)
  let outcome =
    process.new_selector()
    |> process.select_map(reply, Ok)
    |> process.select_specific_monitor(mon, fn(_) { Error(Nil) })
    |> process.selector_receive_forever
  process.demonitor_process(mon)
  cleanup()
  case outcome {
    Ok(value) -> value
    Error(Nil) -> panic as "test body panicked"
  }
}

fn with_scratch_home(run: fn(String) -> a) -> a {
  let home = "/tmp/albedo-honcho-test-" <> ids.random_hex(8)
  let assert Ok(_) =
    albedo_file.write_private(home <> "/creds.json", <<"{}\n":utf8>>)
  let key = charlist.from_string("ALBEDO_HOME")
  let prev = os_getenv(key)
  let _ = os_putenv(key, charlist.from_string(home))
  finally(fn() { run(home) }, fn() {
    case prev == atom.to_dynamic(atom.create("false")) {
      True -> {
        let _ = os_unsetenv(key)
        Nil
      }
      False -> {
        let prev_str =
          decode.run(prev, decode.dynamic)
          |> result.map(coerce_charlist)
          |> result.unwrap(charlist.from_string(""))
        let _ = os_putenv(key, prev_str)
        Nil
      }
    }
    let _ = del_dir_r(home)
    Nil
  })
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce_charlist(value: Dynamic) -> Charlist

pub fn start_http_server(
  handler: fn(String, String) -> #(Int, String),
) -> #(String, fn() -> Nil) {
  let assert Ok(listener) =
    tcp_listen(0, [
      Binary,
      Active(False),
      Packet(atom.create("raw")),
      Reuseaddr(True),
      Ip(#(127, 0, 0, 1)),
    ])
  let assert Ok(#(_, port)) = sockname(listener)
  let server_pid =
    process.spawn_unlinked(fn() { accept_loop(listener, handler) })
  let stop = fn() {
    let _ = tcp_close(listener)
    process.kill(server_pid)
    Nil
  }
  #("http://127.0.0.1:" <> int.to_string(port), stop)
}

fn accept_loop(
  listener: Socket,
  handler: fn(String, String) -> #(Int, String),
) -> Nil {
  case tcp_accept(listener, 500) {
    Ok(sock) -> {
      let _ =
        process.spawn_unlinked(fn() {
          finally(fn() { handle_socket(sock, handler) }, fn() {
            let _ = tcp_close(sock)
            Nil
          })
        })
      accept_loop(listener, handler)
    }
    Error(reason) ->
      case reason == atom.to_dynamic(atom.create("timeout")) {
        True -> accept_loop(listener, handler)
        False -> Nil
      }
  }
}

fn handle_socket(
  sock: Socket,
  handler: fn(String, String) -> #(Int, String),
) -> Nil {
  case read_http_request(sock, "") {
    Error(Nil) -> Nil
    Ok(#(path, body)) -> {
      let #(status, resp_body) = handler(path, body)
      let reason = case status {
        200 -> "OK"
        400 -> "Bad Request"
        401 -> "Unauthorized"
        _ -> "Error"
      }
      let bytes = bit_array.from_string(resp_body)
      let resp =
        "HTTP/1.1 "
        <> int.to_string(status)
        <> " "
        <> reason
        <> "\r\ncontent-type: application/json\r\ncontent-length: "
        <> int.to_string(bit_array.byte_size(bytes))
        <> "\r\nconnection: close\r\n\r\n"
        <> resp_body
      let _ = tcp_send(sock, bit_array.from_string(resp))
      Nil
    }
  }
}

fn read_http_request(
  sock: Socket,
  buf: String,
) -> Result(#(String, String), Nil) {
  case string.split_once(buf, "\r\n\r\n") {
    Ok(#(head, body_start)) -> {
      let path = case string.split(head, "\r\n") {
        [req_line, ..] ->
          case string.split(req_line, " ") {
            [_, target, ..] -> target
            _ -> ""
          }
        _ -> ""
      }
      let expected = content_length(head)
      let have = bit_array.byte_size(bit_array.from_string(body_start))
      use body <- result.map(read_remaining(sock, body_start, expected - have))
      #(path, body)
    }
    Error(Nil) ->
      case tcp_recv(sock, 0, 5000) {
        Ok(chunk) -> {
          use text <- result.try(bit_array.to_string(chunk))
          read_http_request(sock, buf <> text)
        }
        Error(_) -> Error(Nil)
      }
  }
}

fn read_remaining(sock: Socket, acc: String, need: Int) -> Result(String, Nil) {
  case need <= 0 {
    True -> Ok(acc)
    False ->
      case tcp_recv(sock, 0, 5000) {
        Ok(chunk) -> {
          use text <- result.try(bit_array.to_string(chunk))
          let got = bit_array.byte_size(chunk)
          read_remaining(sock, acc <> text, need - got)
        }
        Error(_) -> Error(Nil)
      }
  }
}

fn content_length(head: String) -> Int {
  string.split(head, "\r\n")
  |> list.find_map(fn(line) {
    case string.split_once(string.lowercase(line), "content-length:") {
      Ok(#("", rest)) -> int.parse(string.trim(rest))
      _ -> Error(Nil)
    }
  })
  |> result.unwrap(0)
}

fn open_test_store(
  standing: fn(String) -> Option(Standing),
  enabled_by_default: Bool,
  upper: Int,
) -> store.Store {
  let tables =
    core_tables.Tables(
      sessions: core_tables.Sessions(
        names: honcho_test_support.unused_two,
        summaries: honcho_test_support.unused_two,
        find: honcho_test_support.unused_two,
        all: honcho_test_support.unused_one,
        occupied: honcho_test_support.unused_two,
        standing: fn(_, session) { Ok(standing(session)) },
        importing: honcho_test_support.unused_two,
        info: honcho_test_support.unused_two,
        listing: honcho_test_support.unused_four,
        acp_marker: honcho_test_support.unused_two,
        context_use: honcho_test_support.unused_two,
        prompts_metadata: honcho_test_support.unused_two,
        prompt_snapshot: honcho_test_support.unused_two,
        assistant_name: honcho_test_support.unused_two,
        agent_snapshots: honcho_test_support.unused_two,
        counts_by_cwd: honcho_test_support.unused_two,
        in_origins: honcho_test_support.unused_two,
      ),
      family: core_tables.Family(
        member: honcho_test_support.unused_two,
        children: honcho_test_support.unused_two,
        named: honcho_test_support.unused_three,
        address: honcho_test_support.unused_two,
        remote: honcho_test_support.unused_three,
        started_by: honcho_test_support.unused_two,
        role: honcho_test_support.unused_two,
        set_role: honcho_test_support.unused_three,
        verifier: honcho_test_support.unused_two,
        set_verifier: honcho_test_support.unused_three,
        peer_closed: honcho_test_support.unused_two,
      ),
      transcript: core_tables.Transcript(
        snapshot: fn(_, session) { Ok(transcript.Snapshot(session, upper, 0)) },
        source_stats: honcho_test_support.unused_three,
        latest_user_seq: honcho_test_support.unused_four,
        rows_before: honcho_test_support.unused_three,
        seqs: honcho_test_support.unused_four,
        span: honcho_test_support.unused_three,
        image_fits: honcho_test_support.unused_four,
        sources: honcho_test_support.unused_five,
        conversation_page: fn(_, snap, _, _) {
          Ok(conversation_text.Page(snap.upper, []))
        },
        user_payload: honcho_test_support.unused_three,
        uploads: honcho_test_support.unused_four,
        newest: honcho_test_support.unused_three,
        bounds: honcho_test_support.unused_two,
        window: honcho_test_support.unused_two,
        candidates: honcho_test_support.unused_three,
        holding: honcho_test_support.unused_four,
        payloads: honcho_test_support.unused_four,
      ),
      mail: core_tables.Mail(
        statuses: honcho_test_support.unused_two,
        queued: honcho_test_support.unused_two,
        filed: honcho_test_support.unused_five,
        unfiled_recipients: honcho_test_support.unused_two,
        file: honcho_test_support.unused_three,
        requested: honcho_test_support.unused_two,
        open_counts: honcho_test_support.unused_two,
      ),
      images: core_tables.Images(
        payload: honcho_test_support.unused_two,
        insert: fn(_, _) { Ok(Nil) },
      ),
      requests: core_tables.Requests(
        last_turn: honcho_test_support.unused_two,
        outputs: honcho_test_support.unused_three,
      ),
      trace: core_tables.untraced(),
      transfers: core_tables.Transfers(
        occurrence: honcho_test_support.unused_four,
      ),
    )
  let configure = fn(conn) {
    use _ <- result.try(albedo_sqlite.exec(
      "CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY)",
      on: conn,
    ))
    use _ <- result.try(extension_sql.create_session_extensions(conn))
    grants.publish_in(conn, defaults(enabled_by_default))
  }
  let assert Ok(ledger) = store.start(":memory:", configure, tables)
  ledger
}

fn defaults(enabled: Bool) -> List(String) {
  case enabled {
    True -> ["honcho"]
    False -> []
  }
}

/// Publishes a change of Honcho's global default, as a settings change does.
fn publish_default(ledger: store.Store, enabled: Bool) -> Nil {
  let assert Ok(_) =
    store.writing(ledger, grants.publish_in(_, defaults(enabled)))
  Nil
}

fn declare_honcho(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "honcho", delivery.tables)
  |> storage.declare([
    capability.Selection,
    capability.History,
    capability.Sessions,
    capability.Providers,
  ])
}

type CellMsg(a) {
  Get(reply: Subject(a))
  Set(a)
}

fn start_cell(initial: a) -> #(fn() -> a, fn(a) -> Nil, fn() -> Nil) {
  let assert Ok(started) =
    actor.new(initial)
    |> actor.on_message(fn(value, msg) {
      case msg {
        Get(reply) -> {
          process.send(reply, value)
          actor.continue(value)
        }
        Set(next) -> actor.continue(next)
      }
    })
    |> actor.start
  let sub = started.data
  let get = fn() { process.call(sub, 5000, Get) }
  let set = fn(next) { process.send(sub, Set(next)) }
  let stop = fn() { process.kill(started.pid) }
  #(get, set, stop)
}

fn seed_session(ledger: store.Store, session: String) -> Nil {
  let assert Ok(_) =
    store.writing(ledger, fn(conn) {
      albedo_sqlite.run(
        "INSERT OR IGNORE INTO sessions(id) VALUES(@id)",
        on: conn,
        with: [sqlight.text(session)],
      )
    })
  Nil
}

fn dummy_preparation(
  db: storage.Storage,
  session: String,
) -> extension.Preparation {
  extension.Preparation(
    extension.preparation_owner(process.self()),
    [],
    preparation_letters(),
    session,
    "/work",
    fn() { Ok(None) },
    fn() { Error(Nil) },
    fn() { Ok(capabilities.unscoped()) },
    fn() { Ok("/work") },
    fn(_) { Ok(#("", [])) },
    preparation_hosts(),
    preparation_worktrees(),
    worktree.no_origins(),
    db,
  )
}

fn preparation_letters() -> mail.Letters {
  mail.Letters(
    owed_requesters: fn(_, _) { Ok([]) },
    owes_reply: fn(_, _, _) { Ok(False) },
    crossed: fn(_, _, _) { Ok(False) },
    open_json: fn(_, _) { Ok(json.null()) },
  )
}

fn preparation_hosts() -> hosts.Hosts {
  hosts.Hosts(
    observe: fn(target, _) {
      hosts.Observation(target, "unknown", None, None, None, None)
    },
    exists: fn(_, _) { Ok(True) },
    workspace: fn(_) { Error(location.Invalid("unused")) },
  )
}

fn preparation_worktrees() -> worktree.Worktrees {
  worktree.Worktrees(
    create: honcho_test_support.unused_two,
    create_for_agent: honcho_test_support.unused_four,
    attach_session: fn(_, _, _) { Ok(Nil) },
    get: honcho_test_support.unused_three,
    for_session: fn(_, _, _) { None },
    list: fn(_, _, _, _) { Ok([]) },
    remove: fn(_, _, _, _) { Ok(False) },
    running_occupant: fn(_, _) { None },
    for_sessions: fn(_, _) { dict.new() },
  )
}

fn dummy_startup(
  db: storage.Storage,
  peers: peers.Peers,
  enabled: fn() -> Bool,
) -> extension.Startup {
  let sel =
    selection.Selection(
      enabled_by_default: fn(name) { name == "honcho" && enabled() },
      session_allows: fn(_, _, _) { enabled() },
      raised_caps: fn() { [] },
      raise_cap: fn(_, _) { Ok(Nil) },
    )
  extension.Startup(
    startup_inbox(),
    fn(_, _, _) { Nil },
    sel,
    peers,
    db,
    sdk_kernel.no_events(),
    editor_mcp.no_servers(),
  )
}

fn startup_inbox() -> input.Inbox {
  input.Inbox(
    initialise: fn(_) { Ok(Nil) },
    post: fn(_, _) { Ok(True) },
    post_in: fn(_, _) { Ok(True) },
    post_image_event_in: fn(_, _) { Ok(True) },
    defer_events_in: fn(_, _, _, _) { Ok(Nil) },
    withdraw: fn(_, _, _) { Ok(False) },
    waiting: fn(_, _, _) { Ok([]) },
  )
}

fn count_rows(ledger: store.Store, sql_query: String) -> Int {
  let assert Ok([n]) =
    store.reading(ledger, fn(conn) {
      sqlight.query(sql_query, conn, [], decode.at([0], decode.int))
      |> result.map_error(string.inspect)
    })
  n
}

fn await_until(deadline_ms: Int, predicate: fn() -> Bool) -> Nil {
  case predicate() {
    True -> Nil
    False -> {
      assert albedo_clock.monotonic_ms() < deadline_ms
      let _ = process.receive(process.new_subject(), 10)
      await_until(deadline_ms, predicate)
    }
  }
}

pub fn oauth_accounts_and_legacy_fallback_resolution_test() -> Nil {
  use home <- with_scratch_home

  // 1. Canonical accounts.honcho wins over legacy top-level honcho.
  let both =
    json.object([
      #(
        "accounts",
        json.object([
          #(
            "honcho",
            json.object([
              #("_albedo_account_id", json.string("canon-1")),
              #("apiKey", json.string("hch-canonical")),
            ]),
          ),
        ]),
      ),
      #("honcho", json.object([#("apiKey", json.string("hch-legacy"))])),
    ])
    |> json.to_string
  let assert Ok(_) =
    albedo_file.write_private(home <> "/creds.json", <<both:utf8>>)
  assert oauth.resolve(home, "http://127.0.0.1:1") == Ok("hch-canonical")

  // 2. Read-only fallback to static top-level honcho leaves creds.json intact.
  let static_legacy =
    json.object([
      #("honcho", json.object([#("apiKey", json.string("hch-static"))])),
      #("other", json.object([#("kept", json.bool(True))])),
    ])
    |> json.to_string
  let assert Ok(_) =
    albedo_file.write_private(home <> "/creds.json", <<static_legacy:utf8>>)
  assert oauth.resolve(home, "http://127.0.0.1:1") == Ok("hch-static")
  assert credentials.accounts(home, "honcho", oauth.decoder()) == Ok([])
  let assert Ok(raw_after_static) = settings_documents.read(home, "creds.json")
  assert decode.run(
      raw_after_static,
      decode.at(["honcho", "apiKey"], decode.string),
    )
    == Ok("hch-static")

  // 3. Expired legacy OAuth grant refreshes under lock and promotes into accounts.honcho.
  let token_calls = process.new_subject()
  let #(url, stop_server) =
    start_http_server(fn(path, _body) {
      process.send(token_calls, path)
      let body =
        json.object([
          #("access_token", json.string("hch-access-2")),
          #("refresh_token", json.string("hch-refresh-2")),
          #("expires_in", json.int(3600)),
        ])
        |> json.to_string
      #(200, body)
    })
  let expired_legacy =
    json.object([
      #(
        "honcho",
        json.object([
          #("apiKey", json.string("hch-expired")),
          #("customTag", json.string("keep-me")),
          #(
            "oauth",
            json.object([
              #("refreshToken", json.string("hch-refresh-1")),
              #("expiresAt", json.int(1)),
              #("clientId", json.string("hermes-agent")),
              #("tokenEndpoint", json.string(url <> "/oauth/token")),
            ]),
          ),
        ]),
      ),
      #("other", json.object([#("kept", json.int(42))])),
    ])
    |> json.to_string
  let assert Ok(_) =
    albedo_file.write_private(home <> "/creds.json", <<expired_legacy:utf8>>)
  let resolved = oauth.resolve(home, url)
  stop_server()
  assert resolved == Ok("hch-access-2")
  assert process.receive(token_calls, 1000) == Ok("/oauth/token")

  // Top-level honcho removed, unrelated section preserved, account promoted.
  let assert Ok(doc) = settings_documents.read(home, "creds.json")
  let assert Error(_) = decode.run(doc, decode.at(["honcho"], decode.dynamic))
  assert decode.run(doc, decode.at(["other", "kept"], decode.int)) == Ok(42)
  assert decode.run(
      doc,
      decode.at(["accounts", "honcho", "customTag"], decode.string),
    )
    == Ok("keep-me")
  let assert Ok([promoted]) =
    credentials.accounts(home, "honcho", oauth.decoder())
  assert credentials.public_id(promoted) != ""
  assert credentials.value(promoted).access == "hch-access-2"
  let assert Some(promoted_grant) = credentials.value(promoted).grant
  assert promoted_grant.refresh_token == "hch-refresh-2"

  // 4. 400 invalid_grant marks refused account via credentials.refuse cleanly.
  let refused_hits = process.new_subject()
  let #(refuse_url, stop_refuse) =
    start_http_server(fn(path, _body) {
      process.send(refused_hits, path)
      #(400, "{\"error\":\"invalid_grant\"}")
    })
  let expired_canon =
    json.object([
      #(
        "accounts",
        json.object([
          #(
            "honcho",
            json.object([
              #("_albedo_account_id", json.string("canon-refuse")),
              #("apiKey", json.string("hch-expired")),
              #(
                "oauth",
                json.object([
                  #("refreshToken", json.string("hch-bad-rt")),
                  #("expiresAt", json.int(1)),
                  #("clientId", json.string("hermes-agent")),
                  #("tokenEndpoint", json.string(refuse_url <> "/oauth/token")),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    ])
    |> json.to_string
  let assert Ok(_) =
    albedo_file.write_private(home <> "/creds.json", <<expired_canon:utf8>>)
  let first_refuse = oauth.resolve(home, refuse_url)
  let second_refuse = oauth.resolve(home, refuse_url)
  stop_refuse()
  assert first_refuse == Error("Honcho sign-in was refused; sign in again")
  assert process.receive(refused_hits, 1000) == Ok("/oauth/token")
  // Account is now marked needsSignIn so second resolve skips HTTP.
  let assert Ok(accounts) =
    credentials.accounts(home, "honcho", oauth.decoder())
  assert credentials.order("honcho", accounts, "", fn(_) { "honcho" }, None)
    == []
  assert second_refuse == Error("Honcho sign-in was refused; sign in again")
  assert process.receive(refused_hits, 20) == Error(Nil)

  // 5. 401 on legacy top-level honcho grant promotes & marks refused too.
  let legacy_refuse_hits = process.new_subject()
  let #(legacy_refuse_url, stop_legacy_refuse) =
    start_http_server(fn(path, _body) {
      process.send(legacy_refuse_hits, path)
      #(401, "{\"error\":\"revoked\"}")
    })
  let legacy_expired =
    json.object([
      #(
        "honcho",
        json.object([
          #("apiKey", json.string("hch-expired-legacy")),
          #(
            "oauth",
            json.object([
              #("refreshToken", json.string("hch-bad-legacy-rt")),
              #("expiresAt", json.int(1)),
              #("clientId", json.string("hermes-agent")),
              #(
                "tokenEndpoint",
                json.string(legacy_refuse_url <> "/oauth/token"),
              ),
            ]),
          ),
        ]),
      ),
    ])
    |> json.to_string
  let assert Ok(_) =
    albedo_file.write_private(home <> "/creds.json", <<legacy_expired:utf8>>)
  let r1 = oauth.resolve(home, legacy_refuse_url)
  let r2 = oauth.resolve(home, legacy_refuse_url)
  stop_legacy_refuse()
  assert r1 == Error("Honcho sign-in was refused; sign in again")
  assert r2 == Error("Honcho sign-in was refused; sign in again")
  assert process.receive(legacy_refuse_hits, 1000) == Ok("/oauth/token")
  assert process.receive(legacy_refuse_hits, 20) == Error(Nil)
  let assert Ok(doc2) = settings_documents.read(home, "creds.json")
  let assert Error(_) = decode.run(doc2, decode.at(["honcho"], decode.dynamic))
  let assert Ok([legacy_promoted]) =
    credentials.accounts(home, "honcho", oauth.decoder())
  assert credentials.order(
      "honcho",
      [legacy_promoted],
      "",
      fn(_) { "honcho" },
      None,
    )
    == []
}

pub fn speculative_preparation_performs_zero_writes_until_published_test() -> Nil {
  use home <- with_scratch_home
  let ext_json =
    json.object([
      #(
        "honcho",
        json.object([
          #("workspace", json.string("ws")),
          #("humanPeer", json.string("human")),
          #("assistantPeer", json.string("assistant")),
        ]),
      ),
    ])
    |> json.to_string
  let assert Ok(_) =
    albedo_file.write_private(home <> "/extensions.json", <<ext_json:utf8>>)

  let #(enabled_fn, set_enabled, stop_enabled) = start_cell(False)

  let ledger =
    open_test_store(
      fn(_) { Some(Standing(importing: False, moved: False)) },
      False,
      7,
    )
  finally(
    fn() {
      let db = declare_honcho(ledger)
      let assert Ok(_) = delivery.initialise(db)
      seed_session(ledger, "s-prep")
      let assert Ok(#(peer_reg, stop_peers)) = peers.start(["honcho"])
      finally(
        fn() {
          let startup = dummy_startup(db, peer_reg, enabled_fn)
          let assert Ok(started) =
            delivery.start(
              startup,
              worker.new(),
              fn(_) { Ok(#(None, "")) },
              fn(_, _, _, _, _) { Ok(True) },
              fn(_, _, _, _, _) { Ok(Nil) },
              fn(_, _) { hook.proceed },
            )
          let assert Ok(prepare) =
            list.find_map(started, fn(item) {
              case item {
                extension.StartedManaged(f) -> Ok(f)
                _ -> Error(Nil)
              }
            })

          // 1. Disabled: prep and published succeed with zero writes.
          let assert Ok(disabled_managed) =
            prepare(dummy_preparation(db, "s-prep"))
          let assert Some(disabled_pub) = disabled_managed.published
          assert disabled_pub(db) == Ok(Nil)
          assert count_rows(
              ledger,
              "SELECT COUNT(*) FROM session_effective_extension_grants",
            )
            == 0
          assert count_rows(ledger, "SELECT COUNT(*) FROM honcho_bindings") == 0

          // 2. Enabled: speculative preparations make zero SQLite grant/binding writes!
          set_enabled(True)
          publish_default(ledger, True)
          let assert Ok(spec1) = prepare(dummy_preparation(db, "s-prep"))
          let assert Ok(spec2) = prepare(dummy_preparation(db, "s-prep"))
          assert count_rows(
              ledger,
              "SELECT COUNT(*) FROM session_effective_extension_grants",
            )
            == 0
          assert count_rows(ledger, "SELECT COUNT(*) FROM honcho_bindings") == 0

          // 3. Publication acquires the grant and binds at preparation upper = 7.
          let assert Some(pub2) = spec2.published
          assert pub2(db) == Ok(Nil)
          assert spec1.published != None
          assert count_rows(
              ledger,
              "SELECT COUNT(*) FROM session_effective_extension_grants WHERE session='s-prep'",
            )
            == 1
          assert count_rows(
              ledger,
              "SELECT cursor FROM honcho_bindings WHERE session='s-prep'",
            )
            == 7
        },
        stop_peers,
      )
    },
    fn() {
      assert store.close(ledger) == Ok(Nil)
      stop_enabled()
    },
  )
}

/// The server observes the exact JSON bytes, including omitted fields and the
/// ordering of the membership map. A receipt can reconcile a write even when
/// the original content needed for a fork copy is missing.
pub fn honcho_v3_payload_and_receipt_compatibility_test() -> Nil {
  use home <- with_scratch_home
  let requests = process.new_subject()
  let stamp = "2026-12-27T12:34:56Z"
  let receipt =
    "{\"id\":\"receipt\",\"metadata\":{\"albedo_source\":\"source\",\"extra\":true}}"
  let #(url, stop_server) =
    start_http_server(fn(path, body) {
      process.send(requests, body)
      case path {
        "/v3/workspaces/ws/peers/human/chat" -> #(
          200,
          "{\"content\":\"answer\"}",
        )
        "/v3/workspaces/ws/peers/human/representation" -> #(
          200,
          "{\"representation\":\"memory\"}",
        )
        "/v3/workspaces/ws/sessions/remote/messages" -> #(
          201,
          "[" <> receipt <> "]",
        )
        "/v3/workspaces/ws/sessions/remote/messages/list?size=2" -> #(
          200,
          "{\"items\":[" <> receipt <> "],\"total\":1}",
        )
        _ -> {
          let assert Ok(id) = json.parse(body, decode.at(["id"], decode.string))
          #(200, json.object([#("id", json.string(id))]) |> json.to_string)
        }
      }
    })
  finally(
    fn() {
      let settings =
        "{\"honcho\":{\"workspace\":\"ws\",\"humanPeer\":\"human\",\"assistantPeer\":\"assistant\",\"endpoint\":\""
        <> url
        <> "\"}}"
      let assert Ok(_) =
        albedo_file.write_private(home <> "/extensions.json", <<settings:utf8>>)
      let assert Ok(_) =
        albedo_file.write_private(home <> "/creds.json", <<
          "{\"honcho\":{\"apiKey\":\"hch-test-key\"}}":utf8,
        >>)
      let assert Ok(dest) = config.load()
      let allow = fn() { Ok(Nil) }

      assert client.ensure(dest, "remote", allow) == Ok(Nil)
      assert client.representation(dest, "question", allow) == Ok("memory")
      assert client.chat(dest, "remote", "question", allow) == Ok("answer")
      assert client.create(
          dest,
          "remote",
          "human",
          "source",
          "hello\nworld",
          None,
          False,
          allow,
        )
        == Ok("receipt")
      assert client.create(
          dest,
          "remote",
          "human",
          "source",
          "hello",
          Some(stamp),
          True,
          allow,
        )
        == Ok("receipt")
      assert client.find(dest, "remote", "source", allow) == Ok(Some("receipt"))
      assert client.copy_part(dest, "remote", "source", "receipt", allow)
        == Error(client.Retry("Unexpected Honcho response format"))
    },
    stop_server,
  )
  let lookup = "{\"filters\":{\"metadata\":{\"albedo_source\":\"source\"}}}"
  [
    "{\"id\":\"ws\"}",
    "{\"id\":\"human\"}",
    "{\"id\":\"assistant\"}",
    "{\"id\":\"remote\",\"peers\":{\"human\":{\"observe_me\":true,\"joined_at\":\"1970-01-01T00:00:00Z\"},\"assistant\":{\"observe_me\":false,\"joined_at\":\"1970-01-01T00:00:00Z\"}}}",
    "{\"search_query\":\"question\",\"max_conclusions\":8}",
    "{\"query\":\"question\",\"session_id\":\"remote\"}",
    "{\"messages\":[{\"peer_id\":\"human\",\"content\":\"hello\\nworld\",\"metadata\":{\"albedo_source\":\"source\"}}]}",
    "{\"messages\":[{\"created_at\":\""
      <> stamp
      <> "\",\"configuration\":{\"reasoning\":{\"enabled\":false}},\"peer_id\":\"human\",\"content\":\"hello\",\"metadata\":{\"albedo_source\":\"source\"}}]}",
    lookup,
    lookup,
  ]
  |> list.each(fn(body) {
    assert process.receive(requests, 1000) == Ok(body)
  })
}

pub fn slow_http_on_session_a_does_not_block_session_b_test() -> Nil {
  use home <- with_scratch_home
  let slow_entered = process.new_subject()
  let fast_replied = process.new_subject()
  let #(url, stop_server) =
    start_http_server(fn(path, _body) {
      case string.contains(path, "remote-slow") {
        True -> {
          let release_slow = process.new_subject()
          process.send(slow_entered, release_slow)
          let _ = process.receive(release_slow, 10_000)
          let body = receipt_response("slow")
          #(200, body)
        }
        False -> {
          let body = receipt_response("fast")
          process.send(fast_replied, Nil)
          #(200, body)
        }
      }
    })
  let ext_json =
    json.object([
      #(
        "honcho",
        json.object([
          #("endpoint", json.string(url)),
          #("workspace", json.string("ws")),
          #("humanPeer", json.string("human")),
          #("assistantPeer", json.string("assistant")),
        ]),
      ),
    ])
    |> json.to_string
  let creds_json =
    json.object([
      #(
        "accounts",
        json.object([
          #(
            "honcho",
            json.object([
              #("_albedo_account_id", json.string("test-acc")),
              #("apiKey", json.string("hch-test-key")),
            ]),
          ),
        ]),
      ),
    ])
    |> json.to_string
  let assert Ok(_) =
    albedo_file.write_private(home <> "/extensions.json", <<ext_json:utf8>>)
  let assert Ok(_) =
    albedo_file.write_private(home <> "/creds.json", <<creds_json:utf8>>)

  let enabled = fn() { True }
  let ledger =
    open_test_store(
      fn(_) { Some(Standing(importing: False, moved: False)) },
      True,
      0,
    )
  let db = declare_honcho(ledger)
  let assert Ok(_) = delivery.initialise(db)
  let access = ledger.Access(db, fn(_) { Ok(#(None, "")) })

  // Start with only s-slow queued so Start cannot process s-fast beforehand.
  enqueue_delivery(ledger, access, url, "slow")

  let manager = worker.new()
  let assert Ok(#(peer_reg, stop_peers)) = peers.start(["honcho"])
  start_delivery(db, peer_reg, manager, enabled)
  // Block session A in HTTP.
  worker.send(manager, worker.Wake("s-slow"))
  let assert Ok(release_slow) = process.receive(slow_entered, 10_000)

  // Now enroll and wake session B while session A is held in HTTP (< 3000ms header budget).
  enqueue_delivery(ledger, access, url, "fast")

  worker.send(manager, worker.Wake("s-fast"))
  assert process.receive(fast_replied, 1500) == Ok(Nil)
  let deadline = albedo_clock.monotonic_ms() + 10_000
  await_until(deadline, fn() {
    count_rows(
      ledger,
      "SELECT COUNT(*) FROM honcho_receipts WHERE session='s-fast' AND receipt='rcpt-fast'",
    )
    == 1
  })
  // Session A has NOT finished while still blocked.
  assert count_rows(
      ledger,
      "SELECT COUNT(*) FROM honcho_receipts WHERE session='s-slow'",
    )
    == 0

  // Release session A and confirm its delivery completes too.
  process.send(release_slow, Nil)
  await_until(albedo_clock.monotonic_ms() + 10_000, fn() {
    count_rows(
      ledger,
      "SELECT COUNT(*) FROM honcho_receipts WHERE session='s-slow' AND receipt='rcpt-slow'",
    )
    == 1
  })
  stop_peers()
  assert store.close(ledger) == Ok(Nil)
  stop_server()
}

fn enqueue_delivery(
  ledger: store.Store,
  access: ledger.Access,
  url: String,
  tag: String,
) -> Nil {
  seed_session(ledger, "s-" <> tag)
  let assert Ok(opening) = ledger.opening(access, "s-" <> tag)
  let assert Ok(_) =
    store.writing(ledger, fn(conn) {
      use _ <- result.try(sql.bind(
        conn,
        "s-" <> tag,
        opening.token,
        url,
        "ws",
        "human",
        "assistant",
        "remote-" <> tag,
        0,
        0,
      ))
      use _ <- result.try(sql.record_success(
        conn,
        1,
        "s-" <> tag,
        opening.token,
      ))
      sql.enqueue(
        conn,
        "s-" <> tag,
        1,
        0,
        "human",
        "src-" <> tag,
        "hello",
        None,
      )
    })
  Nil
}

fn receipt_response(tag: String) -> String {
  json.array(
    [
      json.object([
        #("id", json.string("rcpt-" <> tag)),
        #(
          "metadata",
          json.object([#("albedo_source", json.string("src-" <> tag))]),
        ),
      ]),
    ],
    fn(x) { x },
  )
  |> json.to_string
}

fn start_delivery(
  db: storage.Storage,
  peer_reg: peers.Peers,
  manager: worker.Manager,
  enabled: fn() -> Bool,
) -> Nil {
  let assert Ok(_) =
    delivery.start(
      dummy_startup(db, peer_reg, enabled),
      manager,
      fn(_) { Ok(#(None, "")) },
      fn(_, _, _, _, _) { Ok(True) },
      fn(_, _, _, _, _) { Ok(Nil) },
      fn(_, _) { hook.proceed },
    )
  Nil
}

pub fn standing_and_selection_gating_and_retirement_test() -> Nil {
  use home <- with_scratch_home
  let ext_json =
    json.object([
      #(
        "honcho",
        json.object([
          #("workspace", json.string("ws")),
          #("humanPeer", json.string("human")),
          #("assistantPeer", json.string("assistant")),
        ]),
      ),
    ])
    |> json.to_string
  let assert Ok(_) =
    albedo_file.write_private(home <> "/extensions.json", <<ext_json:utf8>>)

  let #(get_standing, set_standing, stop_standing) =
    start_cell(Some(Standing(False, False)))
  let standing_fn = fn(_) { get_standing() }

  let ledger = open_test_store(standing_fn, True, 3)
  finally(
    fn() {
      let db = declare_honcho(ledger)
      let assert Ok(_) = delivery.initialise(db)
      seed_session(ledger, "s-gate")

      let attachment = fn(_) { Ok(#(None, "")) }
      let access = ledger.Access(db, attachment)

      // Active standing + enabled: acquire grant, bind, seed receipt, outbox, discord job.
      let assert Ok(opening) = ledger.opening(access, "s-gate")
      assert ledger.bind(access, "s-gate", opening, False) == Ok(Nil)
      let assert Ok(_) =
        store.writing(ledger, fn(conn) {
          use _ <- result.try(sql.record_receipt(
            conn,
            "s-gate",
            1,
            0,
            "src-kept",
            "rcpt-kept",
          ))
          use _ <- result.try(sql.enqueue(
            conn,
            "s-gate",
            2,
            0,
            "human",
            "src-queued",
            "queued",
            None,
          ))
          discord_sql.enqueue(
            conn,
            "s-gate",
            "bot1",
            "epoch1",
            "chan1",
            "author1",
            "msg1",
            opening.token,
            "target1",
            "hi",
            0,
            None,
            0,
          )
        })

      // 1. Turning Honcho OFF while Standing(False, False) retires queued work
      // while preserving honcho_bindings and honcho_receipts!
      // The publication itself retires the inherited grant, before anything
      // reads the default and could retire it lazily.
      publish_default(ledger, False)
      assert count_rows(
          ledger,
          "SELECT COUNT(*) FROM session_effective_extension_grants WHERE session='s-gate'",
        )
        == 0
      let assert Ok(ledger.Inactive(_)) = ledger.inspection(access, "s-gate")
      assert count_rows(
          ledger,
          "SELECT COUNT(*) FROM honcho_outbox WHERE session='s-gate'",
        )
        == 0
      assert count_rows(
          ledger,
          "SELECT COUNT(*) FROM honcho_discord_jobs WHERE session='s-gate'",
        )
        == 0
      assert count_rows(
          ledger,
          "SELECT COUNT(*) FROM honcho_bindings WHERE session='s-gate'",
        )
        == 1
      assert count_rows(
          ledger,
          "SELECT COUNT(*) FROM honcho_receipts WHERE session='s-gate'",
        )
        == 1

      // Also verify discord.step runs retire_session when active standing is disabled.
      let assert Ok(_) =
        store.writing(ledger, fn(conn) {
          discord_sql.enqueue(
            conn,
            "s-gate",
            "bot1",
            "epoch1",
            "chan1",
            "author1",
            "msg2",
            "old-tok",
            "target1",
            "hi2",
            0,
            None,
            0,
          )
        })
      let assert Ok(_) =
        discord.step(
          fn(_, _, _, _, _) { Ok(True) },
          access,
          "s-gate",
          fn(_, _, _, _, _) { Ok(Nil) },
        )
      assert count_rows(
          ledger,
          "SELECT COUNT(*) FROM honcho_discord_jobs WHERE session='s-gate'",
        )
        == 0

      // Re-enabling preserves prior receipts and re-binds cleanly with empty outbox.
      publish_default(ledger, True)
      let assert Ok(reopened) = ledger.opening(access, "s-gate")
      assert ledger.bind(access, "s-gate", reopened, False) == Ok(Nil)
      assert count_rows(
          ledger,
          "SELECT COUNT(*) FROM honcho_receipts WHERE session='s-gate'",
        )
        == 1
      assert count_rows(
          ledger,
          "SELECT COUNT(*) FROM honcho_outbox WHERE session='s-gate'",
        )
        == 0

      check_inactive_sessions(ledger, db, access, set_standing)
    },
    fn() {
      assert store.close(ledger) == Ok(Nil)
      stop_standing()
    },
  )
}

fn check_inactive_sessions(
  ledger: store.Store,
  db: storage.Storage,
  access: ledger.Access,
  set_standing: fn(Option(Standing)) -> Nil,
) -> Nil {
  // 2. Importing or moved sessions neither acquire grants nor retire state.
  publish_default(ledger, True)
  seed_session(ledger, "s-importing")
  seed_session(ledger, "s-moved")
  list.each(
    [
      #("s-importing", Standing(True, False)),
      #("s-moved", Standing(False, True)),
    ],
    fn(item) {
      let #(ns, st) = item
      set_standing(Some(st))
      let discord_att = fn(_) { Ok(#(Some("bot1"), "epoch1")) }
      let destination = config.discord()
      let assert Ok(False) =
        store.writing(ledger, fn(conn) {
          discord.capture(
            db,
            conn,
            destination,
            discord_att,
            discord.Event(
              ns,
              "bot1",
              "author1",
              "chan1",
              "msg3",
              "content",
              None,
              None,
            ),
          )
        })
      assert count_rows(
          ledger,
          "SELECT COUNT(*) FROM session_effective_extension_grants WHERE session='"
            <> ns
            <> "'",
        )
        == 0
      let assert Error(_) = ledger.opening(access, ns)
      assert count_rows(
          ledger,
          "SELECT COUNT(*) FROM session_effective_extension_grants WHERE session='"
            <> ns
            <> "'",
        )
        == 0
      // Pre-existing outbox on an active-then-moved/importing binding stays untouched.
      let assert Ok(_) =
        store.writing(ledger, fn(conn) {
          sql.enqueue(conn, "s-gate", 9, 0, "human", "src-import", "kept", None)
        })
      let assert Ok(ledger.Inactive(_)) = ledger.inspection(access, "s-gate")
      assert count_rows(
          ledger,
          "SELECT COUNT(*) FROM honcho_outbox WHERE source_key='src-import'",
        )
        == 1
      let assert Ok(_) =
        store.writing(ledger, fn(conn) { sql.clear_outbox(conn, "s-gate") })
      Nil
    },
  )
}
