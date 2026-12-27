//// Token storage in `creds.json`, additive SQLite fallback, epoch rotation,
//// missing-token re-arming, transfer redaction, and `sdk_selection` gating.
////
//// Defects: storing tokens in SQLite or omitting them from `creds.json`, failing
//// to clean `creds.json` or wiping unrelated keys on delete, dropping SQLite
//// fallback for unmigrated bots, skipping explicit `discord_memory_epochs`
//// rotation on token patch when SQLite stays `""`, rotating epochs on a
//// metadata-only patch, launching a moved bot with an empty token, omitting
//// token redaction or rewrites on transfer, or bypassing `deliverable` /
//// `deliverable_in` gates in `ingest` or `manager`.

import albedo_ext_discord/extension
import albedo_ext_discord/gateway/manager
import albedo_ext_discord/gateway/port
import albedo_ext_discord/ledger
import albedo_ext_discord/messages/ingest
import albedo_ext_discord/messages/memory
import albedo_ext_discord/table_fixture
import albedo_ext_discord/transfer
import albedo_property
import albedo_sdk/core_tables
import albedo_sdk/credentials
import albedo_sdk/editor_mcp
import albedo_sdk/extension as sdk_extension
import albedo_sdk/extension/grants
import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/input
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/mail
import albedo_sdk/peers
import albedo_sdk/selection as sdk_selection
import albedo_sdk/session_info.{type Standing, Standing}
import albedo_sdk/settings
import albedo_sdk/settings_store
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transfer as sdk_transfer
import albedo_sqlite
import gleam/bit_array
import gleam/dict.{type Dict}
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

const session = "discord-s1"

const owner_id = "100000000000000001"

const dm_channel = "200000000000000002"

const tok_a = "MTIzNDU2Nzg5MDEyMzQ1Njc.X.alpha"

const app_a = "12345678901234567"

const tok_b = "OTg3NjU0MzIxMDk4NzY1NA.Y.beta"

const app_b = "9876543210987654"

const tok_c = "MTEyMjMzNDQ1NTY2Nzc4ODk.Z.gamma"

const app_c = "11223344556677889"

type InboxEvent {
  Posted(id: String)
  Deferred(group: String)
}

type InboxBox {
  InboxBox(inbox: input.Inbox, take: fn() -> List(InboxEvent))
}

fn recording_inbox() -> InboxBox {
  let assert Ok(started) =
    actor.new([])
    |> actor.on_message(record_inbox_event)
    |> actor.start
  let box = started.data
  let inbox =
    input.Inbox(
      initialise: fn(_) { Ok(Nil) },
      post: fn(_, item) {
        actor.send(box, Ok(Posted(item.text)))
        Ok(True)
      },
      post_in: fn(_, item) {
        actor.send(box, Ok(Posted(item.text)))
        Ok(True)
      },
      post_image_event_in: fn(_, item) {
        actor.send(box, Ok(Posted(item.text)))
        Ok(True)
      },
      defer_events_in: fn(_, _, group, _) {
        actor.send(box, Ok(Deferred(group)))
        Ok(Nil)
      },
      withdraw: fn(_, _, _) { Ok(False) },
      waiting: fn(_, _, _) { Ok([]) },
    )
  InboxBox(inbox:, take: fn() { actor.call(box, 5000, Error) })
}

fn record_inbox_event(
  events: List(InboxEvent),
  msg: Result(InboxEvent, Subject(List(InboxEvent))),
) -> actor.Next(List(InboxEvent), Result(InboxEvent, Subject(List(InboxEvent)))) {
  case msg {
    Ok(event) -> actor.continue([event, ..events])
    Error(reply) -> {
      process.send(reply, list.reverse(events))
      actor.continue([])
    }
  }
}

type TestTablesConfig {
  TestTablesConfig(
    /// The extensions enabled by default, as the daemon published them.
    defaults: List(String),
    standing: fn() -> Option(Standing),
  )
}

fn make_tables(cfg: TestTablesConfig) -> core_tables.Tables {
  let tables = table_fixture.unavailable()
  core_tables.Tables(
    ..tables,
    sessions: core_tables.Sessions(
      ..tables.sessions,
      standing: fn(_, _) { Ok(cfg.standing()) },
      importing: fn(_, _) {
        case cfg.standing() {
          Some(Standing(importing: True, ..)) -> Ok(set.from_list([session]))
          _ -> Ok(set.new())
        }
      },
    ),
    mail: core_tables.Mail(..tables.mail, statuses: fn(_, _) { Ok([]) }),
    images: core_tables.Images(..tables.images, insert: fn(_, _) { Ok(Nil) }),
    trace: core_tables.untraced(),
    transfers: core_tables.Transfers(occurrence: fn(_, _, _, _) { Ok(None) }),
  )
}

type Fixture {
  Fixture(
    home: String,
    ledger_store: store.Store,
    db: storage.Storage,
    inbox: InboxBox,
  )
}

fn with_store(cfg: TestTablesConfig, run: fn(Fixture) -> Nil) -> Nil {
  let home = "/tmp/albedo-discord-cs-" <> mail.new_id()
  let _ = make_dir(home)
  let inbox = recording_inbox()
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
        grants.publish_in(conn, cfg.defaults)
      },
      make_tables(cfg),
    )
  let db = storage.new(ledger_store, "discord", ledger.tables)
  let db = storage.declare(db, extension.uses)
  let assert Ok(Nil) = ledger.initialise(db, inbox.inbox)
  let assert Ok(_) =
    store.writing(ledger_store, fn(conn) {
      albedo_sqlite.run("INSERT INTO sessions(id) VALUES(?)", on: conn, with: [
        sqlight.text(session),
      ])
    })
  run(Fixture(home:, ledger_store:, db:, inbox:))
  let _ = del_dir_r(home)
  Nil
}

fn dm_message(
  id: String,
  author_id: String,
  content: String,
) -> ingest.Message {
  let payload =
    json.object([
      #("id", json.string(id)),
      #("channel_id", json.string(dm_channel)),
      #("is_dm", json.bool(True)),
      #("content", json.string(content)),
      #(
        "author",
        json.object([
          #("id", json.string(author_id)),
          #("username", json.string("alice")),
        ]),
      ),
    ])
  let assert Ok(msg) = json.parse(json.to_string(payload), ingest.decoder())
  msg
}

fn dm_reaction(id: String, message_id: String) -> ingest.Reaction {
  ingest.Reaction(
    id: id,
    message_id: message_id,
    channel_id: dm_channel,
    guild_id: None,
    guild_name: None,
    channel_name: None,
    parent_id: None,
    author: ingest.Author(
      id: owner_id,
      username: "owner",
      bot: False,
      global_name: None,
    ),
    nick: None,
    emoji: "wave",
    message_author_id: None,
  )
}

fn wake_hooks() -> #(memory.Hooks, Subject(String)) {
  let woke = process.new_subject()
  let hooks =
    memory.Hooks(
      settled: fn() { True },
      prepare: fn() { fn(_, _) { Ok(True) } },
      wake: fn(s) { process.send(woke, s) },
    )
  #(hooks, woke)
}

type Launch {
  Launch(token: String, line: fn(String) -> Nil)
}

fn fake_opener(launches: Subject(Launch)) -> port.Opener {
  fn(env, on_line) {
    let assert Ok(token) = list.key_find(env, "ALBEDO_DISCORD_TOKEN")
    let pid = process.spawn_unlinked(fn() { process.sleep_forever() })
    process.send(launches, Launch(token, on_line))
    let call = fn(fields: List(#(String, json.Json)), _timeout: Int) {
      let encoded = json.to_string(json.object(fields))
      case
        json.parse(encoded, {
          use op <- decode.field("op", decode.string)
          decode.success(op)
        })
      {
        Ok("send") -> {
          let payload = json.object([#("ids", json.array(["1"], json.string))])
          let assert Ok(dyn) =
            json.parse(json.to_string(payload), decode.dynamic)
          Ok(dyn)
        }
        _ -> Error("fake")
      }
    }
    let stop = fn() { process.kill(pid) }
    Ok(port.Bot(pid, call, stop, stop))
  }
}

fn stop_manager(gateway: manager.Manager) -> Nil {
  let assert Ok(pid) = manager.pid(gateway)
  process.unlink(pid)
  process.kill(pid)
}

fn read_creds_raw(home: String) -> Dict(String, Dynamic) {
  let assert Ok(bytes) = read_file(home <> "/creds.json")
  let assert Ok(doc) =
    json.parse_bits(bytes, decode.dict(decode.string, decode.dynamic))
  doc
}

/// Each bot's staged tokens in creds.json, by the name they are staged under.
fn read_discord_creds(home: String) -> Dict(String, Dict(String, Dynamic)) {
  let doc = read_creds_raw(home)
  case dict.get(doc, "discord") {
    Error(Nil) -> dict.new()
    Ok(section) -> {
      let assert Ok(tokens) =
        decode.run(
          section,
          decode.dict(decode.string, decode.dict(decode.string, decode.dynamic)),
        )
      tokens
    }
  }
}

/// The token the bot's SQLite column selects among the staged ones.
fn active_token(fix: Fixture, bot_id: String) -> String {
  let #(token, marker) = sqlite_token(fix.ledger_store, bot_id)
  let assert Ok(token) =
    ledger.resolve_token(ledger.tokens_at(fix.home), bot_id, token, marker)
  token
}

fn sqlite_token(
  ledger_store: store.Store,
  bot_id: String,
) -> #(String, Option(String)) {
  let assert Ok(rows) =
    store.reading(ledger_store, fn(conn) {
      albedo_sqlite.rows(
        "SELECT token, token_ref FROM discord_bots WHERE id = ?",
        on: conn,
        with: [sqlight.text(bot_id)],
        expecting: {
          use token <- decode.field(0, decode.string)
          use marker <- decode.field(1, decode.optional(decode.string))
          decode.success(#(token, marker))
        },
      )
    })
  let assert [token] = rows
  token
}

fn current_epoch(ledger_store: store.Store) -> Option(String) {
  let assert Ok(rows) =
    store.reading(ledger_store, fn(conn) {
      albedo_sqlite.rows(
        "SELECT epoch FROM discord_memory_epochs WHERE session = ?",
        on: conn,
        with: [sqlight.text(session)],
        expecting: decode.at([0], decode.string),
      )
    })
  case rows {
    [epoch] -> Some(epoch)
    [] -> None
    _ -> panic as "expected single epoch row"
  }
}

fn record_recall(
  fix: Fixture,
  bot_id: String,
  msg_id: String,
  expected_token: String,
) -> Nil {
  let #(hooks, woke) = wake_hooks()
  let assert Ok(False) =
    ingest.with_memory_at(
      fix.db,
      fix.home,
      fix.inbox.inbox,
      bot_id,
      Some(app_a),
      dm_message(msg_id, owner_id, "!recall remember this"),
      0,
      Some(hooks),
      Some(expected_token),
    )
  assert process.receive(woke, 100) == Ok(session)
  Nil
}

fn check_reply_token(
  fix: Fixture,
  bot_id: String,
  msg_id: String,
) -> Result(String, String) {
  let creds = ledger.tokens_at(fix.home)
  storage.reading(fix.db, memory.reply_token_with(
    _,
    session,
    bot_id,
    dm_channel,
    msg_id,
    creds,
  ))
}

type Op {
  PatchMeta(name: String)
  PatchToken(choice: Int)
  Recreate(choice: Int)
}

type Model {
  Model(
    active: Bool,
    bot_id: String,
    rev: Int,
    name: String,
    token: String,
    app: String,
    epoch: Option(String),
    route_msg: Option(String),
    route_valid: Bool,
    seq: Int,
  )
}

fn token_choice(choice: Int) -> #(String, String) {
  case choice {
    0 -> #(tok_a, app_a)
    1 -> #(tok_b, app_b)
    _ -> #(tok_c, app_c)
  }
}

fn ops_gen() -> qcheck.Generator(List(Op)) {
  let op =
    qcheck.from_weighted_generators(
      #(
        2,
        qcheck.map(qcheck.bounded_int(1, 50), fn(n) {
          PatchMeta("bot-" <> int.to_string(n))
        }),
      ),
      [
        #(3, qcheck.map(qcheck.bounded_int(0, 2), PatchToken)),
        #(1, qcheck.map(qcheck.bounded_int(0, 2), Recreate)),
      ],
    )
  qcheck.generic_list(op, qcheck.bounded_int(from: 2, to: 10))
}

pub fn creds_lifecycle_property_test_() -> albedo_property.Timed {
  use <- albedo_property.within(500)
  use ops <- albedo_property.run(20, ops_gen())
  use fix <- with_store(
    TestTablesConfig(defaults: ["discord"], standing: fn() {
      Some(Standing(importing: False, moved: False))
    }),
  )
  // Seed an unrelated section in creds.json and verify operations preserve it.
  let seed =
    json.object([#("other", json.object([#("k", json.string("keep"))]))])
  let _ = write_file(fix.home <> "/creds.json", json.to_string(seed))
  let assert Ok(initial) =
    ledger.create_at(fix.db, fix.home, session, "init", tok_a, owner_id)
  let init_epoch = current_epoch(fix.ledger_store)
  let assert Some(_) = init_epoch
  let route0 = "300000000000000001"
  record_recall(fix, initial.id, route0, tok_a)
  let start =
    Model(
      active: True,
      bot_id: initial.id,
      rev: initial.revision,
      name: "init",
      token: tok_a,
      app: app_a,
      epoch: init_epoch,
      route_msg: Some(route0),
      route_valid: True,
      seq: 2,
    )
  let final_state =
    list.fold(ops, start, fn(m, op) {
      let m = case op {
        PatchMeta(new_name) -> {
          let assert Ok(updated) =
            ledger.patch_at(
              fix.db,
              fix.home,
              m.bot_id,
              m.rev,
              ledger.Patch(
                name: Some(new_name),
                token: None,
                owner_id: None,
                enabled: None,
              ),
            )
          // Metadata patch must NOT rotate the epoch or invalidate old recall.
          assert current_epoch(fix.ledger_store) == m.epoch
          Model(..m, rev: updated.revision, name: new_name)
        }
        PatchToken(choice) -> {
          let #(new_tok, new_app) = token_choice(choice)
          let assert Ok(updated) =
            ledger.patch_at(
              fix.db,
              fix.home,
              m.bot_id,
              m.rev,
              ledger.Patch(
                name: None,
                token: Some(new_tok),
                owner_id: None,
                enabled: None,
              ),
            )
          let next_epoch = current_epoch(fix.ledger_store)
          assert next_epoch != m.epoch
          let assert Some(route_id) = m.route_msg
          assert result.is_error(check_reply_token(fix, m.bot_id, route_id))
          let next_route = "3000000000000000" <> int.to_string(m.seq + 10)
          record_recall(fix, m.bot_id, next_route, new_tok)
          Model(
            ..m,
            rev: updated.revision,
            token: new_tok,
            app: new_app,
            epoch: next_epoch,
            route_msg: Some(next_route),
            route_valid: True,
            seq: m.seq + 1,
          )
        }
        Recreate(choice) -> {
          let assert Ok(_) = ledger.delete_at(fix.db, fix.home, m.bot_id, m.rev)
          assert read_discord_creds(fix.home) == dict.new()
          let del_epoch = current_epoch(fix.ledger_store)
          assert del_epoch != m.epoch
          let #(new_tok, new_app) = token_choice(choice)
          let assert Ok(created) =
            ledger.create_at(
              fix.db,
              fix.home,
              session,
              "recreated",
              new_tok,
              owner_id,
            )
          let next_route = "3000000000000000" <> int.to_string(m.seq + 10)
          record_recall(fix, created.id, next_route, new_tok)
          Model(
            active: True,
            bot_id: created.id,
            rev: created.revision,
            name: "recreated",
            token: new_tok,
            app: new_app,
            epoch: current_epoch(fix.ledger_store),
            route_msg: Some(next_route),
            route_valid: True,
            seq: m.seq + 1,
          )
        }
      }
      // SQLite holds only the reference; creds.json holds just the active
      // token, the ones it replaced dropped once the change committed.
      assert { sqlite_token(fix.ledger_store, m.bot_id) }.0 != m.token
      assert active_token(fix, m.bot_id) == m.token
      assert dict.keys(read_discord_creds(fix.home)) == [m.bot_id]
      let assert Ok(staged) = dict.get(read_discord_creds(fix.home), m.bot_id)
      assert dict.size(staged) == 1
      let assert Ok(other) =
        decode.run(
          dict.get(read_creds_raw(fix.home), "other")
            |> result.unwrap(dynamic.nil()),
          decode.at(["k"], decode.string),
        )
      assert other == "keep"
      let assert Ok(bot) = ledger.find_at(fix.db, fix.home, m.bot_id)
      assert bot.application_id == Some(m.app)
      assert bot.name == m.name
      let assert Ok(runnable) = ledger.runnable_at(fix.db, fix.home)
      assert list.any(runnable, fn(r) {
        r.id == m.bot_id && r.token == Ok(m.token)
      })
      let assert Some(route_id) = m.route_msg
      assert check_reply_token(fix, m.bot_id, route_id) == Ok(m.token)
      m
    })
  let assert Ok(_) =
    ledger.delete_at(fix.db, fix.home, final_state.bot_id, final_state.rev)
  assert read_discord_creds(fix.home) == dict.new()
  assert dict.has_key(read_creds_raw(fix.home), "discord") == False
}

pub fn legacy_sqlite_fallback_and_missing_token_rearm_test() -> Nil {
  use fix <- with_store(
    TestTablesConfig(defaults: ["discord"], standing: fn() {
      Some(Standing(importing: False, moved: False))
    }),
  )
  let bot_id = "legacy-bot"
  let assert Ok(_) =
    store.writing(fix.ledger_store, fn(conn) {
      albedo_sqlite.run(
        "INSERT INTO discord_bots(id,session,name,token,owner_id) VALUES(?,?,?,?,?)",
        on: conn,
        with: [
          sqlight.text(bot_id),
          sqlight.text(session),
          sqlight.text("legacy"),
          sqlight.text(tok_a),
          sqlight.text(owner_id),
        ],
      )
    })
  let epoch0 = current_epoch(fix.ledger_store)
  let assert Ok(found) = ledger.find_at(fix.db, fix.home, bot_id)
  assert found.application_id == Some(app_a)
  let assert Ok(over) = ledger.overview_at(fix.db, fix.home, bot_id)
  assert over.bot.application_id == Some(app_a)
  let assert Ok([listed]) = ledger.list_all_at(fix.db, fix.home)
  assert listed.bot.application_id == Some(app_a)
  let assert Ok([run]) = ledger.runnable_at(fix.db, fix.home)
  assert run.token == Ok(tok_a)

  let msg1 = "400000000000000001"
  record_recall(fix, bot_id, msg1, tok_a)
  assert check_reply_token(fix, bot_id, msg1) == Ok(tok_a)

  // Metadata-only patch keeps legacy SQLite fallback intact until rotated.
  let assert Ok(patched) =
    ledger.patch_at(
      fix.db,
      fix.home,
      bot_id,
      found.revision,
      ledger.Patch(
        name: Some("legacy-renamed"),
        token: None,
        owner_id: None,
        enabled: None,
      ),
    )
  assert sqlite_token(fix.ledger_store, bot_id) == #(tok_a, None)
  assert current_epoch(fix.ledger_store) == epoch0
  assert check_reply_token(fix, bot_id, msg1) == Ok(tok_a)

  let launches = process.new_subject()
  let gateway = manager.new()
  let assert Ok(_) =
    manager.start_with(
      gateway,
      fix.db,
      fix.home,
      fix.inbox.inbox,
      fn(_, _, _) { Nil },
      fn(_) { True },
      fake_opener(launches),
      None,
    )
  manager.reconcile(gateway)
  let assert Ok(launch1) = process.receive(launches, 5000)
  assert launch1.token == tok_a

  // Rotating token migrates out of SQLite into creds.json and rotates epoch.
  let assert Ok(rotated) =
    ledger.patch_at(
      fix.db,
      fix.home,
      bot_id,
      patched.revision,
      ledger.Patch(
        name: None,
        token: Some(tok_b),
        owner_id: None,
        enabled: None,
      ),
    )
  assert { sqlite_token(fix.ledger_store, bot_id) }.0 != tok_b
  assert active_token(fix, bot_id) == tok_b
  assert current_epoch(fix.ledger_store) != epoch0
  assert result.is_error(check_reply_token(fix, bot_id, msg1))
  manager.reconcile(gateway)
  let assert Ok(launch2) = process.receive(launches, 5000)
  assert launch2.token == tok_b

  // Simulate an enabled transferred bot arriving with empty SQLite token and
  // no creds.json entry: manager stays disabled with a re-arm notice and does
  // not spawn a bot process until patched with a token.
  let assert Ok(_) =
    ledger.delete_at(fix.db, fix.home, bot_id, rotated.revision)
  let moved_id = "moved-bot"
  let assert Ok(_) =
    store.writing(fix.ledger_store, fn(conn) {
      albedo_sqlite.run(
        "INSERT INTO discord_bots(id,session,name,token,owner_id,enabled) VALUES(?,?,?,'',?,1)",
        on: conn,
        with: [
          sqlight.text(moved_id),
          sqlight.text(session),
          sqlight.text("moved"),
          sqlight.text(owner_id),
        ],
      )
    })
  manager.reconcile(gateway)
  assert process.receive(launches, 0) == Error(Nil)
  assert manager.status(gateway, moved_id)
    == manager.Status(
      "disabled",
      Some("bot token missing; edit the bot to add a token"),
      None,
      None,
    )
  assert ingest.with_memory_at(
      fix.db,
      fix.home,
      fix.inbox.inbox,
      moved_id,
      Some(app_a),
      dm_message("400000000000000002", owner_id, "hi"),
      0,
      None,
      Some(""),
    )
    == Ok(False)
  let assert Ok(_) =
    ledger.patch_at(
      fix.db,
      fix.home,
      moved_id,
      1,
      ledger.Patch(
        name: None,
        token: Some(tok_c),
        owner_id: None,
        enabled: None,
      ),
    )
  manager.reconcile(gateway)
  let assert Ok(launch3) = process.receive(launches, 5000)
  assert launch3.token == tok_c
  stop_manager(gateway)
}

/// Regression: a token edit wrote the new token before its SQLite commit, so
/// a crash between them started the replacement bot under the old revision
/// and memory epoch, and a delete removed the only token before the row. A
/// staged token takes effect only through the commit that selects it.
/// Regression: reconciliation resolved every bot's token before it applied
/// anything, so one token creds.json could not give stopped it for every
/// bot: none started, and a bot turned off kept running. Tokens now resolve
/// per bot, and the others' rows, enabled flags and standing still apply.
pub fn an_unreadable_token_stops_only_its_own_bot_test() -> Nil {
  use fix <- with_store(
    TestTablesConfig(defaults: ["discord"], standing: fn() {
      Some(Standing(importing: False, moved: False))
    }),
  )
  let reference = "albedo-creds:unreadable-token-name"
  let assert Ok(_) =
    store.writing(fix.ledger_store, fn(conn) {
      albedo_sqlite.exec("INSERT INTO sessions(id) VALUES('other-session');
         INSERT INTO discord_bots(id,session,name,token,owner_id)
           VALUES('legacy-bot','" <> session <> "','legacy','" <> tok_a <> "','" <> owner_id <> "');
         INSERT INTO discord_bots(id,session,name,token,token_ref,owner_id)
           VALUES('referenced-bot','other-session','referenced','" <> reference <> "','" <> reference <> "','" <> owner_id <> "');", on: conn)
    })
  // Only the referenced bot needs creds.json, which cannot be read.
  let _ = write_file(fix.home <> "/creds.json", "{not json")
  let launches = process.new_subject()
  let gateway = manager.new()
  let assert Ok(_) =
    manager.start_with(
      gateway,
      fix.db,
      fix.home,
      fix.inbox.inbox,
      fn(_, _, _) { Nil },
      fn(_) { True },
      fake_opener(launches),
      None,
    )
  manager.reconcile(gateway)
  let assert Ok(launch) = process.receive(launches, 2000)
  assert launch.token == tok_a
  assert manager.status(gateway, "referenced-bot").state == "disabled"
  let assert Ok(_) =
    store.writing(fix.ledger_store, fn(conn) {
      albedo_sqlite.exec(
        "UPDATE discord_bots SET enabled=0 WHERE id='legacy-bot'",
        on: conn,
      )
    })
  manager.reconcile(gateway)
  assert manager.status(gateway, "legacy-bot").state == "disabled"
  stop_manager(gateway)
}

pub fn an_uncommitted_token_change_leaves_the_bot_as_it_was_test() -> Nil {
  use fix <- with_store(
    TestTablesConfig(defaults: ["discord"], standing: fn() {
      Some(Standing(importing: False, moved: False))
    }),
  )
  let assert Ok(bot) =
    ledger.create_at(fix.db, fix.home, session, "bot", tok_a, owner_id)
  let epoch = current_epoch(fix.ledger_store)
  // An edit that staged its token and stopped before its commit.
  let assert Ok(_) = credentials.stage(fix.home, "discord", bot.id, tok_b)
  let assert Ok([run]) = ledger.runnable_at(fix.db, fix.home)
  assert run.token == Ok(tok_a)
  assert current_epoch(fix.ledger_store) == epoch
  let assert Ok(found) = ledger.find_at(fix.db, fix.home, bot.id)
  assert found.application_id == Some(app_a)
  // A delete whose commit fails keeps the token.
  let assert Error(ledger.Conflict) =
    ledger.delete_at(fix.db, fix.home, bot.id, bot.revision + 1)
  assert active_token(fix, bot.id) == tok_a
  // A token left by a bot whose row a session deletion removed is swept;
  // the live bot's token stays.
  let orphan =
    json.object([
      #("old", json.object([#("secret", json.string(tok_c))])),
    ])
  let assert Ok(Nil) =
    credentials.update_section(fix.home, "discord", fn(section) {
      let assert Ok(value) = json.parse(json.to_string(orphan), decode.dynamic)
      Ok(dict.insert(section, "gone-bot", value))
    })
  let assert Ok(Nil) = ledger.sweep_tokens(fix.db, fix.home)
  assert !dict.has_key(read_discord_creds(fix.home), "gone-bot")
  assert active_token(fix, bot.id) == tok_a
}

type GateCase {
  GateCase(
    default_enabled: Bool,
    override: Option(Bool),
    importing: Bool,
    moved: Bool,
  )
}

fn gate_case_gen() -> qcheck.Generator(GateCase) {
  let override =
    qcheck.from_generators(qcheck.return(None), [
      qcheck.return(Some(True)),
      qcheck.return(Some(False)),
    ])
  qcheck.map4(qcheck.bool(), override, qcheck.bool(), qcheck.bool(), GateCase)
}

pub fn selection_and_standing_gating_property_test_() -> albedo_property.Timed {
  use <- albedo_property.within(500)
  use gc <- albedo_property.run(24, gate_case_gen())
  let state_box = standing_actor(gc.moved)
  let standing_fn = fn() {
    let #(imp, mov) = actor.call(state_box, 5000, Error)
    Some(Standing(importing: imp, moved: mov))
  }
  use fix <- with_store(TestTablesConfig(
    defaults: case gc.default_enabled {
      True -> ["discord"]
      False -> []
    },
    standing: standing_fn,
  ))
  set_session_override(fix, gc.override)
  let assert Ok(bot) =
    ledger.create_at(fix.db, fix.home, session, "gate-bot", tok_a, owner_id)
  actor.send(state_box, Ok(#(gc.importing, gc.moved)))
  let want =
    case gc.override {
      Some(v) -> v
      None -> gc.default_enabled
    }
    && !gc.importing
    && !gc.moved

  check_ingest_gate(fix, bot, want)
  check_manager_gate(fix, bot, want, state_box)
}

/// A reply names the message it answers in a DM as in a channel, and
/// replying to an instructor's message gives the reply no standing.
pub fn a_reply_names_its_target_in_dms_and_channels_test() -> Nil {
  use fix <- with_store(
    TestTablesConfig(defaults: ["discord"], standing: fn() {
      Some(Standing(importing: False, moved: False))
    }),
  )
  let assert Ok(bot) =
    ledger.create_at(fix.db, fix.home, session, "reply-bot", tok_a, owner_id)
  let friend = "100000000000000003"
  let assert Ok(_) =
    ledger.set_person(
      fix.db,
      bot.id,
      friend,
      None,
      ledger.Access(dm: Some(True), instructions: Some(False)),
    )
  let assert Ok(Nil) =
    ledger.set_channel(
      fix.db,
      bot.id,
      ledger.Channel(
        channel_id: "200000000000000009",
        guild_id: Some("200000000000000008"),
        guild_name: Some("Guild"),
        channel_name: Some("general"),
        delivery: "turn",
        mentions_only: False,
      ),
    )
  let deliver = fn(message) {
    let _ = fix.inbox.take()
    let assert Ok(True) =
      ingest.with_memory_at(
        fix.db,
        fix.home,
        fix.inbox.inbox,
        bot.id,
        Some(app_a),
        message,
        0,
        None,
        Some(tok_a),
      )
    let assert [Posted(text), ..] = fix.inbox.take()
    text
  }
  let first = deliver(dm_message("600000000000000001", owner_id, "hi"))
  assert string.starts_with(first, "[discord instructor dm · ")
  assert !string.contains(first, "reply to")
  let answer =
    deliver(
      ingest.Message(
        ..dm_message("600000000000000002", owner_id, "this one"),
        reply_to: Some("600000000000000001"),
      ),
    )
  assert string.contains(answer, "· message 2 · reply to 1 · ")
  let channel = fn(id, author, reply_to) {
    ingest.Message(
      ..dm_message(id, author, "in general"),
      channel_id: "200000000000000009",
      guild_id: Some("200000000000000008"),
      guild_name: Some("Guild"),
      channel_name: Some("general"),
      is_dm: False,
      reply_to:,
    )
  }
  let said = deliver(channel("600000000000000003", owner_id, None))
  assert string.starts_with(said, "[discord instructor #general in Guild · ")
  assert !string.contains(said, "reply to")
  let quoted =
    deliver(channel("600000000000000004", friend, Some("600000000000000003")))
  assert string.starts_with(quoted, "[discord #general in Guild · ")
  assert string.contains(quoted, "· message 2 · reply to 1 · ")
}

fn standing_actor(
  moved: Bool,
) -> Subject(Result(#(Bool, Bool), Subject(#(Bool, Bool)))) {
  let assert Ok(s) =
    // A bot is created only in a session that is not importing, so the
    // generated standing applies once it exists.
    actor.new(#(False, moved))
    |> actor.on_message(fn(cur, msg) {
      case msg {
        Ok(next) -> actor.continue(next)
        Error(reply) -> {
          process.send(reply, cur)
          actor.continue(cur)
        }
      }
    })
    |> actor.start
  s.data
}

fn set_session_override(fix: Fixture, flag: Option(Bool)) -> Nil {
  case flag {
    None -> Nil
    Some(flag) -> {
      let val = case flag {
        True -> "1"
        False -> "0"
      }
      let assert Ok(_) =
        store.writing(fix.ledger_store, fn(conn) {
          albedo_sqlite.run(
            "INSERT INTO session_extensions(session,name,enabled) VALUES(?,'discord',"
              <> val
              <> ")",
            on: conn,
            with: [sqlight.text(session)],
          )
        })
      Nil
    }
  }
}

fn check_ingest_gate(fix: Fixture, bot: ledger.Bot, want: Bool) -> Nil {
  // 1. Ingest gates: message, recall capture, reaction, and typing.
  let _ = fix.inbox.take()
  let #(hooks, woke) = wake_hooks()
  assert ingest.with_memory_at(
      fix.db,
      fix.home,
      fix.inbox.inbox,
      bot.id,
      Some(app_a),
      dm_message("500000000000000001", owner_id, "hello"),
      0,
      Some(hooks),
      Some(tok_a),
    )
    == Ok(want)
  let _ = process.receive(woke, 0)
  assert ingest.with_memory_at(
      fix.db,
      fix.home,
      fix.inbox.inbox,
      bot.id,
      Some(app_a),
      dm_message("500000000000000002", owner_id, "!recall ping"),
      0,
      Some(hooks),
      Some(tok_a),
    )
    == Ok(False)
  case want {
    True -> {
      assert process.receive(woke, 100) == Ok(session)
    }
    False -> {
      assert process.receive(woke, 0) == Error(Nil)
    }
  }
  assert ingest.ingest_reaction(
      fix.db,
      fix.inbox.inbox,
      bot.id,
      Some(app_a),
      dm_reaction("r-1", "500000000000000001"),
    )
    == Ok(want)
  let assert Ok(Nil) =
    ingest.typing(
      fix.db,
      fix.inbox.inbox,
      bot.id,
      Some(app_a),
      dm_channel,
      owner_id,
    )
  let recorded = fix.inbox.take()
  case want {
    True -> {
      assert list.length(recorded) == 4
    }
    False -> {
      assert recorded == []
    }
  }
}

fn check_manager_gate(
  fix: Fixture,
  bot: ledger.Bot,
  want: Bool,
  state_box: Subject(Result(#(Bool, Bool), Subject(#(Bool, Bool)))),
) -> Nil {
  // 2. Manager reconcile & MemoryReply gate.
  let launches = process.new_subject()
  let gateway = manager.new()
  let assert Ok(_) =
    manager.start_with(
      gateway,
      fix.db,
      fix.home,
      fix.inbox.inbox,
      fn(_, _, _) { Nil },
      fn(s) { sdk_selection.deliverable(fix.db, s, "discord") },
      fake_opener(launches),
      None,
    )
  manager.reconcile(gateway)
  case want {
    False -> {
      assert process.receive(launches, 0) == Error(Nil)
      assert manager.status(gateway, bot.id).state == "disabled"
      assert result.is_error(manager.memory_reply(
        gateway,
        session,
        bot.id,
        dm_channel,
        "500000000000000002",
        "answer",
      ))
    }
    True -> {
      let assert Ok(launch) = process.receive(launches, 5000)
      launch.line("{\"type\":\"status\",\"state\":\"online\"}")
      assert manager.status(gateway, bot.id).state == "online"
      let assert Ok(Nil) =
        manager.memory_reply(
          gateway,
          session,
          bot.id,
          dm_channel,
          "500000000000000002",
          "answer",
        )
      // Once standing becomes moved, MemoryReply refuses immediately and
      // reconcile stops the running process.
      actor.send(state_box, Ok(#(False, True)))
      assert result.is_error(manager.memory_reply(
        gateway,
        session,
        bot.id,
        dm_channel,
        "500000000000000002",
        "answer",
      ))
      manager.reconcile(gateway)
      assert manager.status(gateway, bot.id).state == "disabled"
    }
  }
  stop_manager(gateway)
}

/// Regression: Honcho's capture asks Discord whether a message may be
/// remembered inside its own writer transaction, and Discord's answer read
/// the global default from `extensions.json` under the settings lock. A
/// settings change holds that lock while it waits for the writer, so the two
/// waited on each other until a timeout dropped the message. The callback
/// Discord registers answers from SQLite while another process holds the
/// lock.
pub fn the_registered_allowed_check_never_waits_for_the_settings_lock_test() -> Nil {
  use fix <- with_store(
    TestTablesConfig(defaults: ["discord"], standing: fn() {
      Some(Standing(importing: False, moved: False))
    }),
  )
  let assert Ok(#(registry, stop)) = peers.start(["discord"])
  let startup =
    sdk_extension.Startup(
      fix.inbox.inbox,
      fn(_, _, _) { Nil },
      sdk_selection.Selection(
        enabled_by_default: fn(name) { name == "discord" },
        session_allows: fn(_, _, _) { True },
        raised_caps: fn() { [] },
        raise_cap: fn(_, _) { Ok(Nil) },
      ),
      registry,
      storage.host(fix.ledger_store),
      sdk_kernel.no_events(),
      editor_mcp.no_servers(),
    )
  let assert Ok(#(_, [])) =
    sdk_extension.install(
      [extension.with_worker_home(fn() { fix.home })],
      ["discord"],
      [],
      startup,
    )
  let assert peers.Present(gateway) =
    peers.lookup_status(registry, peers.discord_gateway())
  let held = process.new_subject()
  process.spawn(fn() {
    // A regression would read the global defaults, not the worker home.
    settings_store.lock(
      settings.home(),
      fn() {
        let release = process.new_subject()
        process.send(held, release)
        process.receive(release, 10_000)
      },
      fn(_) { Error(Nil) },
    )
  })
  let assert Ok(release) = process.receive(held, 5000)
  let answered = process.new_subject()
  process.spawn(fn() {
    process.send(
      answered,
      gateway.allowed(
        session,
        "bot",
        dm_channel,
        owner_id,
        "500000000000000001",
      ),
    )
  })
  let outcome = process.receive(answered, 1000)
  process.send(release, Nil)
  assert outcome == Ok(Ok(False))
  stop()
}

/// The archive carries no token, and an import replaces what arrived.
pub fn transfer_redacts_and_rewrites_token_test() -> Nil {
  let adapter = transfer.adapter(manager.new())
  assert adapter.redacted
    == [#("discord_bots", "token"), #("discord_bots", "token_ref")]
  let assert [rewrite] = adapter.rewrites
  assert rewrite.table == "discord_bots"
  assert rewrite.column == "token"
  let assert Ok(bytes) =
    rewrite.rewrite(<<"old-token-bytes":utf8>>, fn(_) { 0 })
  let assert Ok(stored) = bit_array.to_string(bytes)
  assert stored != "old-token-bytes"
}

/// Regression: activation marked whatever `token` held as a reference, so an
/// import an older build started, and this build resumed after an upgrade,
/// went live with the source's real token. Activation now writes one fresh
/// reference to no token into both columns. A token edit while the session
/// is importing is refused, because activation would replace it.
pub fn activation_leaves_an_imported_bot_with_no_token_test() -> Nil {
  use fix <- with_store(
    TestTablesConfig(defaults: ["discord"], standing: fn() {
      Some(Standing(importing: True, moved: False))
    }),
  )
  let bot_id = "moved-bot"
  // The rows as an older build's import leaves them: the source's token,
  // unmarked. A child's bot of the same name moves too.
  let assert Ok(_) =
    store.writing(fix.ledger_store, fn(conn) {
      albedo_sqlite.exec("INSERT INTO sessions(id) VALUES('child-session');
         INSERT INTO discord_bots(id,session,name,token,owner_id) VALUES
           ('" <> bot_id <> "','" <> session <> "','moved','" <> tok_a <> "','" <> owner_id <> "'),
           ('child-bot','child-session','moved','" <> tok_b <> "','" <> owner_id <> "');", on: conn)
    })
  let assert Ok(found) = ledger.find_at(fix.db, fix.home, bot_id)
  let token_patch =
    ledger.Patch(name: None, token: Some(tok_b), owner_id: None, enabled: None)
  assert ledger.patch_at(fix.db, fix.home, bot_id, found.revision, token_patch)
    == Error(ledger.Conflict)
  assert ledger.create_at(fix.db, fix.home, session, "another", tok_b, owner_id)
    == Error(ledger.Conflict)
  let adapter = transfer.adapter(manager.new())
  let assert Ok(notes) =
    store.writing(fix.ledger_store, fn(conn) {
      adapter.activate(
        sdk_transfer.Activation(
          [session, "child-session"],
          fix.inbox.inbox,
          fix.db,
        ),
        conn,
      )
    })
  // The move's report merges equal notes, so each bot needs its own.
  assert list.length(list.unique(notes)) == 2
  let #(stored, marker) = sqlite_token(fix.ledger_store, bot_id)
  assert marker == Some(stored)
  assert stored != tok_a
  assert ledger.resolve_token(ledger.no_tokens(), bot_id, stored, marker)
    == Ok("")
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic
