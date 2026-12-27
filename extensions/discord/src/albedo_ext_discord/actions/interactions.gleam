//// Clicks on question cards. A click arrives from the bot process as an
//// interaction, which Discord wants answered within three seconds. `respond`
//// reads the card and its set, applies the click to the stored draft, and
//// answers the callback body. A Send or Dismiss settles the set through the
//// questions ledger as the person, marked as settled in Discord.
////
//// Only the bot's owner may use a card. A card whose set settled somewhere
//// else redraws as settled on the next click, and `sweep` finds such cards
//// between clicks.

import albedo_ext_discord/actions/cards
import albedo_ext_discord/generated/sql/card_store_sql as sql
import albedo_questions/ledger as questions
import albedo_questions/types.{type QuestionSet, Open}
import albedo_sdk/input
import albedo_sdk/storage
import gleam/bool
import gleam/dynamic/decode
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// How a settled card names where it was settled.
const via = "discord"

/// The most open cards one sweep reads.
const sweep_limit = 64

pub type Interaction {
  Interaction(
    id: String,
    token: String,
    custom_id: String,
    /// A select menu's chosen values.
    values: List(String),
    /// A text modal's answer.
    text: String,
    user: String,
  )
}

pub fn decoder() -> decode.Decoder(Interaction) {
  use id <- decode.field("id", decode.string)
  use token <- decode.field("token", decode.string)
  use custom_id <- decode.field("custom_id", decode.string)
  use values <- decode.optional_field("values", [], decode.list(decode.string))
  use text <- decode.optional_field("text", "", decode.string)
  use user <- decode.field("user_id", decode.string)
  decode.success(Interaction(id, token, custom_id, values, text, user))
}

/// What a click did: the callback body to send, and the session whose
/// clients should read their question sets again.
pub type Response {
  Response(body: Json, changed: Option(String))
}

fn quiet(body: Json) -> Response {
  Response(body, None)
}

/// Records that `set` is shown in `message` of `channel`, with a new draft.
pub fn record(
  db: storage.Storage,
  bot: String,
  set: String,
  channel: String,
  message: String,
) -> Result(Nil, String) {
  storage.query(db, fn(connection) {
    sql.insert_card(
      db: connection,
      set_id: set,
      bot: bot,
      channel_id: channel,
      message_id: message,
    )
  })
}

/// Whether `message` of `channel` is a question card.
pub fn is_card(
  db: storage.Storage,
  bot: String,
  channel: String,
  message: String,
) -> Result(Bool, String) {
  storage.reading(db, sql.shown_in(db: _, bot:, channel:, message:))
  |> result.map(fn(sets) { sets != [] })
}

fn close(db: storage.Storage, set: String) -> Nil {
  let _closed = storage.query(db, sql.close_card(db: _, set_id: set))
  Nil
}

/// Answers one interaction from `bot`'s process.
pub fn respond(
  db: storage.Storage,
  inbox: input.Inbox,
  bot: String,
  interaction: Interaction,
) -> Response {
  let gone = quiet(cards.refuse("This card is no longer in use."))
  case
    cards.parse(interaction.custom_id, interaction.values, interaction.text)
  {
    Error(Nil) -> gone
    Ok(#(set_id, action)) ->
      case storage.reading(db, sql.card(db: _, set_id: set_id)) {
        Ok([card]) if card.bot == bot ->
          respond_to_card(
            db,
            inbox,
            set_id,
            card,
            interaction.user,
            action,
            gone,
          )
        _ -> gone
      }
  }
}

fn respond_to_card(
  db: storage.Storage,
  inbox: input.Inbox,
  set_id: String,
  card: sql.CardRow,
  user: String,
  action: cards.Action,
  gone: Response,
) -> Response {
  use <- bool.lazy_guard(when: card.owner_id != user, return: fn() {
    quiet(cards.refuse("Only this bot's owner can answer its cards."))
  })
  case questions.get(db, set_id) {
    Error(_) -> {
      close(db, set_id)
      gone
    }
    Ok(set) ->
      case set.status {
        Open -> step(db, inbox, set, card, action)
        _ -> {
          close(db, set_id)
          quiet(cards.update(cards.settled(set)))
        }
      }
  }
}

fn step(
  db: storage.Storage,
  inbox: input.Inbox,
  set: QuestionSet,
  card: sql.CardRow,
  action: cards.Action,
) -> Response {
  let draft = cards.draft_from_json(card.draft)
  case cards.apply(set, draft, action) {
    cards.Prompt(modal) -> quiet(cards.open(modal))
    cards.Redraw(draft) -> {
      let saved =
        storage.query(db, fn(connection) {
          sql.save_draft(
            db: connection,
            draft: json.to_string(cards.draft_to_json(draft)),
            set_id: set.id,
          )
        })
      case saved {
        Ok(_) -> quiet(cards.update(cards.message(set, draft)))
        Error(reason) -> quiet(cards.refuse("Could not save that: " <> reason))
      }
    }
    cards.Submit(draft) ->
      case cards.answers(set, draft) {
        Error(reason) -> quiet(cards.refuse(reason))
        Ok(answers) ->
          settled(
            db,
            set,
            questions.answer(db, inbox, set.id, None, 0, answers, via),
          )
      }
    cards.Decline ->
      settled(db, set, questions.dismiss(db, inbox, set.id, None, 0, "", via))
  }
}

/// A settle that lost to another client still closes the card, as whatever
/// the set became.
fn settled(
  db: storage.Storage,
  set: QuestionSet,
  outcome: Result(QuestionSet, questions.Error),
) -> Response {
  case outcome {
    Ok(now) -> {
      close(db, set.id)
      Response(cards.update(cards.settled(now)), Some(now.session))
    }
    Error(questions.Conflict(_)) ->
      case questions.get(db, set.id) {
        Ok(now) if now.status != Open -> {
          close(db, set.id)
          quiet(cards.update(cards.settled(now)))
        }
        _ -> quiet(cards.refuse("That did not go through. Try again."))
      }
    Error(questions.Invalid(reason)) | Error(questions.Forbidden(reason)) ->
      quiet(cards.refuse(reason))
    Error(_) -> quiet(cards.refuse("That did not go through. Try again."))
  }
}

/// A card to redraw without a click: its bot, where its message is, and the
/// components to show.
pub type Stale {
  Stale(
    set: String,
    bot: String,
    channel: String,
    message: String,
    components: Json,
  )
}

/// The open cards whose sets are no longer open. A card whose set is gone
/// is closed here, since there is nothing to draw.
pub fn sweep(db: storage.Storage) -> List(Stale) {
  let open =
    storage.reading(db, sql.open_cards(db: _, limit: sweep_limit))
    |> result.unwrap([])
  list.filter_map(open, fn(card) {
    case questions.get(db, card.set_id) {
      Ok(set) if set.status != Open ->
        Ok(Stale(
          card.set_id,
          card.bot,
          card.channel_id,
          card.message_id,
          cards.settled(set),
        ))
      Ok(_) -> Error(Nil)
      Error(questions.NotFound) -> {
        close(db, card.set_id)
        Error(Nil)
      }
      Error(_) -> Error(Nil)
    }
  })
}

/// Marks a swept card redrawn.
pub fn swept(db: storage.Storage, stale: Stale) -> Nil {
  close(db, stale.set)
}
