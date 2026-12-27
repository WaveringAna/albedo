//// Sends a message through the bot process and records it in the refs and
//// cursors, as the bot's own sends do.

import albedo_ext_discord/ledger
import albedo_ext_discord/messages/ingest
import albedo_ext_discord/messages/refs
import albedo_sdk/storage
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result

pub type Error {
  Refused(String)
  Stored(ledger.Error)
}

pub type Sent {
  Sent(channel: String, handle: Int, numbers: List(Int))
}

pub fn describe(error: Error) -> String {
  case error {
    Refused(message) -> message
    Stored(ledger.Invalid(message)) -> message
    Stored(ledger.NotFound) -> "not found"
    Stored(ledger.SessionNotFound) -> "session not found"
    Stored(ledger.Exists) -> "already exists"
    Stored(ledger.Conflict) -> "conflict"
    Stored(ledger.Storage(message)) -> message
  }
}

pub fn send(
  db: storage.Storage,
  bot: ledger.Bot,
  request: List(#(String, json.Json)),
  content: String,
  ask: fn(List(#(String, json.Json))) -> Result(dynamic.Dynamic, String),
) -> Result(Sent, Error) {
  use answer <- result.try(ask(request) |> result.map_error(Refused))
  use #(ids, channel) <- result.try(
    decode.run(answer, {
      use ids <- decode.field("ids", decode.list(decode.string))
      use channel <- decode.field("channel_id", decode.string)
      decode.success(#(ids, channel))
    })
    |> result.replace_error(Refused("the bot process answered unexpectedly")),
  )
  use _ <- result.try(case list.last(ids) {
    Ok(last) ->
      ledger.note_sent(db, bot.id, channel, last)
      |> result.map_error(Stored)
    Error(_) -> Ok(Nil)
  })
  use #(handle, numbers) <- result.try(
    storage.query(db, fn(connection) {
      storage.transaction(connection, fn() {
        use handle <- result.try(
          refs.channel(connection, bot.id, channel, None, None)
          |> result.map(fn(channel) { channel.ref }),
        )
        use numbers <- result.try(
          list.index_map(ids, fn(id, index) { #(id, index) })
          |> list.try_map(fn(entry) {
            let excerpt = case entry.1 {
              0 -> ingest.preview(content)
              _ -> None
            }
            refs.message(
              connection,
              bot.id,
              channel,
              entry.0,
              bot.user_id,
              bot.username,
              excerpt,
            )
            |> result.map(fn(met) { met.number })
          }),
        )
        Ok(#(handle, numbers))
      })
    })
    |> result.map_error(fn(message) { Stored(ledger.Storage(message)) }),
  )
  Ok(Sent(channel, handle, numbers))
}
