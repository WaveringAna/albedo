//// The typed operations over core's tables that the daemon starts its store
//// with (`sdk/core_tables`). Each area's operations live with that area's
//// schema and migrations; this module only gathers them.

import albedo/records/history/conversation
import albedo/records/storage/images
import albedo/records/storage/mail
import albedo/records/storage/requests
import albedo/records/storage/sessions/family
import albedo/records/storage/sessions/session_rows
import albedo/records/storage/transcript/trace_rows
import albedo/records/storage/transcript/transcript_rows
import albedo/records/transfer/transfers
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
