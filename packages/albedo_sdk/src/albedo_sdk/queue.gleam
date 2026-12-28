//// What a session's queue shows of each input waiting in its inbox, for
//// extensions that present or manage it (`command.QueueRead`).

import albedo_clock
import albedo_sdk/letter
import albedo_wire/mail as wire
import albedo_wire_router as router
import gleam/json
import gleam/list
import gleam/option.{type Option}

pub type Item {
  Item(
    /// The inbox row's id; a person's input shares it with its receipt.
    id: String,
    /// The public kind, without a stopped agent's internal failure details.
    kind: wire.QueueItemKind,
    /// Who submitted it, as the transcript names the source: `chat`, `mail`,
    /// `event`, `job`, a note's origin, ...
    source: String,
    /// How the queue names its sender: an agent's name, a hook's, "you".
    from: String,
    /// The sending session, for a letter from an agent.
    sender: Option(String),
    /// `steer`, `wait`, `alone` or `next_turn` (`turn.delivery_name`).
    delivery: letter.Delivery,
    /// What people see of it, cut to a bounded preview.
    text: String,
    text_truncated: Bool,
    /// A person's typed message that `text` holds whole, with nothing an edit
    /// from the queue would lose: no images, files, pasted text or skills.
    editable: Bool,
    images: List(Image),
    files: List(File),
    created_at: Int,
    position: Int,
    /// Hand-offs that failed, and why the last one did.
    attempts: Int,
    last_error: Option(String),
  )
}

pub type Image {
  Image(mime_type: String, width: Int, height: Int, bytes: Int)
}

pub type File {
  File(name: String, bytes: Int)
}

/// The queue page the mail extension serves, which a session names in an
/// `extension` invalidation when what waits in it changes.
pub fn url(session: String) -> String {
  router.path(router.ReadQueue(session))
}

/// Project the inbox kind before handing the item to extensions.
pub fn kind(value: letter.Kind) -> wire.QueueItemKind {
  case value {
    letter.Task -> wire.QueueItemKindTask
    letter.RequestLetter -> wire.QueueItemKindRequest
    letter.Message -> wire.QueueItemKindMessage
    letter.Answer(False) -> wire.QueueItemKindResult
    letter.Answer(True) | letter.Stopped(..) -> wire.QueueItemKindUnreviewed
    letter.Webhook -> wire.QueueItemKindWebhook
    letter.Event -> wire.QueueItemKindEvent
    letter.Note -> wire.QueueItemKindNote
    letter.Job -> wire.QueueItemKindJob
    letter.Input(letter.Typed) -> wire.QueueItemKindChat
    letter.Input(letter.Continued) -> wire.QueueItemKindContinue
    letter.Input(letter.Editor) -> wire.QueueItemKindAcp
    letter.Input(letter.Shelled) -> wire.QueueItemKindShell
  }
}

/// Encode the inbox timestamp as RFC 3339 and the delivery as its public name.
pub fn wire_item(item: Item) -> wire.QueueItem {
  wire.QueueItem(
    id: item.id,
    kind: item.kind,
    source: item.source,
    from: item.from,
    sender_session_id: item.sender,
    delivery: case item.delivery {
      letter.Steer -> wire.QueueItemDeliverySteer
      letter.AfterTurn -> wire.QueueItemDeliveryWait
      letter.Alone -> wire.QueueItemDeliveryAlone
      letter.NextTurn -> wire.QueueItemDeliveryNextTurn
      letter.Attach -> wire.QueueItemDeliveryAttach
    },
    text: item.text,
    text_truncated: item.text_truncated,
    editable: item.editable,
    images: list.map(item.images, fn(image) {
      wire.QueueImage(image.mime_type, image.width, image.height, image.bytes)
    }),
    files: list.map(item.files, fn(file) {
      wire.QueueFile(file.name, file.bytes)
    }),
    created_at: albedo_clock.format_rfc3339(item.created_at),
    position: item.position,
    attempts: item.attempts,
    last_error: item.last_error,
  )
}

pub fn item_json(item: Item) -> json.Json {
  wire.encode_queue_item(wire_item(item))
}
