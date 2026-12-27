//// The numbers a session addresses Discord by. E2E drives the happy path
//// through a bot; the rules that need two servers sharing a channel name, two
//// bots sharing a store, or a message edited into a longer text are checked
//// here against the tables. The model test replays generated meetings of
//// channels and messages by two bots, with names learnt late or not at all,
//// and lookups by handle, name, server and name, number and snowflake,
//// against a map per bot. The examples stay as named regressions.

import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_discord/generated/sql/messages/refs_sql
import albedo_ext_discord/messages/ingest
import albedo_ext_discord/messages/refs
import albedo_property
import albedo_protect
import albedo_sdk/store
import albedo_sqlite
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import qcheck.{type Generator}
import sqlight

fn tables() -> store.Store {
  let assert Ok(db) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) =
    store.query(db, fn(connection) {
      use _ <- result.try(albedo_sqlite.exec(
        "CREATE TABLE discord_bots(id TEXT PRIMARY KEY); INSERT INTO discord_bots VALUES('b1'),('b2');",
        on: connection,
      ))
      refs_sql.initialise_schema(db: connection)
    })
  db
}

/// Run `run` on the store's connection. A failed check inside the store's
/// process would end the store, and with it every later test that shares
/// the module's process, so it is carried out and raised here.
fn on(db: store.Store, run: fn(sqlight.Connection) -> a) -> a {
  let outcome =
    store.query(db, fn(connection) {
      albedo_protect.rescue(fn() { run(connection) })
    })
  case outcome {
    Ok(value) -> value
    Error(crash) -> albedo_protect.raise(crash)
  }
}

pub fn channels_are_numbered_per_bot_and_keep_the_names_they_learn_test() -> Nil {
  let db = tables()
  use connection <- on(db)
  let assert Ok(first) = refs.channel(connection, "b1", "11", None, None)
  let assert Ok(second) =
    refs.channel(connection, "b1", "22", Some("general"), Some("Lab"))
  let assert Ok(other_bot) = refs.channel(connection, "b2", "11", None, None)
  #(first.ref, second.ref, other_bot.ref) |> should.equal(#(1, 2, 1))

  let assert Ok(again) =
    refs.channel(connection, "b1", "11", Some("random"), Some("Lab"))
  again.ref |> should.equal(1)
  again.name |> should.equal(Some("random"))
  let assert Ok(kept) = refs.channel(connection, "b1", "11", None, None)
  kept.name |> should.equal(Some("random"))
  refs.handle(second.ref) |> should.equal("c2")
}

pub fn messages_are_numbered_per_channel_and_keep_what_was_known_test() -> Nil {
  let db = tables()
  use connection <- on(db)
  let met = fn(channel, id, author, excerpt) {
    let assert Ok(met) =
      refs.message(connection, "b1", channel, id, None, author, excerpt)
    met
  }
  met("11", "900", Some("Ann"), Some("hello")).number |> should.equal(1)
  met("11", "901", None, None).number |> should.equal(2)
  met("22", "902", None, None).number |> should.equal(1)

  // Meeting a message again changes neither its number nor what it quotes.
  let again = met("11", "900", None, None)
  again.number |> should.equal(1)
  again.author |> should.equal(Some("Ann"))
  again.excerpt |> should.equal(Some("hello"))
  // A reaction met it first, a delivery learns the rest.
  let learnt = met("11", "901", Some("Bo"), Some("later"))
  #(learnt.number, learnt.author) |> should.equal(#(2, Some("Bo")))
}

pub fn a_channel_is_found_by_handle_name_or_server_and_name_test() -> Nil {
  let db = tables()
  use connection <- on(db)
  let assert Ok(_) =
    refs.channel(connection, "b1", "11", Some("general"), Some("Lab"))
  let assert Ok(_) =
    refs.channel(connection, "b1", "22", Some("general"), Some("Garden"))
  let assert Ok(_) =
    refs.channel(connection, "b1", "33", Some("Random"), Some("Lab"))
  let assert Ok(_) =
    refs.channel(connection, "b2", "44", Some("only-b2"), Some("Lab"))
  let find = fn(text) {
    let assert Ok(found) = refs.resolve_channel(connection, "b1", text)
    found
  }
  find("c2") |> should.equal(refs.Found("22"))
  find("C2") |> should.equal(refs.Found("22"))
  find("#random") |> should.equal(refs.Found("33"))
  find("garden/general") |> should.equal(refs.Found("22"))
  find("Lab/#general") |> should.equal(refs.Found("11"))
  find("12345678901234567") |> should.equal(refs.Found("12345678901234567"))
  find("general")
  |> should.equal(
    refs.Ambiguous([
      "c1 (#general in Lab)",
      "c2 (#general in Garden)",
    ]),
  )
  find("only-b2") |> should.equal(refs.Unknown)
  find("c9") |> should.equal(refs.Unknown)
}

pub fn a_message_is_found_by_number_or_snowflake_test() -> Nil {
  let db = tables()
  use connection <- on(db)
  let assert Ok(_) =
    refs.message(connection, "b1", "11", "900", None, None, None)
  let find = fn(channel, text) {
    let assert Ok(found) = refs.resolve_message(connection, "b1", channel, text)
    found
  }
  find("11", "1") |> should.equal(Some("900"))
  find("11", " #1 ") |> should.equal(Some("900"))
  find("11", "900000000000000001") |> should.equal(Some("900000000000000001"))
  find("11", "2") |> should.equal(None)
  find("22", "1") |> should.equal(None)
  find("11", "yesterday") |> should.equal(None)
}

pub fn a_preview_is_one_short_line_test() -> Nil {
  ingest.preview("  two\n\tlines   here \r\n")
  |> should.equal(Some("two lines here"))
  ingest.preview(" \n ") |> should.equal(None)
  let long = string.repeat("word ", 40)
  let assert Some(cut) = ingest.preview(long)
  string.ends_with(cut, "…") |> should.be_true
  string.length(cut) |> should.equal(81)
}

type Op {
  MeetChannel(
    bot: String,
    id: String,
    name: Option(String),
    guild: Option(String),
  )
  MeetMessage(
    bot: String,
    channel: String,
    id: String,
    author: Option(String),
    excerpt: Option(String),
  )
  FindChannel(bot: String, text: String)
  FindMessage(bot: String, channel: String, text: String)
}

type Known {
  Known(ref: Int, name: Option(String), guild: Option(String))
}

type Met {
  Met(number: Int, id: String, author: Option(String), excerpt: Option(String))
}

type Model {
  Model(
    channels: Dict(#(String, String), Known),
    messages: Dict(#(String, String, String), Met),
  )
}

fn pick(values: List(a)) -> Generator(a) {
  let assert [first, ..] = values
  qcheck.from_generators(qcheck.return(first), list.map(values, qcheck.return))
}

/// Mostly known, sometimes not yet.
fn maybe(values: List(String)) -> Generator(Option(String)) {
  qcheck.from_weighted_generators(#(1, qcheck.return(None)), [
    #(3, qcheck.map(pick(values), Some)),
  ])
}

const bots = ["b1", "b2"]

const channel_ids = ["11", "22", "33"]

const names = ["general", "General", "random", "café"]

const guilds = ["Lab", "lab", "Garden"]

fn ops() -> List(#(Int, Generator(Op))) {
  let bot = pick(bots)
  let channel = pick(channel_ids)
  [
    #(3, {
      use bot <- qcheck.bind(bot)
      use id <- qcheck.bind(channel)
      use name <- qcheck.bind(maybe(names))
      use guild <- qcheck.map(maybe(guilds))
      MeetChannel(bot, id, name, guild)
    }),
    #(3, {
      use bot <- qcheck.bind(bot)
      use channel <- qcheck.bind(channel)
      use id <- qcheck.bind(pick(["900", "901", "902"]))
      use author <- qcheck.bind(maybe(["Ann", "Bo"]))
      use excerpt <- qcheck.map(maybe(["hello", "later"]))
      MeetMessage(bot, channel, id, author, excerpt)
    }),
    #(3, {
      use bot <- qcheck.bind(bot)
      use text <- qcheck.map(
        qcheck.from_generators(pick(["c1", "C2", "c3", "c9", " c1 "]), [
          qcheck.map(pick(names), fn(name) { name }),
          qcheck.map(pick(names), fn(name) { "#" <> name }),
          qcheck.map2(pick(guilds), pick(names), fn(guild, name) {
            guild <> "/" <> name
          }),
          qcheck.map2(pick(guilds), pick(names), fn(guild, name) {
            guild <> "/#" <> name
          }),
          qcheck.return("12345678901234567"),
        ]),
      )
      FindChannel(bot, text)
    }),
    #(2, {
      use bot <- qcheck.bind(bot)
      use channel <- qcheck.bind(channel)
      use text <- qcheck.map(
        pick(["1", "2", "3", "#2", " 1 ", "0", "x", "900000000000000001"]),
      )
      FindMessage(bot, channel, text)
    }),
  ]
}

/// ASCII case folding, as the store compares names.
fn folded(text: String) -> String {
  string.lowercase(text)
}

pub fn refs_match_a_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use ops <- albedo_property.run(300, albedo_property.sequence(ops(), 0, 40))
  let db = tables()
  use connection <- on(db)
  list.fold(ops, Model(dict.new(), dict.new()), fn(model, op) {
    step(connection, model, op)
  })
  Nil
}

fn step(connection: sqlight.Connection, model: Model, op: Op) -> Model {
  case op {
    MeetChannel(bot, id, name, guild) ->
      meet_channel_step(connection, model, bot, id, name, guild)
    MeetMessage(bot, channel, id, author, excerpt) ->
      meet_message_step(connection, model, bot, channel, id, author, excerpt)
    FindChannel(bot, text) -> find_channel_step(connection, model, bot, text)
    FindMessage(bot, channel, text) ->
      find_message_step(connection, model, bot, channel, text)
  }
}

fn meet_channel_step(
  connection: sqlight.Connection,
  model: Model,
  bot: String,
  id: String,
  name: Option(String),
  guild: Option(String),
) -> Model {
  let known = case dict.get(model.channels, #(bot, id)) {
    Ok(known) ->
      Known(
        known.ref,
        option.or(name, known.name),
        option.or(guild, known.guild),
      )
    // Numbered per bot, from one.
    Error(Nil) -> {
      let count =
        dict.keys(model.channels)
        |> list.filter(fn(key) { key.0 == bot })
        |> list.length
      Known(count + 1, name, guild)
    }
  }
  let assert Ok(channel) = refs.channel(connection, bot, id, name, guild)
  assert channel == refs.Channel(known.ref, known.name, known.guild)
  Model(..model, channels: dict.insert(model.channels, #(bot, id), known))
}

fn meet_message_step(
  connection: sqlight.Connection,
  model: Model,
  bot: String,
  channel: String,
  id: String,
  author: Option(String),
  excerpt: Option(String),
) -> Model {
  let met = case dict.get(model.messages, #(bot, channel, id)) {
    Ok(met) ->
      Met(
        met.number,
        id,
        // A value learnt now replaces the one recorded; none keeps it.
        option.or(author, met.author),
        option.or(excerpt, met.excerpt),
      )
    Error(Nil) -> {
      let count =
        dict.keys(model.messages)
        |> list.filter(fn(key) { key.0 == bot && key.1 == channel })
        |> list.length
      Met(count + 1, id, author, excerpt)
    }
  }
  let assert Ok(message) =
    refs.message(connection, bot, channel, id, None, author, excerpt)
  assert #(message.number, message.author, message.excerpt)
    == #(met.number, met.author, met.excerpt)
  Model(
    ..model,
    messages: dict.insert(model.messages, #(bot, channel, id), met),
  )
}

fn find_channel_step(
  connection: sqlight.Connection,
  model: Model,
  bot: String,
  text: String,
) -> Model {
  let assert Ok(found) = refs.resolve_channel(connection, bot, text)
  let mine =
    dict.to_list(model.channels)
    |> list.filter(fn(entry) { entry.0.0 == bot })
    |> list.sort(fn(a, b) { int.compare({ a.1 }.ref, { b.1 }.ref) })
  let trimmed = string.trim(text)
  // A handle is c and a number, in either case; anything else is a name.
  let handle = case string.lowercase(trimmed) {
    "c" <> digits -> int.parse(digits)
    _ -> Error(Nil)
  }
  let matching = matching_channels(mine, trimmed, handle)
  check_channel_matches(matching, found, text)
  model
}

fn find_message_step(
  connection: sqlight.Connection,
  model: Model,
  bot: String,
  channel: String,
  text: String,
) -> Model {
  let assert Ok(found) = refs.resolve_message(connection, bot, channel, text)
  let trimmed = string.trim(text)
  let number = case trimmed {
    "#" <> rest -> int.parse(rest)
    _ -> int.parse(trimmed)
  }
  let expected = case trimmed, number {
    "900000000000000001", _ -> Some(trimmed)
    _, Ok(number) ->
      dict.to_list(model.messages)
      |> list.find(fn(entry) {
        entry.0.0 == bot && entry.0.1 == channel && { entry.1 }.number == number
      })
      |> result.map(fn(entry) { { entry.1 }.id })
      |> option.from_result
    _, Error(Nil) -> None
  }
  assert found == expected
  model
}

fn matching_channels(
  mine: List(#(#(String, String), Known)),
  trimmed: String,
  handle: Result(Int, Nil),
) -> Result(List(#(#(String, String), Known)), String) {
  case trimmed, handle {
    "12345678901234567", _ -> Error(trimmed)
    _, Ok(ref) -> Ok(list.filter(mine, fn(entry) { ref == { entry.1 }.ref }))
    _, Error(Nil) -> {
      let #(guild, name) = case string.split_once(trimmed, "/") {
        Ok(#(guild, name)) -> #(Some(guild), name)
        Error(Nil) -> #(None, trimmed)
      }
      let name = case name {
        "#" <> rest -> rest
        _ -> name
      }
      Ok(
        list.filter(mine, fn(entry) {
          let known = entry.1
          option.map(known.name, folded) == Some(folded(name))
          && case guild {
            None -> True
            Some(guild) ->
              option.map(known.guild, folded) == Some(folded(guild))
          }
        }),
      )
    }
  }
}

fn check_channel_matches(
  matching: Result(List(#(#(String, String), Known)), String),
  found: refs.Resolved,
  text: String,
) -> Nil {
  case matching, found {
    Error(snowflake), refs.Found(id) -> {
      assert id == snowflake
    }
    Ok([]), refs.Unknown -> Nil
    Ok([entry]), refs.Found(id) -> {
      assert id == entry.0.1
    }
    Ok([_, _, ..] as many), refs.Ambiguous(described) -> {
      // Every candidate is offered, by handle, in handle order.
      assert list.map(described, fn(text) {
          let assert [handle, ..] = string.split(text, " ")
          handle
        })
        == list.map(many, fn(entry) { refs.handle({ entry.1 }.ref) })
    }
    _, _ -> panic as { "resolved " <> text <> " wrongly" }
  }
}
