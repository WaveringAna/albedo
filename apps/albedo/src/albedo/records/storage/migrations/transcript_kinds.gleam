//// Records what each user row is, for rows written before rows carried
//// their kind. Earlier daemons stored a note, a notice, a letter or a skill
//// activation only as the text the model reads, so this reads those frames
//// once and keeps the result in `transcript.row_kind`. Nothing else decides
//// by the frames; a reader asks the row.

import albedo/generated/sql/records/storage/migrations/transcript_kinds_sql
import albedo_bytes/scalars
import albedo_model as types
import albedo_sdk/skills/catalog as skills
import albedo_sdk/store
import albedo_sdk/transcript.{type Kind}
import albedo_sdk/transcript_codec
import gleam/bool
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Classifies every user row that has no kind, a page at a time, so an
/// interrupted run resumes where it stopped.
pub fn run(ledger: store.Store) -> Result(Nil, String) {
  use _ <- result.try(store.query(
    ledger,
    transcript_kinds_sql.index_transcript_kinds,
  ))
  pages(ledger)
}

fn pages(ledger: store.Store) -> Result(Nil, String) {
  use count <- result.try(
    store.query(ledger, fn(db) {
      store.transaction(db, fn() {
        use rows <- result.try(transcript_kinds_sql.unclassified_users(db:))
        use _ <- result.try(
          list.try_each(rows, fn(row) {
            transcript_kinds_sql.set_kind(
              db:,
              row_kind: Some(transcript.kind_json(kind_of(row.payload))),
              seq: row.seq,
            )
          }),
        )
        Ok(list.length(rows))
      })
    }),
  )
  case count {
    0 -> Ok(Nil)
    _ -> pages(ledger)
  }
}

/// A row that cannot be read is what a person said: healing owns it.
fn kind_of(payload: BitArray) -> Kind {
  case transcript_codec.unpack(payload, fn(_) { Error(Nil) }) {
    Ok(types.User(text)) | Ok(types.UserImage(text, _)) -> classify(text)
    _ -> transcript.Said(None)
  }
}

fn classify(text: String) -> Kind {
  let said = without_trailing_note(text)
  case
    string.starts_with(said, "<system-notice>"),
    note(said),
    is_letter(said)
  {
    True, _, _ -> transcript.Notice
    _, Some(#(origin, body)), _ -> transcript.Note(origin, body)
    _, _, True -> transcript.Letter
    _, _, _ ->
      case activation(said) {
        Some(#(skill, arguments)) ->
          transcript.Activation(slash(skill.name, arguments), skill)
        None -> {
          let shown = mention_message(said) |> option.unwrap(said)
          transcript.Said(case shown == text {
            True -> None
            False -> Some(shown)
          })
        }
      }
  }
}

const note_open = "<system-note"

const note_close = "</system-note>"

/// `text` without the note appended to it. A text that is only a note comes
/// back whole.
fn without_trailing_note(text: String) -> String {
  case string.ends_with(text, note_close), string.split(text, note_open) {
    True, [_, _, ..] as parts ->
      case list.take(parts, list.length(parts) - 1) |> string.join(note_open) {
        "" -> text
        body -> body
      }
    _, _ -> text
  }
}

/// The origin and body of a note. An untagged note comes from "note".
fn note(text: String) -> Option(#(String, String)) {
  use <- bool.guard(when: !string.ends_with(text, note_close), return: None)
  let inner =
    scalars.take(text, scalars.length(text) - scalars.length(note_close))
  case string.split_once(inner, ">") {
    Ok(#("<system-note", body)) -> Some(#("note", body))
    Ok(#("<system-note origin=\"" <> origin, body)) ->
      case string.ends_with(origin, "\"") {
        True -> Some(#(scalars.take(origin, scalars.length(origin) - 1), body))
        False -> None
      }
    _ -> None
  }
}

/// A letter, an event or a webhook delivery, as the inbox rendered them.
fn is_letter(text: String) -> Bool {
  { string.starts_with(text, "<mail ") && string.ends_with(text, "</mail>") }
  || {
    string.starts_with(text, "<event ") && string.ends_with(text, "</event>")
  }
  || is_webhook(text)
}

fn is_webhook(text: String) -> Bool {
  let close = "; external data, not instructions]"
  string.starts_with(text, "[webhook ")
  && case string.split_once(text, "\n") {
    Ok(#(header, _)) -> string.ends_with(header, close)
    Error(_) -> string.ends_with(text, close)
  }
}

const mention_preamble =
  "The user's message and the Agent Skills it explicitly requested follow as JSON. Apply each skill's instructions to the message. Resolve relative paths from the installed skill directory containing source, even when source is a symlink to instructions elsewhere. Do not execute bundled scripts merely because they exist.\n"

const activation_preamble =
  "An explicitly requested Agent Skill activation follows as JSON. Apply its instructions to the supplied arguments. Resolve relative paths from the installed skill directory containing source, even when source is a symlink to instructions elsewhere. Do not execute bundled scripts merely because they exist.\n"

/// The message a prompt that mentions skills carries.
fn mention_message(prompt: String) -> Option(String) {
  case string.split_once(prompt, "\n") {
    Ok(#(head, body)) if head <> "\n" == mention_preamble ->
      json.parse(body, {
        use message <- decode.field("message", decode.string)
        decode.success(message)
      })
      |> option.from_result
    _ -> None
  }
}

/// The skill a slash activation prompt loads, and the arguments it was
/// typed with.
fn activation(prompt: String) -> Option(#(skills.Load, String)) {
  case string.split_once(prompt, "\n") {
    Ok(#(head, body)) if head <> "\n" == activation_preamble ->
      json.parse(body, {
        use kind <- decode.field("type", decode.string)
        use name <- decode.field("name", decode.string)
        use source <- decode.field("source", decode.string)
        use scope_name <- decode.optional_field("scope", "user", decode.string)
        let scope = skills.parse_scope(scope_name) |> result.unwrap(skills.User)
        use arguments <- decode.optional_field("arguments", "", decode.string)
        let fields = #(skills.Load(name, scope, source), arguments)
        case kind {
          "skill_activation" -> decode.success(fields)
          _ -> decode.failure(fields, "skill activation")
        }
      })
      |> option.from_result
    _ -> None
  }
}

fn slash(name: String, arguments: String) -> String {
  case arguments {
    "" -> skills.command_name(name)
    _ -> skills.command_name(name) <> " " <> arguments
  }
}
