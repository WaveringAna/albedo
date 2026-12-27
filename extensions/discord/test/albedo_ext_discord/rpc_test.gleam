//// Paging Discord media through `rpc.media_chunk_at` and `rpc.media_at`.
////
//// Defects: requesting without bounded `max_bytes`, returning or accepting a
//// page larger than `media_page_bytes`, wrong chunk slicing or `next_offset`
//// alignment across pages, allowing negative offsets to hit the bot, or
//// joining pages whose total exceeds the 20 MiB cap.
////
//// And `discord.edit` and `discord.delete` through `rpc.handle`. Defects:
//// asking Discord to change a message already known to be someone else's,
//// trusting an unknown author, or keeping a changed message's old text.

import albedo_ext_discord/actions/interactions
import albedo_ext_discord/extension
import albedo_ext_discord/gateway/manager
import albedo_ext_discord/gateway/port
import albedo_ext_discord/ledger
import albedo_ext_discord/messages/media_refs
import albedo_ext_discord/messages/refs
import albedo_ext_discord/rpc
import albedo_ext_discord/table_fixture
import albedo_property
import albedo_sdk/core_tables
import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/input
import albedo_sdk/mail
import albedo_sdk/session_info.{Standing}
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set
import gleam/string
import qcheck
import sqlight

const cap = rpc.media_page_bytes

const session = "rpc-media-session"

const self = "900000000000000001"

const channel = "300000000000000001"

type MediaCall {
  MediaCall(offset: Int, max_bytes: Int)
}

type ServerMessage {
  SetFile(bytes: BitArray)
  SetHandler(handler: fn(Int, Int) -> Result(Dynamic, String))
  TakeCalls(reply: Subject(List(MediaCall)))
  Ask(offset: Int, max_bytes: Int, reply: Subject(Result(Dynamic, String)))
  SetAnswer(answer: fn(String) -> Result(Dynamic, String))
  TakeOps(reply: Subject(List(String)))
  Request(op: String, reply: Subject(Result(Dynamic, String)))
}

type ServerState {
  ServerState(
    handler: fn(Int, Int) -> Result(Dynamic, String),
    calls: List(MediaCall),
    answer: fn(String) -> Result(Dynamic, String),
    ops: List(String),
  )
}

fn slice_handler(bytes: BitArray) -> fn(Int, Int) -> Result(Dynamic, String) {
  let total = bit_array.byte_size(bytes)
  fn(offset, max_bytes) {
    case offset < 0 {
      True -> Error("offset must be nonnegative")
      False ->
        case offset > 0 && offset > total {
          True -> Error("offset is past the end of that discord file")
          False -> {
            let remaining = total - offset
            let count = int.min(remaining, max_bytes)
            let chunk =
              bit_array.slice(bytes, offset, count) |> result.unwrap(<<>>)
            let end = offset + count
            let next_offset = case end < total {
              True -> Some(end)
              False -> None
            }
            Ok(media_json(chunk, next_offset))
          }
        }
    }
  }
}

fn media_json(chunk: BitArray, next_offset: Option(Int)) -> Dynamic {
  let payload =
    json.object([
      #("data", json.string(bit_array.base64_encode(chunk, True))),
      #("next_offset", json.nullable(next_offset, json.int)),
    ])
  let assert Ok(dyn) = json.parse(json.to_string(payload), decode.dynamic)
  dyn
}

fn start_server() -> Subject(ServerMessage) {
  let assert Ok(started) =
    actor.new(
      ServerState(slice_handler(<<>>), [], fn(_) { Error("no answer set") }, []),
    )
    |> actor.on_message(fn(state, msg) {
      case msg {
        SetFile(bytes) ->
          actor.continue(
            ServerState(..state, handler: slice_handler(bytes), calls: []),
          )
        SetHandler(handler) ->
          actor.continue(ServerState(..state, handler:, calls: []))
        TakeCalls(reply) -> {
          process.send(reply, list.reverse(state.calls))
          actor.continue(ServerState(..state, calls: []))
        }
        Ask(offset, max_bytes, reply) -> {
          let calls = [MediaCall(offset, max_bytes), ..state.calls]
          process.send(reply, state.handler(offset, max_bytes))
          actor.continue(ServerState(..state, calls:))
        }
        SetAnswer(answer) ->
          actor.continue(ServerState(..state, answer:, ops: []))
        TakeOps(reply) -> {
          process.send(reply, list.reverse(state.ops))
          actor.continue(ServerState(..state, ops: []))
        }
        Request(op, reply) -> {
          process.send(reply, state.answer(op))
          actor.continue(ServerState(..state, ops: [op, ..state.ops]))
        }
      }
    })
    |> actor.start
  started.data
}

fn noop_inbox() -> input.Inbox {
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

fn test_tables() -> core_tables.Tables {
  let tables = table_fixture.unavailable()
  core_tables.Tables(
    ..tables,
    sessions: core_tables.Sessions(
      ..tables.sessions,
      standing: fn(_, _) { Ok(Some(Standing(importing: False, moved: False))) },
      importing: fn(_, _) { Ok(set.new()) },
    ),
    images: core_tables.Images(..tables.images, insert: fn(_, _) { Ok(Nil) }),
  )
}

fn with_fixture(
  run: fn(manager.Manager, storage.Storage, String, Subject(ServerMessage)) ->
    Nil,
) -> Nil {
  let home = "/tmp/albedo-discord-rpc-" <> mail.new_id()
  let _ = make_dir(home)
  let inbox = noop_inbox()
  let assert Ok(ledger_store) =
    store.start(
      ":memory:",
      fn(conn) {
        use _ <- result.try(
          albedo_sqlite.run(
            "CREATE TABLE sessions (id TEXT PRIMARY KEY)",
            on: conn,
            with: [],
          ),
        )
        use _ <- result.try(extension_sql.create_session_extensions(conn))
        grants.publish_in(conn, ["discord"])
      },
      test_tables(),
    )
  let db = storage.new(ledger_store, "discord", ledger.tables)
  let db = storage.declare(db, extension.uses)
  let assert Ok(Nil) = ledger.initialise(db, inbox)
  let assert Ok(_) =
    store.writing(ledger_store, fn(conn) {
      albedo_sqlite.run("INSERT INTO sessions(id) VALUES(?)", on: conn, with: [
        sqlight.text(session),
      ])
    })
  let assert Ok(_) =
    ledger.create_at(
      db,
      home,
      session,
      "bot",
      "MTIzNDU2Nzg5MDEyMzQ1Njc.X.Y",
      "100000000000000001",
    )
  let server = start_server()
  let ready = process.new_subject()
  let opener: port.Opener = fn(_env, on_line) {
    let pid = process.spawn_unlinked(fn() { process.sleep_forever() })
    process.send(ready, on_line)
    let call = fn(fields: List(#(String, json.Json)), _timeout: Int) {
      let encoded = json.to_string(json.object(fields))
      let decoder = {
        use op <- decode.field("op", decode.string)
        use offset <- decode.field("offset", decode.int)
        use max_bytes <- decode.field("max_bytes", decode.int)
        decode.success(#(op, offset, max_bytes))
      }
      case json.parse(encoded, decoder) {
        Ok(#("media", offset, max_bytes)) ->
          actor.call(server, 5000, Ask(offset, max_bytes, _))
        _ -> {
          let assert Ok(op) =
            json.parse(encoded, decode.at(["op"], decode.string))
          actor.call(server, 5000, Request(op, _))
        }
      }
    }
    let stop = fn() { process.kill(pid) }
    Ok(port.Bot(pid, call, stop, stop))
  }
  let gateway = manager.new()
  let assert Ok(_) =
    manager.start_with(
      gateway,
      db,
      home,
      inbox,
      fn(_, _, _) { Nil },
      fn(_) { True },
      opener,
      None,
    )
  manager.reconcile(gateway)
  let assert Ok(on_line) = process.receive(ready, 5000)
  on_line(
    "{\"type\":\"status\",\"state\":\"online\",\"application_id\":\""
    <> self
    <> "\",\"user\":{\"id\":\""
    <> self
    <> "\",\"username\":\"albedo-bot\"}}",
  )
  run(gateway, db, home, server)
  let assert Ok(mgr_pid) = manager.pid(gateway)
  process.unlink(mgr_pid)
  process.kill(mgr_pid)
  let _ = del_dir_r(home)
  Nil
}

fn emote_ref() -> String {
  let assert [emote] = media_refs.emotes("<:wave:12345678901234567>")
  emote.ref
}

/// Sizes around the page boundaries, so paging covers none, one, and several.
fn sizes() -> qcheck.Generator(Int) {
  qcheck.from_generators(qcheck.return(0), [
    qcheck.return(1),
    qcheck.return(cap - 1),
    qcheck.return(cap),
    qcheck.return(cap + 1),
    qcheck.return(2 * cap + 7),
  ])
}

fn file(size: Int) -> BitArray {
  bit_array.from_string(string.repeat("albedo", size / 6 + 1))
  |> bit_array.slice(0, size)
  |> result.unwrap(<<>>)
}

fn walk(
  gateway: manager.Manager,
  db: storage.Storage,
  home: String,
  ref: String,
  offset: Int,
  pages: List(BitArray),
) -> List(BitArray) {
  let assert Ok(#(page, next)) =
    rpc.media_chunk_at(gateway, db, home, session, ref, offset)
  assert bit_array.byte_size(page) <= cap
  case next {
    Some(next) -> {
      assert next > offset
      walk(gateway, db, home, ref, next, [page, ..pages])
    }
    None -> list.reverse([page, ..pages])
  }
}

pub fn pages_from_any_offset_join_back_to_the_file_test_() -> albedo_property.Timed {
  use <- albedo_property.within(500)
  use gateway, db, home, server <- with_fixture
  let ref = emote_ref()
  use #(size, offset) <- albedo_property.run(
    20,
    qcheck.tuple2(sizes(), qcheck.bounded_int(from: 0, to: cap + 3)),
  )
  let bytes = file(size)
  actor.send(server, SetFile(bytes))
  let offset = int.min(offset, size)
  let tail =
    bit_array.slice(bytes, offset, size - offset) |> result.unwrap(<<>>)
  assert bit_array.concat(walk(gateway, db, home, ref, offset, [])) == tail
  let calls = actor.call(server, 5000, TakeCalls)
  assert list.all(calls, fn(c) { c.max_bytes == cap })
  assert rpc.media_at(gateway, db, home, session, ref) == Ok(bytes)
}

pub fn a_page_is_one_frame_and_the_last_claims_no_next_test_() -> albedo_property.Timed {
  use <- albedo_property.within(500)
  use gateway, db, home, server <- with_fixture
  let ref = emote_ref()
  use size <- albedo_property.run(20, sizes())
  let bytes = file(size)
  actor.send(server, SetFile(bytes))
  let pages = walk(gateway, db, home, ref, 0, [])
  // An empty file still answers one empty page.
  assert list.length(pages) == int.max(1, { size + cap - 1 } / cap)
  let assert Ok(#(_, next)) =
    rpc.media_chunk_at(gateway, db, home, session, ref, 0)
  case size <= cap {
    True -> {
      assert next == None
    }
    False -> {
      assert next == Some(cap)
    }
  }
}

pub fn invalid_offsets_and_bad_bot_chunks_are_refused_test() -> Nil {
  use gateway, db, home, server <- with_fixture
  let ref = emote_ref()
  actor.send(server, SetFile(file(9)))
  // Negative offset is refused locally before contacting the bot.
  assert rpc.media_chunk_at(gateway, db, home, session, ref, -1)
    == Error(#("invalid", "offset must be nonnegative"))
  assert actor.call(server, 5000, TakeCalls) == []
  assert rpc.media_chunk_at(gateway, db, home, session, ref, 9)
    == Ok(#(<<>>, None))
  assert rpc.media_chunk_at(gateway, db, home, session, ref, 10)
    == Error(#("discord", "offset is past the end of that discord file"))

  // A page larger than `media_page_bytes` is refused.
  let oversized = file(cap + 1)
  actor.send(server, SetHandler(fn(_, _) { Ok(media_json(oversized, None)) }))
  let assert Error(#("discord", _)) =
    rpc.media_chunk_at(gateway, db, home, session, ref, 0)

  // Non-progressing or misaligned `next_offset` is refused.
  actor.send(
    server,
    SetHandler(fn(_, _) { Ok(media_json(<<1, 2, 3>>, Some(0))) }),
  )
  let assert Error(#("discord", _)) =
    rpc.media_chunk_at(gateway, db, home, session, ref, 0)
  actor.send(
    server,
    SetHandler(fn(_, _) { Ok(media_json(<<1, 2, 3>>, Some(99))) }),
  )
  let assert Error(#("discord", _)) =
    rpc.media_chunk_at(gateway, db, home, session, ref, 0)

  // Total exceeding 20 MiB is refused.
  let full_page = file(cap)
  actor.send(
    server,
    SetHandler(fn(offset, _) {
      case offset < 4 * cap {
        True -> Ok(media_json(full_page, Some(offset + cap)))
        False -> Ok(media_json(<<1>>, None))
      }
    }),
  )
  assert rpc.media_at(gateway, db, home, session, ref)
    == Error(#("invalid", "that discord file is bigger than 20 MiB"))
}

fn message_json(id: String, author: String, content: String) -> Dynamic {
  let assert Ok(message) =
    json.object([
      #("id", json.string(id)),
      #("channel_id", json.string(channel)),
      #("content", json.string(content)),
      #("author", json.object([#("id", json.string(author))])),
    ])
    |> json.to_string
    |> json.parse(decode.dynamic)
  message
}

/// Calls a method on a message, with an edit's text when there is one.
fn act(
  gateway: manager.Manager,
  db: storage.Storage,
  method: String,
  message: String,
  text: List(#(String, json.Json)),
) -> Result(String, #(String, String)) {
  let assert Ok(args) =
    json.object([
      #("channel", json.string(channel)),
      #("message", json.string(message)),
      ..text
    ])
    |> json.to_string
    |> json.parse(decode.dynamic)
  rpc.handle(gateway, db, session, method, args) |> result.map(json.to_string)
}

/// Meets message `id` of the test channel, and answers what is recorded.
fn meet(
  db: storage.Storage,
  bot: String,
  id: String,
  author: Option(String),
  excerpt: Option(String),
) -> refs.Message {
  let assert Ok(met) =
    storage.query(db, refs.message(_, bot, channel, id, author, None, excerpt))
  met
}

pub fn only_the_bots_own_messages_change_and_their_old_text_goes_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use gateway, db, home, server <- with_fixture
  let assert Ok(ledger.Bot(id: bot, ..)) =
    ledger.for_session_at(db, home, session)
  let new_text = [#("text", json.string("new"))]
  let own = "500000000000000001"
  let theirs = "500000000000000002"
  let unknown = "500000000000000003"
  let answering = fn(id, author) {
    actor.send(
      server,
      SetAnswer(fn(op) {
        case op {
          "delete" -> Ok(dynamic.nil())
          _ -> Ok(message_json(id, author, "new"))
        }
      }),
    )
  }

  // A channel the bot does not see is refused, as for `send`.
  let assert Error(#("denied", _)) =
    act(gateway, db, "discord.edit", own, new_text)
  let assert Ok(Nil) = ledger.note_sent(db, bot, channel, own)
  assert meet(db, bot, own, Some(self), Some("old")).number == 1
  assert meet(db, bot, theirs, Some("1"), Some("theirs")).number == 2
  assert meet(db, bot, unknown, None, None).number == 3

  // Someone else's is refused before the bot process is asked.
  answering(theirs, "1")
  let refused = Error(#("denied", "message 2 was not sent by this bot"))
  assert act(gateway, db, "discord.edit", "2", new_text) == refused
  assert act(gateway, db, "discord.delete", "2", []) == refused
  let assert Error(#("not_found", "no message 9 in that channel" <> _)) =
    act(gateway, db, "discord.delete", "9", [])
  assert actor.call(server, 5000, TakeOps) == []

  // An author nobody recorded is looked up before anything changes.
  answering(unknown, "1")
  assert act(gateway, db, "discord.delete", "3", [])
    == Error(#("denied", "message 3 was not sent by this bot"))
  assert actor.call(server, 5000, TakeOps) == ["reveal"]
  answering(unknown, self)
  assert act(gateway, db, "discord.edit", "3", new_text) == Ok("null")
  assert actor.call(server, 5000, TakeOps) == ["reveal", "edit"]

  // A refusal is reported as it came and leaves the recorded text.
  actor.send(server, SetAnswer(fn(_) { Error("HTTP 403: Missing Access") }))
  assert act(gateway, db, "discord.edit", "1", new_text)
    == Error(#("discord", "HTTP 403: Missing Access"))
  assert act(gateway, db, "discord.delete", "1", [])
    == Error(#("discord", "HTTP 403: Missing Access"))
  assert meet(db, bot, own, None, None).excerpt == Some("old")

  answering(own, self)
  assert act(gateway, db, "discord.edit", "1", new_text) == Ok("null")
  assert meet(db, bot, own, None, None).excerpt == Some("new")
  assert act(gateway, db, "discord.delete", "1", []) == Ok("null")
  assert actor.call(server, 5000, TakeOps) == ["edit", "delete"]
  let deleted = Error(#("not_found", "message 1 was deleted"))
  assert act(gateway, db, "discord.edit", "1", new_text) == deleted
  assert act(gateway, db, "discord.delete", own, [])
    == Error(#("not_found", "message " <> own <> " was deleted"))
  // A late read of the message does not bring its text or number back.
  let late = meet(db, bot, own, Some(self), Some("new"))
  assert #(late.number, late.excerpt) == #(1, None)

  // A deleted message still marks a place in the history, and nothing else.
  actor.send(
    server,
    SetAnswer(fn(op) {
      assert op == "history"
      Ok(dynamic.list([]))
    }),
  )
  let assert Ok(args) =
    json.object([
      #("channel", json.string(channel)),
      #("before", json.string("1")),
    ])
    |> json.to_string
    |> json.parse(decode.dynamic)
  assert rpc.handle(gateway, db, session, "discord.history", args)
    |> result.map(json.to_string)
    == Ok("[]")
  assert act(gateway, db, "discord.reveal", "1", []) == deleted

  // Last, since the manager's sweep redraws a card with no open set.
  let assert Ok(Nil) = interactions.record(db, bot, "q_1", channel, unknown)
  let assert Error(#("invalid", "message 3 is a question card" <> _)) =
    act(gateway, db, "discord.edit", "3", new_text)
  Nil
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
