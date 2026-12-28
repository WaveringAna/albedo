import albedo_clock
import albedo_ext_honcho
import albedo_ext_honcho/client
import albedo_ext_honcho/config
import albedo_ext_honcho/discord
import albedo_ext_honcho/generated/sql/discord_sql
import albedo_ext_honcho/generated/sql/ledger_sql as sql
import albedo_ext_honcho/ledger
import albedo_ext_honcho/oauth
import albedo_ext_honcho/operator
import albedo_ext_honcho/sign_in
import albedo_ext_honcho_runtime_test
import albedo_file
import albedo_sdk/command
import albedo_sdk/conversation_text
import albedo_sdk/core_tables
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/extension/grants
import albedo_sdk/follow
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/host
import albedo_sdk/http_api
import albedo_sdk/input
import albedo_sdk/kernel
import albedo_sdk/mail
import albedo_sdk/peers
import albedo_sdk/selection
import albedo_sdk/session_control
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import albedo_sdk/worktree
import albedo_sqlite
import albedo_wire/honcho as wire
import gleam/bit_array
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleeunit
import honcho_test_support
import sqlight

pub fn main() -> Nil {
  gleeunit.main()
}

fn grant(expires_at: Int) -> oauth.Grant {
  oauth.Grant("hch-rt-old", expires_at, "hermes-agent", "", "write", "Bearer")
}

pub fn oauth_decoder_reads_a_hermes_shaped_credential_test() -> Nil {
  let saved =
    dynamic.properties([
      #(dynamic.string("apiKey"), dynamic.string("hch-at-old")),
      #(
        dynamic.string("oauth"),
        dynamic.properties([
          #(dynamic.string("refreshToken"), dynamic.string("hch-rt-old")),
          #(dynamic.string("expiresAt"), dynamic.int(2000)),
          #(dynamic.string("clientId"), dynamic.string("hermes-agent")),
          #(
            dynamic.string("tokenEndpoint"),
            dynamic.string("https://api.honcho.dev/oauth/token"),
          ),
          #(dynamic.string("scope"), dynamic.string("write")),
          #(dynamic.string("tokenType"), dynamic.string("Bearer")),
        ]),
      ),
    ])
  let assert Ok(stored) = decode.run(saved, oauth.decoder())
  let assert "hch-at-old" = stored.access
  let assert Some(saved_grant) = stored.grant
  let assert "hch-rt-old" = saved_grant.refresh_token
  let assert 2000 = saved_grant.expires_at
  let assert "https://api.honcho.dev/oauth/token" = saved_grant.token_endpoint
  Nil
}

pub fn oauth_granted_builds_a_refreshable_credential_test() -> Nil {
  let tokens =
    dict.from_list([
      #("access_token", dynamic.string("hch-at-new")),
      #("refresh_token", dynamic.string("hch-rt-new")),
      #("expires_in", dynamic.int(3600)),
    ])
  let assert Ok(stored) =
    oauth.granted(
      tokens,
      "hermes-agent",
      "https://api.honcho.dev/oauth/token",
      5000,
    )
  let assert "hch-at-new" = stored.access
  let assert Some(saved_grant) = stored.grant
  let assert 8600 = saved_grant.expires_at
  let assert "https://api.honcho.dev/oauth/token" = saved_grant.token_endpoint

  // The encoded credential decodes back to the same grant.
  let assert Ok(round_trip) =
    decode.run(oauth.encode(stored) |> to_dynamic, oauth.decoder())
  let assert Some(round_trip_grant) = round_trip.grant
  let assert "hch-rt-new" = round_trip_grant.refresh_token

  // A sign-in without a refresh token does not complete.
  let assert Error(_) =
    oauth.granted(
      dict.from_list([#("access_token", dynamic.string("hch-at-new"))]),
      "hermes-agent",
      "https://api.honcho.dev/oauth/token",
      5000,
    )
  Nil
}

/// Only an otherwise well-formed request with an action this daemon does not
/// know is told so. Any other malformed body is an invalid request.
pub fn a_change_names_a_known_action_test() -> Nil {
  let change = fn(body) {
    request.new()
    |> request.set_method(http.Post)
    |> request.set_header("content-type", "application/json")
    |> request.set_body(bit_array.from_string(body))
    |> operator.requested_change
  }
  assert change("{\"action\":\"bind\"}")
    == Ok(wire.ChangeHonchoSessionRequestActionBind)
  let assert Error(http_api.Failure(400, "invalid_action", _)) =
    change("{\"action\":\"nope\"}")
  use body <- list.each([
    "{}",
    "[]",
    "{\"action\":1}",
    "{\"action\":\"nope\",\"extra\":1}",
    "{\"action\":\"bind\",\"extra\":1}",
  ])
  let assert Error(http_api.Failure(400, "invalid_request", _)) = change(body)
  Nil
}

pub fn sign_in_is_a_listed_service_login_test() -> Nil {
  let login = sign_in.login()
  let assert "honcho" = login.provider
  let assert "honcho" = login.store
  // The credential a sign-in saves carries a stable account identity, so
  // signing in again replaces the same account.
  let credential =
    dynamic.properties([
      #(dynamic.string("apiKey"), dynamic.string("hch-at-new")),
    ])
  let account = login.account(credential)
  let assert "honcho" = account.id
  let assert "Honcho" = account.label
  Nil
}

pub fn oauth_patch_carries_the_rotated_grant_test() -> Nil {
  let stored =
    oauth.Stored(
      "hch-at-new",
      Some(oauth.Grant(
        "hch-rt-new",
        8600,
        "hermes-agent",
        "https://api.honcho.dev/oauth/token",
        "write",
        "Bearer",
      )),
    )
  let text = json.to_string(oauth.patch(stored))
  let assert True = string.contains(text, "hch-at-new")
  let assert True = string.contains(text, "hch-rt-new")
  let assert True = string.contains(text, "8600")
  Nil
}

fn to_dynamic(values: dict.Dict(String, dynamic.Dynamic)) -> dynamic.Dynamic {
  values
  |> dict.to_list
  |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
  |> dynamic.properties
}

pub fn oauth_freshness_uses_the_expiry_skew_test() -> Nil {
  let assert True = oauth.fresh("hch-at-a", grant(1000), 800)
  let assert False = oauth.fresh("hch-at-a", grant(1000), 900)
  let assert False = oauth.fresh("", grant(1000), 800)
  Nil
}

pub fn oauth_renewed_rotates_and_keeps_the_grant_test() -> Nil {
  let stored = oauth.Stored("hch-at-old", Some(grant(1000)))
  let body =
    json.object([
      #("access_token", json.string("hch-at-new")),
      #("refresh_token", json.string("hch-rt-new")),
      #("expires_in", json.int(3600)),
    ])
    |> json.to_string
  let assert Ok(next) = oauth.renewed(stored, <<body:utf8>>, 5000)
  let assert "hch-at-new" = next.access
  let assert Some(next_grant) = next.grant
  let assert "hch-rt-new" = next_grant.refresh_token
  let assert 8600 = next_grant.expires_at
  let assert "hermes-agent" = next_grant.client_id

  // A response without a new refresh token keeps the saved one.
  let kept =
    json.object([#("access_token", json.string("hch-at-next"))])
    |> json.to_string
  let assert Ok(next) = oauth.renewed(stored, <<kept:utf8>>, 5000)
  let assert Some(next_grant) = next.grant
  let assert "hch-rt-old" = next_grant.refresh_token
  let assert 8600 = next_grant.expires_at

  let assert Error(_) = oauth.renewed(stored, <<"not json":utf8>>, 5000)
  let assert Error(_) =
    oauth.renewed(oauth.Stored("hch-at-old", None), <<body:utf8>>, 5000)
  Nil
}

pub fn rewind_trims_the_queue_and_preserves_remote_receipts_test() -> Nil {
  use db <- sqlight.with_connection(":memory:")
  let assert Ok(_) =
    sqlight.exec(
      "CREATE TABLE sessions(id TEXT PRIMARY KEY); INSERT INTO sessions VALUES('s')",
      db,
    )
  let assert Ok(_) = sql.initialise(db)
  let assert Ok(_) =
    sql.bind(
      db,
      "s",
      "grant",
      "endpoint",
      "workspace",
      "human",
      "assistant",
      "remote",
      0,
      0,
    )
  let assert Ok(_) = sql.enqueue(db, "s", 2, 0, "human", "kept", "one", None)
  let assert Ok(_) = sql.enqueue(db, "s", 4, 0, "human", "cut", "two", None)
  let assert Ok(_) = sql.record_receipt(db, "s", 3, 0, "sent", "accepted")

  let assert Ok(_) =
    ledger.follow(
      follow.Context(db, worktree.no_origins()),
      follow.Truncated("s", 2),
    )
  let assert Ok([2]) =
    sqlight.query(
      "SELECT seq FROM honcho_outbox",
      db,
      [],
      decode.at([0], decode.int),
    )
  let assert Ok(["accepted"]) =
    sqlight.query(
      "SELECT receipt FROM honcho_receipts",
      db,
      [],
      decode.at([0], decode.string),
    )
  Nil
}

pub fn recall_note_elides_only_the_leading_timestamp_minute_test() -> Nil {
  let stamp = "[2026-11-25 23:31:53]"
  let repeated = " (stated on 2026-11-25 at 23:31)"
  let different = " (stated on 2026-11-25 at 03:34)"
  let next_day = " (stated on 2026-11-26 at 23:31)"
  let untouched = [
    stamp <> " discussed a test" <> different,
    stamp <> " discussed a test" <> next_day,
    "in a transcript: " <> stamp <> " a test" <> repeated,
    stamp <> " a test" <> repeated <> " then another",
  ]
  let input =
    string.join(
      [
        "## Explicit Observations",
        stamp <> " a test" <> repeated,
        "2. " <> stamp <> " a deuxième test" <> repeated <> ".",
        ..untouched
      ],
      "\r\n",
    )
  assert albedo_ext_honcho.recall_note(input)
    == string.join(
      [
        "## Explicit Observations",
        stamp <> " a test",
        "2. " <> stamp <> " a deuxième test.",
        ..untouched
      ],
      "\r\n",
    )
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> dynamic.Dynamic

@external(erlang, "os", "getenv")
fn raw_getenv(name: List(Int)) -> dynamic.Dynamic

@external(erlang, "os", "putenv")
fn raw_putenv(name: List(Int), value: List(Int)) -> Bool

@external(erlang, "os", "unsetenv")
fn raw_unsetenv(name: List(Int)) -> Bool

@external(erlang, "unicode", "characters_to_list")
fn to_charlist(text: String) -> List(Int)

@external(erlang, "unicode", "characters_to_binary")
fn from_charlist(chars: dynamic.Dynamic) -> String

fn lookup_env(name: String) -> Option(String) {
  let value = raw_getenv(to_charlist(name))
  case value == coerce(False) {
    True -> None
    False -> Some(from_charlist(value))
  }
}

fn with_home(settings_json: String, body: fn(String) -> Nil) -> Nil {
  let previous = lookup_env("ALBEDO_HOME")
  let home = "/tmp/albedo-honcho-test-" <> int.to_string(unique_integer())
  let _ = raw_putenv(to_charlist("ALBEDO_HOME"), to_charlist(home))
  let assert Ok(Nil) =
    albedo_file.replace(
      albedo_file.join(home, "extensions.json"),
      bit_array.from_string(settings_json),
      sync: False,
      mode: None,
    )
  body(home)
  let _ = del_dir_r(home)
  case previous {
    Some(value) -> {
      let _ = raw_putenv(to_charlist("ALBEDO_HOME"), to_charlist(value))
      Nil
    }
    None -> {
      let _ = raw_unsetenv(to_charlist("ALBEDO_HOME"))
      Nil
    }
  }
}

fn test_store() -> store.Store {
  let tables =
    core_tables.Tables(
      sessions: core_tables.Sessions(
        names: honcho_test_support.unused_two,
        summaries: honcho_test_support.unused_two,
        find: honcho_test_support.unused_two,
        all: honcho_test_support.unused_one,
        occupied: honcho_test_support.unused_two,
        standing: fn(_, session) {
          case session {
            "s" -> Ok(Some(session_info.Standing(False, False)))
            _ -> Ok(None)
          }
        },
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
        snapshot: fn(_, session) { Ok(transcript.Snapshot(session, 1, 0)) },
        source_stats: honcho_test_support.unused_three,
        latest_user_seq: honcho_test_support.unused_four,
        rows_before: honcho_test_support.unused_three,
        seqs: honcho_test_support.unused_four,
        span: honcho_test_support.unused_three,
        image_fits: honcho_test_support.unused_four,
        sources: honcho_test_support.unused_five,
        conversation_page: fn(_, _, _, _) {
          Ok(
            conversation_text.Page(through: 1, messages: [
              conversation_text.Message(
                1,
                None,
                conversation_text.Human,
                "secret",
              ),
            ]),
          )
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
        open_counts: fn(_, _) { Ok([]) },
      ),
      images: core_tables.Images(
        payload: honcho_test_support.unused_two,
        insert: honcho_test_support.unused_two,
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
  let assert Ok(db) =
    store.start(
      ":memory:",
      fn(conn) {
        use _ <- result.try(albedo_sqlite.exec(
          "CREATE TABLE IF NOT EXISTS sessions(id TEXT PRIMARY KEY); INSERT INTO sessions VALUES('s');",
          on: conn,
        ))
        use _ <- result.try(extension_sql.create_session_extensions(conn))
        grants.publish_in(conn, ["honcho"])
      },
      tables,
    )
  db
}

fn dummy_inbox() -> input.Inbox {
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

fn honcho_selection() -> selection.Selection {
  selection.Selection(
    enabled_by_default: fn(name) { name == "honcho" },
    session_allows: fn(_, _, name) { name == "honcho" },
    raised_caps: fn() { [] },
    raise_cap: fn(_, _) { Ok(Nil) },
  )
}

fn tool_context(
  scoped: storage.Storage,
  peer_registry: peers.Peers,
  session: String,
) -> host.Context {
  host.Context(
    inbox: dummy_inbox(),
    letters: mail.Letters(
      owed_requesters: honcho_test_support.unused_two,
      owes_reply: honcho_test_support.unused_three,
      crossed: honcho_test_support.unused_three,
      open_json: honcho_test_support.unused_two,
    ),
    session:,
    workspace: "/tmp",
    searches: [],
    finders: fn() { Error("unused") },
    worktrees: worktree.Worktrees(
      create: honcho_test_support.unused_two,
      create_for_agent: honcho_test_support.unused_four,
      attach_session: honcho_test_support.unused_three,
      get: honcho_test_support.unused_three,
      for_session: fn(_, _, _) { None },
      list: honcho_test_support.unused_four,
      remove: honcho_test_support.unused_four,
      running_occupant: fn(_, _) { None },
      for_sessions: fn(_, _) { dict.new() },
    ),
    imagegens: [],
    progress: fn(_) { Nil },
    read_shell_output: honcho_test_support.unused_three,
    send_mail: honcho_test_support.unused_three,
    ask_moved: honcho_test_support.unused_three,
    correspondents: honcho_test_support.unused_two,
    session_state: command.Context(
      fn(_) { Error(command.Other("unused")) },
      session,
      fn() { Error(Nil) },
    ),
    control: fn(_) { Ok(session_control.RunningState(False)) },
    stage_media: honcho_test_support.unused_two,
    kernel_resources: kernel.Resources(recorded: honcho_test_support.unused_one),
    origins: worktree.no_origins(),
    peers: peer_registry,
    invalidate: fn(_, _, _) { Nil },
    storage: scoped,
    intake_port: fn() { Error(Nil) },
  )
}

fn honcho_route(
  ext: extension.Extension,
) -> fn(host.Context, String, dynamic.Dynamic) ->
  Result(json.Json, #(String, String)) {
  let assert Ok(route) =
    list.find_map(ext.plugins, fn(plugin) {
      case plugin {
        extension.ToolPlugin(contribution) ->
          list.key_find(contribution.routes, "honcho")
        _ -> Error(Nil)
      }
    })
  route
}

pub fn owner_memory_ledger_fails_closed_when_discord_attachment_is_unavailable_test() -> Nil {
  use _ <- with_home("{\"honcho\":{\"workspace\":\"w\",\"humanPeer\":\"h\"}}")
  let db = test_store()
  let host_handle = storage.host(db)
  let assert Ok(#(reg, stop_peers)) = peers.start(["honcho"])
  let startup =
    extension.Startup(
      dummy_inbox(),
      fn(_, _, _) { Nil },
      honcho_selection(),
      reg,
      host_handle,
      kernel.no_events(),
      editor_mcp.no_servers(),
    )
  let assert Ok(#([installed], [])) =
    extension.install([albedo_ext_honcho.extension()], ["honcho"], [], startup)
  let scope = extension.storage_of(installed, db)
  let assert Ok(loaded) = config.owner_config()
  let dest = config.owner_destination(loaded)
  let assert Ok(row) =
    storage.writing(scope, fn(conn) {
      use grant <- result.try(selection.acquire_effective_grant_in(
        scope,
        conn,
        "s",
        True,
      ))
      let assert Some(token) = grant
      use _ <- result.try(sql.bind(
        conn,
        "s",
        token,
        dest.endpoint,
        dest.workspace,
        dest.human,
        dest.assistant,
        "remote-1",
        0,
        0,
      ))
      // With no Discord bot attached (epoch = ""), attachment Ok(#(None, "")) permits export.
      let ok_access = ledger.Access(scope, fn(_) { Ok(#(None, "")) })
      let assert Ok(row) = ledger.current_in(ok_access, True, conn, "s", loaded)
      assert row.session == "s"

      // When Discord attachment state is unavailable, owner memory fails closed.
      let unavailable_access =
        ledger.Access(scope, fn(_) {
          Error("Discord attachment state is unavailable")
        })
      let assert Error("Discord attachment state is unavailable") =
        ledger.current_in(unavailable_access, True, conn, "s", loaded)
      Ok(row)
    })
  // Owner-memory export capture also refuses to enqueue when attachment is unavailable.
  let unavailable_access =
    ledger.Access(scope, fn(_) {
      Error("Discord attachment state is unavailable")
    })
  let assert Error("Discord attachment state is unavailable") =
    ledger.capture(unavailable_access, row)
  let assert Ok(None) =
    storage.reading(scope, fn(conn) {
      sql.pending(conn, "s") |> albedo_sqlite.optional_first
    })
  stop_peers()
  assert store.close(db) == Ok(Nil)
}

pub fn honcho_extension_fails_closed_when_discord_is_quarantined_test() -> Nil {
  use _ <- with_home("{\"honcho\":{\"workspace\":\"w\",\"humanPeer\":\"h\"}}")

  // Discord is installed alongside Honcho, then quarantined (excluded from retain).
  let db = test_store()
  let assert Ok(#(reg, stop_peers)) = peers.start(["honcho", "discord"])
  let startup =
    extension.Startup(
      dummy_inbox(),
      fn(_, _, _) { Nil },
      honcho_selection(),
      reg,
      storage.host(db),
      kernel.no_events(),
      editor_mcp.no_servers(),
    )
  let assert Ok(#([installed], [])) =
    extension.install([albedo_ext_honcho.extension()], ["honcho"], [], startup)
  peers.retain(reg, ["honcho"])
  assert peers.lookup_status(
      peers.scope(reg, "honcho"),
      peers.discord_gateway(),
    )
    == peers.Unavailable

  // Selection and the grant pass first, so only Discord's state can refuse.
  let scope = extension.storage_of(installed, db)
  let assert Ok(Some(_)) =
    storage.writing(scope, fn(conn) {
      selection.acquire_effective_grant_in(scope, conn, "s", True)
    })
  let route = honcho_route(installed)
  let ctx =
    tool_context(extension.session_storage_of(installed, db, "s"), reg, "s")
  let assert Error(#("honcho", "Discord attachment state is unavailable")) =
    route(ctx, "honcho.status", dynamic.properties([]))
  let assert Error(#("honcho", "Discord attachment state is unavailable")) =
    route(
      ctx,
      "honcho.ask",
      dynamic.properties([
        #(dynamic.string("question"), dynamic.string("hello")),
      ]),
    )
  let assert Some(memory) = peers.lookup(reg, peers.discord_memory())
  let assert Error("Discord attachment state is unavailable") =
    memory.prepare()(peers.DiscordEvent(
      "s",
      "bot",
      "author",
      "chan",
      "msg",
      "hello",
      None,
      None,
    ))
  stop_peers()
  assert store.close(db) == Ok(Nil)
  // When Discord is not installed at all, Honcho sees NotInstalled and proceeds.
  let db2 = test_store()
  let assert Ok(#(reg2, stop_peers2)) = peers.start(["honcho"])
  let startup2 =
    extension.Startup(
      dummy_inbox(),
      fn(_, _, _) { Nil },
      honcho_selection(),
      reg2,
      storage.host(db2),
      kernel.no_events(),
      editor_mcp.no_servers(),
    )
  let assert Ok(#([installed2], [])) =
    extension.install([albedo_ext_honcho.extension()], ["honcho"], [], startup2)
  assert peers.lookup_status(
      peers.scope(reg2, "honcho"),
      peers.discord_gateway(),
    )
    == peers.NotInstalled
  let route2 = honcho_route(installed2)
  let ctx2 =
    tool_context(extension.session_storage_of(installed2, db2, "s"), reg2, "s")
  let assert Ok(_) = route2(ctx2, "honcho.status", dynamic.properties([]))
  let assert Some(memory2) = peers.lookup(reg2, peers.discord_memory())
  let assert Ok(False) =
    memory2.prepare()(peers.DiscordEvent(
      "s",
      "bot",
      "author",
      "chan",
      "msg",
      "hello",
      None,
      None,
    ))
  stop_peers2()
  assert store.close(db2) == Ok(Nil)
}

/// A `!recall` job can be authorized while the Discord bot is still
/// connecting. A reply refused before anything reached Discord must keep the
/// job for a retry; any send that began, or a dispatch interrupted by a
/// restart, must consume it so the answer is never published twice.
pub fn recall_reply_refused_before_sending_is_kept_and_sent_at_most_once_test() -> Nil {
  use _ <- with_home("{\"honcho\":{\"workspace\":\"w\",\"humanPeer\":\"h\"}}")
  let db = test_store()
  let assert Ok(#(reg, stop_peers)) = peers.start(["honcho"])
  let scope = install_without_worker(reg, db)
  let access = ledger.Access(scope, fn(_) { Ok(#(Some("bot"), "epoch")) })
  let allowed: discord.Allowed = fn(_, _, _, _, _) { Ok(True) }
  let enqueue = fn(message) {
    let destination = config.discord()
    let assert Ok(True) =
      storage.writing(scope, fn(conn) {
        discord.capture(
          scope,
          conn,
          destination,
          access.attachment,
          discord.Event(
            "s",
            "bot",
            "author",
            "chan",
            message,
            "!recall what?",
            Some("what?"),
            None,
          ),
        )
      })
    Nil
  }
  let pending = fn() {
    let assert Ok(job) =
      storage.reading(scope, discord_sql.pending(_, "s"))
      |> albedo_sqlite.optional_first
    job
  }
  let sends = process.new_subject()
  let replying = fn(outcome) {
    fn(_, _, _, _, answer) {
      process.send(sends, answer)
      outcome
    }
  }
  let sent = fn() { drain(sends, []) }

  // The bot is not connected yet: nothing reached Discord, so the job stays.
  enqueue("early")
  let assert Some(job) = pending()
  let assert Error(client.Retry(_)) =
    discord.send_recall(
      allowed,
      access,
      job,
      "remembered",
      replying(Error(peers.NotSent("offline"))),
    )
  let assert Some(kept) = pending()
  assert kept.attempted == 0
  // Once it is online the answer goes out, and the job is consumed.
  let assert Ok(Nil) =
    discord.send_recall(allowed, access, kept, "remembered", replying(Ok(Nil)))
  assert pending() == None
  assert sent() == ["remembered", "remembered"]

  // A send that began and failed is not repeated.
  enqueue("lost")
  let assert Some(job) = pending()
  let assert Error(client.Refused(_)) =
    discord.send_recall(
      allowed,
      access,
      job,
      "remembered",
      replying(Error(peers.MaybeSent("timed out"))),
    )
  assert pending() == None

  // A dispatch a restart interrupted is dropped without sending, even while
  // its retry deadline is still ahead.
  enqueue("interrupted")
  let assert Some(job) = pending()
  let assert Ok(Nil) = storage.writing(scope, discord_sql.attempt(_, 1, job.id))
  let assert Ok(Nil) =
    storage.writing(scope, discord_sql.retry(
      _,
      albedo_clock.system_ms() + 60_000,
      job.id,
    ))
  let assert Ok(discord.More) =
    discord.step(allowed, access, "s", replying(Ok(Nil)))
  assert pending() == None
  assert sent() == ["remembered"]
  stop_peers()
  assert store.close(db) == Ok(Nil)
}

fn install_without_worker(
  reg: peers.Peers,
  db: store.Store,
) -> storage.Storage {
  let startup =
    extension.Startup(
      dummy_inbox(),
      fn(_, _, _) { Nil },
      honcho_selection(),
      reg,
      storage.host(db),
      kernel.no_events(),
      editor_mcp.no_servers(),
    )
  // Without its startup plugin no delivery worker runs, so only this test
  // steps the job.
  let honcho = albedo_ext_honcho.extension()
  let honcho =
    extension.Extension(
      ..honcho,
      plugins: list.filter(honcho.plugins, fn(plugin) {
        case plugin {
          extension.StartupPlugin(_) -> False
          _ -> True
        }
      }),
    )
  let assert Ok(#([installed], [])) =
    extension.install([honcho], ["honcho"], [], startup)
  extension.storage_of(installed, db)
}

fn drain(sends: process.Subject(String), seen: List(String)) -> List(String) {
  case process.receive(sends, 0) {
    Ok(answer) -> drain(sends, [answer, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

/// `honcho.ask` creates the remote session only while the session has never
/// delivered a turn. After a delivery, a 404 means Honcho lost the session,
/// and recreating it would answer from an empty session instead of failing.
pub fn ask_creates_a_missing_remote_session_only_before_the_first_delivery_test() -> Nil {
  let paths = process.new_subject()
  let #(url, stop_server) =
    albedo_ext_honcho_runtime_test.start_http_server(fn(path, body) {
      process.send(paths, path)
      case string.ends_with(path, "/chat") {
        True -> #(404, "{}")
        False -> {
          let assert Ok(id) = json.parse(body, decode.at(["id"], decode.string))
          #(200, json.to_string(json.object([#("id", json.string(id))])))
        }
      }
    })
  use home <- with_home(
    "{\"honcho\":{\"endpoint\":\""
    <> url
    <> "\",\"workspace\":\"w\",\"humanPeer\":\"h\",\"assistantPeer\":\"a\"}}",
  )
  let assert Ok(Nil) =
    albedo_file.write_private(albedo_file.join(home, "creds.json"), <<
      "{\"accounts\":{\"honcho\":{\"_albedo_account_id\":\"acc\",\"apiKey\":\"key\"}}}":utf8,
    >>)
  let db = test_store()
  let assert Ok(#(reg, stop_peers)) = peers.start(["honcho"])
  let startup =
    extension.Startup(
      dummy_inbox(),
      fn(_, _, _) { Nil },
      honcho_selection(),
      reg,
      storage.host(db),
      kernel.no_events(),
      editor_mcp.no_servers(),
    )
  let assert Ok(#([installed], [])) =
    extension.install([albedo_ext_honcho.extension()], ["honcho"], [], startup)
  let scope = extension.storage_of(installed, db)
  let assert Ok(loaded) = config.owner_config()
  let dest = config.owner_destination(loaded)
  let assert Ok(token) =
    storage.writing(scope, fn(conn) {
      use grant <- result.try(selection.acquire_effective_grant_in(
        scope,
        conn,
        "s",
        True,
      ))
      let assert Some(token) = grant
      use _ <- result.map(sql.bind(
        conn,
        "s",
        token,
        dest.endpoint,
        dest.workspace,
        dest.human,
        dest.assistant,
        "remote-1",
        0,
        0,
      ))
      token
    })
  let route = honcho_route(installed)
  let ctx =
    tool_context(extension.session_storage_of(installed, db, "s"), reg, "s")
  let ask = fn() {
    route(
      ctx,
      "honcho.ask",
      dynamic.properties([
        #(dynamic.string("question"), dynamic.string("what do I prefer?")),
      ]),
    )
  }
  let chat = "/v3/workspaces/w/peers/h/chat"

  // Before any delivery the session is created, then asked again.
  let assert Error(#("honcho", _)) = ask()
  assert drain(paths, [])
    == [
      chat,
      "/v3/workspaces",
      "/v3/workspaces/w/peers",
      "/v3/workspaces/w/peers",
      "/v3/workspaces/w/sessions",
      chat,
    ]

  // After a delivery the missing session is reported, not recreated.
  let assert Ok(Nil) =
    storage.writing(scope, sql.record_success(_, 1, "s", token))
  let assert Error(#("honcho", _)) = ask()
  assert drain(paths, []) == [chat]
  stop_peers()
  stop_server()
  assert store.close(db) == Ok(Nil)
}
