//// Channel handles and the names a model writes for them, against a model.
//// The defects: a subscription label written when the channel was set up
//// putting back a name Discord has since renamed (#296); a configured label
//// not filling a name nothing has observed; a handle renumbered or reused;
//// and a name lookup that misses a channel, ignores case or the `#`, or
//// picks one of two channels that share a name. Operation histories run on
//// the extension's own tables in an in-memory database.

import albedo_ext_discord/generated/sql/messages/refs_sql
import albedo_ext_discord/messages/refs
import albedo_property
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}
import sqlight

const bot = "bot-1"

type Op {
  /// A message or reaction reached the bot with these names.
  Observe(channel: Int, name: Option(String), guild: Option(String))
  /// The subscription's saved labels, read when channels are listed.
  Configure(channel: Int, name: Option(String), guild: Option(String))
  /// The model wrote a channel by name.
  Lookup(written: String)
}

type Entry {
  Entry(ref: Int, name: Option(String), guild: Option(String))
}

pub fn handles_and_names_follow_their_model_test() -> Nil {
  use ops <- albedo_property.run(
    300,
    albedo_property.sequence(
      [#(3, observe()), #(3, configure()), #(2, lookup())],
      1,
      16,
    ),
  )
  use connection <- sqlight.with_connection(":memory:")
  let assert Ok(Nil) = refs_sql.initialise_schema(db: connection)
  list.fold(ops, dict.new(), fn(model, op) {
    case op {
      Observe(channel, name, guild) -> {
        let model = record(model, channel, name, guild, True)
        let assert Ok(got) =
          refs.channel(connection, bot, snowflake(channel), name, guild)
        assert got == expected(model, channel)
          as { "after " <> string.inspect(op) }
        model
      }
      Configure(channel, name, guild) -> {
        let model = record(model, channel, name, guild, False)
        let assert Ok(got) =
          refs.configured_channel(
            connection,
            bot,
            snowflake(channel),
            name,
            guild,
          )
        assert got == expected(model, channel)
          as { "after " <> string.inspect(op) }
        model
      }
      Lookup(written) -> {
        let assert Ok(got) = refs.resolve_channel(connection, bot, written)
        assert resolved(got) == lookup_model(model, written)
          as { "after " <> string.inspect(op) }
        model
      }
    }
  })
  Nil
}

/// A first sighting numbers the channel after the highest handle. An observed
/// name replaces the recorded one; a configured label only fills a missing one.
fn record(
  model: Dict(Int, Entry),
  channel: Int,
  name: Option(String),
  guild: Option(String),
  observed: Bool,
) -> Dict(Int, Entry) {
  let entry = case dict.get(model, channel) {
    Error(Nil) -> Entry(dict.size(model) + 1, name, guild)
    Ok(entry) ->
      case observed {
        True ->
          Entry(
            entry.ref,
            option.or(name, entry.name),
            option.or(guild, entry.guild),
          )
        False ->
          Entry(
            entry.ref,
            option.or(entry.name, name),
            option.or(entry.guild, guild),
          )
      }
  }
  dict.insert(model, channel, entry)
}

fn expected(model: Dict(Int, Entry), channel: Int) -> refs.Channel {
  let assert Ok(entry) = dict.get(model, channel)
  refs.Channel(entry.ref, entry.name, entry.guild)
}

/// What a written name means: the channels recorded under it, ignoring case
/// and a leading `#`, as handles in handle order.
type Meaning {
  Nothing
  One(String)
  Several(List(String))
}

fn lookup_model(model: Dict(Int, Entry), written: String) -> Meaning {
  let wanted = string.lowercase(written) |> drop_hash
  let matches =
    dict.to_list(model)
    |> list.filter(fn(pair) {
      option.map({ pair.1 }.name, string.lowercase) == Some(wanted)
    })
    |> list.sort(fn(a, b) { int.compare({ a.1 }.ref, { b.1 }.ref) })
  case matches {
    [] -> Nothing
    [#(channel, _)] -> One(snowflake(channel))
    many -> Several(list.map(many, fn(pair) { refs.handle({ pair.1 }.ref) }))
  }
}

fn resolved(got: refs.Resolved) -> Meaning {
  case got {
    refs.Unknown -> Nothing
    refs.Found(id) -> One(id)
    // Each choice is a handle and the names it carries: `c2 (#tool in Lab)`.
    refs.Ambiguous(choices) ->
      Several(
        list.map(choices, fn(choice) {
          case string.split_once(choice, " ") {
            Ok(#(handle, _)) -> handle
            Error(Nil) -> choice
          }
        }),
      )
  }
}

fn drop_hash(text: String) -> String {
  case text {
    "#" <> rest -> rest
    _ -> text
  }
}

fn snowflake(channel: Int) -> String {
  "30000000000000000" <> int.to_string(channel)
}

// Three channels and three names, so renames, shared names and missing
// names all occur.
fn channel() -> Generator(Int) {
  qcheck.bounded_int(0, 2)
}

fn name() -> Generator(Option(String)) {
  qcheck.from_weighted_generators(#(1, qcheck.return(None)), [
    #(3, qcheck.map(pick(["tool", "general", "renamed"]), Some)),
  ])
}

fn guild() -> Generator(Option(String)) {
  qcheck.from_weighted_generators(#(1, qcheck.return(None)), [
    #(3, qcheck.map(pick(["Lab", "Home"]), Some)),
  ])
}

fn observe() -> Generator(Op) {
  use channel <- qcheck.bind(channel())
  use name <- qcheck.bind(name())
  use guild <- qcheck.map(guild())
  Observe(channel, name, guild)
}

fn configure() -> Generator(Op) {
  use channel <- qcheck.bind(channel())
  use name <- qcheck.bind(name())
  use guild <- qcheck.map(guild())
  Configure(channel, name, guild)
}

fn lookup() -> Generator(Op) {
  use name <- qcheck.bind(pick(["tool", "general", "renamed", "missing"]))
  use form <- qcheck.map(qcheck.bounded_int(0, 2))
  Lookup(case form {
    0 -> name
    1 -> "#" <> name
    _ -> string.uppercase(name)
  })
}

fn pick(choices: List(String)) -> Generator(String) {
  qcheck.bounded_int(0, list.length(choices) - 1)
  |> qcheck.map(fn(index) {
    let assert Ok(choice) = list.drop(choices, index) |> list.first
    choice
  })
}
