//// The typed operations over core's tables that the daemon starts its store
//// with (`sdk/core_tables`). Each area's operations live with that area's
//// schema and migrations; this module only gathers them.

import albedo/history/conversation
import albedo/session/family
import albedo/storage/images
import albedo/storage/mail
import albedo/storage/requests
import albedo/storage/session_rows
import albedo/storage/trace_rows
import albedo/storage/transcript_rows
import albedo/transfer/transfers
import albedo_sdk/core_tables

/// The operations every store the daemon starts carries.
pub fn tables() -> core_tables.Tables {
  core_tables.Tables(
    sessions: session_rows.operations(),
    family: family.operations(),
    transcript: transcript_rows.operations(conversation.conversation_page),
    mail: mail.operations(),
    images: images.operations(),
    requests: requests.operations(),
    transfers: transfers.operations(),
    trace: trace_rows.operations(),
  )
}
