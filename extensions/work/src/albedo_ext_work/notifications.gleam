import albedo_ext_work/ledger
import albedo_sdk/input
import albedo_sdk/storage
import albedo_wire/work as wire
import gleam/int

/// Tells `session` the user changed one of its work items.
pub fn queue(
  scope: storage.Storage,
  inbox: input.Inbox,
  session: String,
  item: ledger.Item,
  verb: String,
) -> Result(Bool, input.Refused) {
  inbox.post(
    scope,
    input.note(
      session,
      "work",
      verb <> " work item " <> item.title,
      "<system-note>The user "
        <> verb
        <> " work item #"
        <> int.to_string(item.id)
        <> " · "
        <> item.title
        <> " (status "
        <> wire.work_item_status_to_string(item.status)
        <> ") in the shared work ledger.</system-note>",
    ),
  )
}
