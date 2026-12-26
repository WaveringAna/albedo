//// The typed operations over core's tables that the host injects into the
//// store. Core keeps the schema and migrations of the session, family,
//// transcript, mail, image, request, and transfer tables, and runs every
//// statement on them. The SDK modules that expose those reads and writes
//// (`sdk/sessions`, `sdk/family`, `sdk/history`, `sdk/search`, `sdk/mail`,
//// `sdk/images`, `sdk/request_history`, `sdk/transfer`) keep their checks
//// and logic, and reach the rows through these records.
////
//// The host builds one `Tables` and starts the store with it
//// (`store.start`), so every `storage.Storage` handle carries it. SDK code
//// reads it with `storage.core`, which extension code may not call (the
//// `albedo_extension_raw_store` lint rule): an extension uses the SDK
//// functions, which run the capability checks first.
////
//// Every operation takes the connection to run on, so the SDK function
//// that calls several of them in one snapshot or transaction keeps them in
//// it, and an error is the store's message as a `String`. The values they
//// answer are typed in modules below the store, such as `sdk/session_info`
//// and `sdk/session_identity`, so the SDK modules that hand them on can
//// name them.

import albedo_sdk/conversation_text
import albedo_sdk/prompts
import albedo_sdk/session_identity.{type Address, type Member, type Stub}
import albedo_sdk/session_info.{
  type AgentSnapshot, type ContextUse, type Info, type Names,
  type PromptSnapshot, type Standing, type Summary,
}
import albedo_sdk/transcript.{type Snapshot, type SourceStats}
import albedo_sdk/transcript_codec.{type SourceRow}
import gleam/option.{type Option}
import gleam/set.{type Set}
import sqlight.{type Connection}

/// Every record of operations core injects.
pub type Tables {
  Tables(
    sessions: Sessions,
    family: Family,
    transcript: Transcript,
    mail: Mail,
    images: Images,
    requests: Requests,
    transfers: Transfers,
    trace: Trace,
  )
}

/// Reads of core's `sessions` table, with each child's family name.
pub type Sessions {
  Sessions(
    /// The names of each listed session that has a row, in no particular
    /// order.
    names: fn(Connection, List(String)) -> Result(List(Names), String),
    /// The names and workspace of each listed session that has a row, in
    /// no particular order.
    summaries: fn(Connection, List(String)) -> Result(List(Summary), String),
    /// The session with the ID `key`, else the most recently active one
    /// whose family name, given name, or title is `key`.
    find: fn(Connection, String) -> Result(Option(Summary), String),
    /// Every session, importing ones included, in storage order.
    all: fn(Connection) -> Result(List(Summary), String),
    /// Whether any session works in the workspace, as its `cwd` or the
    /// workspace it asked to move to.
    occupied: fn(Connection, String) -> Result(Bool, String),
    /// The session's standing, or `None` when it has no row.
    standing: fn(Connection, String) -> Result(Option(Standing), String),
    /// Those of the listed sessions a transfer is still importing.
    importing: fn(Connection, List(String)) -> Result(Set(String), String),
    /// The session's metadata, or `None` when it has no row or a transfer
    /// is still importing it.
    info: fn(Connection, String) -> Result(Option(Info), String),
    /// Sessions in workspace activity order with each one's family name
    /// (`""` for a root), importing ones left out: those in the workspace,
    /// or every one for `""`, then only the open ones and only the roots
    /// when the flags ask.
    listing: fn(Connection, String, Bool, Bool) ->
      Result(List(#(Info, String)), String),
    /// The overlay identities an ACP session requires, as stored JSON, or
    /// `None` when the session is not an ACP session.
    acp_marker: fn(Connection, String) -> Result(Option(String), String),
    /// The session's pin and context use, or `None` when it has no row.
    context_use: fn(Connection, String) -> Result(Option(ContextUse), String),
    /// Bounded metadata of the immutable prompt set selected for this session.
    prompts_metadata: fn(Connection, String) ->
      Result(Option(prompts.Metadata), String),
    /// Full immutable prompt snapshot, read only for explicitly authorized callers.
    prompt_snapshot: fn(Connection, String) ->
      Result(Option(PromptSnapshot), String),
    /// The immutable assistant display name captured for this session.
    assistant_name: fn(Connection, String) -> Result(Option(String), String),
    /// Batched identity, prompt metadata, and family standing for listed
    /// sessions that exist, in no particular order.
    agent_snapshots: fn(Connection, List(String)) ->
      Result(List(AgentSnapshot), String),
    /// Non-importing session counts grouped by `cwd` for each listed workspace
    /// that has at least one session.
    counts_by_cwd: fn(Connection, List(String)) ->
      Result(List(#(String, Int)), String),
    /// Non-importing `#(session_id, origin)` pairs whose effective origin is
    /// in the listed origins.
    in_origins: fn(Connection, List(String)) ->
      Result(List(#(String, String)), String),
  )
}

/// Reads and writes of core's family tables, `session_family` and
/// `family_remote`, and the family facts the `sessions` table keeps.
pub type Family {
  Family(
    /// The session's family membership, or `None` for a root.
    member: fn(Connection, String) -> Result(Option(Member), String),
    /// The parent's children in creation order, closed ones included.
    children: fn(Connection, String) -> Result(List(Member), String),
    /// The children of the parent (the second argument) named the third.
    named: fn(Connection, String, String) -> Result(List(Member), String),
    /// The session's ID with its family name, else the name it was given,
    /// else its title; `None` when it has no row.
    address: fn(Connection, String) -> Result(Option(Address), String),
    /// The remote relative of the caller (the second argument) a move left
    /// behind, named by the third: "parent", its name, or its ID.
    remote: fn(Connection, String, String) -> Result(Option(Stub), String),
    /// The session that started the session as a peer, if it recorded one.
    started_by: fn(Connection, String) -> Result(Option(String), String),
    /// The session's role metadata, or `None` when it has no row.
    role: fn(Connection, String) -> Result(Option(String), String),
    /// Saves the role (the third argument) of an existing session.
    set_role: fn(Connection, String, String) -> Result(Nil, String),
    /// The child's effective workspace and verifier command, when it
    /// records a nonempty one.
    verifier: fn(Connection, String) ->
      Result(Option(#(String, String)), String),
    /// Saves a child's verifier command (the third argument).
    set_verifier: fn(Connection, String, String) -> Result(Nil, String),
    /// Whether a session outside every family was closed as a peer; the
    /// error `session not found` when it has no row.
    peer_closed: fn(Connection, String) -> Result(Bool, String),
  )
}

/// Reads of core's `transcript` table, its `continuation_markers`, and the
/// `transcript_text` index. Sequences are the transcript's `seq`. The
/// history reads hold a captured `Snapshot` and pass its bound.
pub type Transcript {
  Transcript(
    /// The session's transcript and continuation append boundaries; the
    /// error `could not capture history boundary` when none is read.
    snapshot: fn(Connection, String) -> Result(Snapshot, String),
    /// User and image-fit rows through the snapshot's bound, counted from
    /// the last covered sequence (the third argument).
    source_stats: fn(Connection, Snapshot, Int) -> Result(SourceStats, String),
    /// The nth (the fourth argument, from 1) user or image-fit row counting
    /// back from the bound (the third), as `source_stats` counts them.
    latest_user_seq: fn(Connection, String, Int, Int) ->
      Result(Option(Int), String),
    /// The first and last sequences strictly before the given one.
    rows_before: fn(Connection, String, Int) ->
      Result(Option(#(Int, Int)), String),
    /// The sequences of up to the fourth argument's rows after the third,
    /// in order.
    seqs: fn(Connection, String, Int, Int) -> Result(List(Int), String),
    /// When a range of sequences was written: the timestamps of its first
    /// row at or after the range's start and its last at or before its end.
    span: fn(Connection, String, #(Int, Int)) ->
      Result(Option(#(Int, Int)), String),
    /// The image-fit rows with sequences from the third argument through
    /// the fourth, newest first, as `#(seq, payload)`.
    image_fits: fn(Connection, String, Int, Int) ->
      Result(List(#(Int, BitArray)), String),
    /// A bounded page of stored source rows in ascending sequence order.
    /// The lower bound is exclusive and the upper bound is inclusive.
    sources: fn(Connection, String, Int, Int, Int) ->
      Result(List(SourceRow), String),
    conversation_page: fn(Connection, Snapshot, Int, Int) ->
      Result(conversation_text.Page, String),
    /// The payload of the user row at the sequence, if there is one.
    user_payload: fn(Connection, String, Int) ->
      Result(Option(BitArray), String),
    /// The sequences of up to the fourth argument's user rows whose payload
    /// may hold an image, newest first, before the third argument's (any
    /// for 0).
    uploads: fn(Connection, String, Int, Int) -> Result(List(Int), String),
    /// The session's newest rows, up to the third argument's, newest first,
    /// as `#(seq, payload)`.
    newest: fn(Connection, String, Int) ->
      Result(List(#(Int, BitArray)), String),
    /// The session's lowest and highest sequences, `#(1, 0)` with none.
    bounds: fn(Connection, String) -> Result(#(Int, Int), String),
    /// One window of a search, with the rows whose payload holds its probe.
    window: fn(Connection, Window) -> Result(Hits, String),
    /// The sessions with a row whose indexed text holds every trigram, or
    /// a row the index has not read yet; `None` when more than the third
    /// argument's rows may.
    candidates: fn(Connection, List(String), Int) ->
      Result(Option(List(String)), String),
    /// The session's newest rows whose indexed text holds every trigram, up
    /// to the fourth argument's.
    holding: fn(Connection, String, List(String), Int) ->
      Result(List(Int), String),
    /// The session's rows with these sequences, as `#(seq, payload)`, newest
    /// first. They stop with the row, in the order asked for, that takes their
    /// payloads past the fourth argument's bytes.
    payloads: fn(Connection, String, List(Int), Int) ->
      Result(List(#(Int, BitArray)), String),
  )
}

/// One window of a session's rows that a search pages through: up to
/// `rows` sequences within `low` through `high`, after `cursor` in the
/// search's direction, read before any payload, and of those the ones whose
/// payload holds `probe`, which SQLite matches case-insensitively.
pub type Window {
  Window(
    session: String,
    low: Int,
    high: Int,
    cursor: Int,
    ascending: Bool,
    rows: Int,
    probe: String,
  )
}

/// What a window held: the last sequence it read in the search's
/// direction, or -1 when it read none, and its rows whose payload holds the
/// probe, as `#(seq, payload)` in that direction.
pub type Hits {
  Hits(last: Int, rows: List(#(Int, BitArray)))
}

/// Reads and the one write of core's `mail` table, the daemon's inbox.
pub type Mail {
  Mail(
    /// The status of each listed letter the inbox holds, in no particular
    /// order.
    statuses: fn(Connection, List(String)) -> Result(List(Status), String),
    /// The letters still waiting for each listed recipient, neither
    /// delivered nor dropped, in no particular order.
    queued: fn(Connection, List(String)) -> Result(List(Status), String),
    /// Up to the fifth argument's letters filed under the second, delivered
    /// or never delivered as the third asks, with IDs after the fourth, in
    /// ID order.
    filed: fn(Connection, String, Bool, String, Int) ->
      Result(List(Status), String),
    /// The recipients of the listed letters not filed yet, each once.
    unfiled_recipients: fn(Connection, List(String)) ->
      Result(List(String), String),
    /// Files the listed letters not filed yet under the second argument.
    file: fn(Connection, String, List(String)) -> Result(Nil, String),
    /// The recipients of the tasks and requests the sender delivered, each
    /// once.
    requested: fn(Connection, String) -> Result(List(String), String),
    /// Open `#(session, owed, awaiting)` request counts for each listed
    /// session that has any.
    open_counts: fn(Connection, List(String)) ->
      Result(List(#(String, Int, Int)), String),
  )
}

/// Where one letter in the daemon's inbox stands: who it is for, when it
/// was stored, when it was delivered or dropped, how many deliveries were
/// attempted, and the last attempt's error. Times are Unix milliseconds.
/// `sdk/mail` names it `mail.Status`.
pub type Status {
  Status(
    id: String,
    recipient: String,
    created_at: Int,
    delivered_at: Option(Int),
    dropped_at: Option(Int),
    attempts: Int,
    last_error: Option(String),
  )
}

/// Reads and writes of core's `images` table, which keeps each image's
/// bytes once under its content hash.
pub type Images {
  Images(
    /// The payload stored under the hash, or `None` when there is none.
    payload: fn(Connection, String) -> Result(Option(Payload), String),
    /// Stores each `#(hash, base64)` payload as bytes, keeping one already
    /// stored under its hash.
    insert: fn(Connection, List(#(String, String))) -> Result(Nil, String),
  )
}

/// A stored image payload: its bytes, or the base64 text an older database
/// holds until its startup migration completes.
pub type Payload {
  Bytes(BitArray)
  Text(String)
}

/// Core's reads for `sdk/trace_source`: a session's rows and requests as a
/// trace export reports them. Each runs on the caller's snapshot.
pub type Trace {
  Trace(
    /// The session's highest transcript sequence and request ID, 0 with none.
    boundary: fn(Connection, String) -> Result(#(Int, Int), String),
    /// The newest user row at or below the third argument.
    newest_user: fn(Connection, String, Int) -> Result(Option(Int), String),
    /// The sequence and payload bytes of up to 128 rows after the third
    /// argument and at or below the fourth.
    sizes: fn(Connection, String, Int, Int) -> Result(List(#(Int, Int)), String),
    /// The rows after the third argument and at or below the fourth.
    rows: fn(Connection, String, Int, Int) -> Result(List(TraceRow), String),
    /// A page of the requests in the range, in ID order.
    requests: fn(Connection, String, RequestRange) ->
      Result(List(TraceRequest), String),
  )
}

/// The operations of a store without core's history, such as a test's: every
/// read fails.
pub fn untraced() -> Trace {
  let missing = "this store has no history"
  Trace(
    boundary: fn(_, _) { Error(missing) },
    newest_user: fn(_, _, _) { Error(missing) },
    sizes: fn(_, _, _, _) { Error(missing) },
    rows: fn(_, _, _, _) { Error(missing) },
    requests: fn(_, _, _) { Error(missing) },
  )
}

/// A stored transcript row with what the daemon recorded beside it.
pub type TraceRow {
  TraceRow(
    seq: Int,
    payload: BitArray,
    timestamp: Option(Int),
    thought_ms: Option(Int),
    phase: Option(String),
    /// The row's kind as `transcript.kind_json` stores it.
    kind: Option(String),
    tool_title: Option(String),
    tool_failed: Bool,
    turn_id: Option(String),
    input_id: Option(String),
    produced_by: Option(Int),
    first_sent_by: Option(Int),
    /// The files a person attached: each name and size, never a path.
    files: List(#(String, Int)),
  )
}

/// Requests with an ID after `after` and at most `request_upper`: those
/// attached to a row from `first` through `upper`, and unattached ones sent
/// after the last request attached before `first`. At most `limit`.
pub type RequestRange {
  RequestRange(
    first: Int,
    upper: Int,
    after: Int,
    request_upper: Int,
    limit: Int,
  )
}

/// A provider request without its account or the provider's error text.
pub type TraceRequest {
  TraceRequest(
    id: Int,
    /// The transcript row its response became, within the range.
    position: Option(Int),
    kind: String,
    profile: String,
    provider: String,
    model: String,
    effort: Option(String),
    started_ms: Int,
    finished_ms: Int,
    outcome: String,
    status: Option(Int),
    input_tokens: Option(Int),
    cached_input_tokens: Option(Int),
    cache_creation_tokens: Option(Int),
    output_tokens: Option(Int),
    reasoning_tokens: Option(Int),
    total_tokens: Option(Int),
  )
}

/// Reads of core's `provider_requests` table, which records each model call.
pub type Requests {
  Requests(
    /// The session's latest completed turn call whose response the
    /// transcript holds.
    last_turn: fn(Connection, String) -> Result(Option(LastTurn), String),
    /// The output tokens each listed call of the session reported, as
    /// `#(id, tokens)`; a call that reported none is left out.
    outputs: fn(Connection, String, List(Int)) ->
      Result(List(#(Int, Int)), String),
  )
}

/// A turn call's transcript sequence and its exact input identity: the hash
/// of its request head and how many projected inputs it carried.
/// `sdk/request_history` names it `request_history.LastTurn`.
pub type LastTurn {
  LastTurn(seq: Option(Int), head_hash: String, inputs: Int)
}

/// Reads of core's `transfer_occurrences` table, where an import records
/// what the daemon a session moved from ran after its export.
pub type Transfers {
  Transfers(
    /// The detail of the occurrence of the kind (the second argument, as
    /// `transfer.kind_name` spells it) under the origin and key, when the
    /// import recorded one: `Some(None)` for one without a detail, and
    /// `None` for none recorded.
    occurrence: fn(Connection, String, String, String) ->
      Result(Option(Option(String)), String),
  )
}
