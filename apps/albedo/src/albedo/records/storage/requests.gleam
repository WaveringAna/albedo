//// One durable row per provider request: every attempt albedo sends.
////
//// The transcript keeps what a turn said; it cannot say what the request
//// looked like when the provider saw it. Each row records what later cache
//// and quota analysis cannot recover: which account served, how long the
//// call took, what it cost in tokens (cached reads, cache writes split by
//// TTL, reasoning), how it ended (an HTTP status turns a 429 into a quota
//// reading), and a prefix identity — a hash of the request head plus the
//// projection that stands in for replaced history — so two rows can be told
//// apart as a warm append or a cache-busting rewrite without storing any
//// request body. Requests are never stored, only hashed.

import albedo/telemetry/delivery
import albedo/telemetry/metrics
import albedo_clock
import albedo_sqlite

import albedo/generated/sql/records/storage/requests_sql
import albedo/records/storage/stream_trace
import albedo_bytes/scalars
import albedo_model as types
import albedo_model/cost
import albedo_model/thread as threads
import albedo_sdk/core_tables
import albedo_sdk/request_history.{Prefix}
import albedo_sdk/store
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// What the call was for. A turn is the model loop; a summarizer is the
/// compaction summary call `loop.summarize` makes; a background call is one
/// an extension sent on the idle session, such as a cache-warming ping.
pub type Kind {
  Turn
  Summarizer
  Background
  Title
  Side
}

fn kind_name(kind: Kind) -> String {
  case kind {
    Turn -> "turn"
    Summarizer -> "summarizer"
    Background -> "background"
    Title -> "title"
    Side -> "side"
  }
}

/// How a call ended: completed, or failed with the HTTP status when there was
/// one and a bounded detail that keeps an error body readable, not whole.
pub type Outcome {
  Completed
  Failed(status: Option(Int), detail: String)
}

pub fn outcome(result: Result(a, types.Error)) -> Outcome {
  case result {
    Ok(_) -> Completed
    Error(types.Refused(_, status, detail)) -> Failed(status, bounded(detail))
    Error(types.Timeout(phase, waited_ms)) ->
      Failed(
        None,
        "Timeout "
          <> types.phase_name(phase)
          <> " after "
          <> int.to_string(waited_ms)
          <> " ms",
      )
    Error(error) -> Failed(None, string.inspect(error))
  }
}

/// Error bodies are truncated so one huge response cannot bloat the table.
const detail_limit = 2000

fn bounded(text: String) -> String {
  use <- bool.guard(when: scalars.length(text) <= detail_limit, return: text)
  scalars.take(text, detail_limit) <> "…[truncated]"
}

/// A request's prefix identity. `sdk/request_history` owns the value type.
pub type Prefix =
  request_history.Prefix

/// The prefix identity of a projected request: `projected` is the history the
/// request carries, `original` how many inputs of durable history it stands in
/// for, `replaced` how many of those it does not carry as they were, and
/// `strategy` the compaction strategy that prepared it, when one did.
pub fn prefix(
  instructions: String,
  tools: List(types.Tool),
  projected: List(types.Input),
  original: Int,
  replaced: Int,
  strategy: Option(String),
) -> Prefix {
  let suffix = original - replaced
  Prefix(
    head_hash: head_hash(instructions, tools),
    inputs: list.length(projected),
    replaced: Some(replaced),
    projection_hash: case replaced {
      0 -> None
      _ ->
        Some(inputs_hash(list.take(projected, list.length(projected) - suffix)))
    },
    strategy: strategy,
  )
}

/// The prefix identity of a request outside the session projection, whose
/// history is exactly what it says: nothing replaced anything.
pub fn direct_prefix(
  instructions: String,
  tools: List(types.Tool),
  inputs: List(types.Input),
) -> Prefix {
  Prefix(
    head_hash: head_hash(instructions, tools),
    inputs: list.length(inputs),
    replaced: None,
    projection_hash: None,
    strategy: None,
  )
}

/// The hash of a request head: its instructions and the tools it offers.
fn head_hash(instructions: String, tools: List(types.Tool)) -> String {
  json.object([
    #("instructions", json.string(instructions)),
    #("tools", tools_json(tools)),
  ])
  |> json.to_string
  |> hash
}

/// The hash of the tools a request offers, as its head hash encodes them.
pub fn tools_hash(tools: List(types.Tool)) -> String {
  tools_json(tools) |> json.to_string |> hash
}

fn tools_json(tools: List(types.Tool)) -> Json {
  json.array(tools, fn(tool) {
    json.object([
      #("name", json.string(tool.name)),
      #("description", json.string(tool.description)),
      #("parameters", tool.parameters),
      #("strict", json.bool(tool.strict)),
    ])
  })
}

/// The hash of a run of inputs, as request rows identify them.
fn inputs_hash(inputs: List(types.Input)) -> String {
  inputs
  |> list.map(input_identity)
  |> string.join("\n")
  |> hash
}

/// A cumulative hash over the whole request, kept at a few positions so two
/// rows can be compared without a stored body: head, then each input folded
/// in order. The row keeps the running hash after every `chain_stride`th
/// input and after each of the last `chain_tail`, as `position:hash` pairs,
/// shortened to 12 hex digits. A request that extends an earlier one agrees
/// with it at every position they share, so the first position where two
/// rows disagree bounds where their prefixes drifted, and an append-only
/// request equals its predecessor's last position at the same position.
pub fn input_chain(
  instructions: String,
  tools: List(types.Tool),
  inputs: List(types.Input),
) -> String {
  input_chain_from_head(head_hash(instructions, tools), inputs)
}

/// Compute the input chain for the same request whose head was already hashed.
pub fn input_chain_from_head(
  head: String,
  inputs: List(types.Input),
) -> String {
  let total = list.length(inputs)
  let start = bit_array.from_string(head)
  let #(_, marks) =
    list.index_fold(inputs, #(start, []), fn(state, input, index) {
      let #(running, marks) = state
      let running = chained(running, input)
      let position = index + 1
      case position % chain_stride == 0 || position > total - chain_tail {
        True -> #(running, [#(position, running), ..marks])
        False -> #(running, marks)
      }
    })
  marks
  |> list.reverse
  |> list.map(fn(mark) {
    let #(position, running) = mark
    int.to_string(position) <> ":" <> short_hex(running)
  })
  |> string.join(",")
}

/// The running hash after one more input.
fn chained(running: BitArray, input: types.Input) -> BitArray {
  bit_array.append(running, bit_array.from_string(input_identity(input)))
  |> crypto.hash(crypto.Sha256, _)
}

const chain_stride = 16

const chain_tail = 4

fn short_hex(digest: BitArray) -> String {
  digest
  |> bit_array.base16_encode
  |> string.lowercase
  |> scalars.take(12)
}

fn input_identity(input: types.Input) -> String {
  case input {
    types.User(text) -> "user\n" <> text
    types.Assistant(text) -> "assistant\n" <> text
    types.UserImage(text, images) ->
      "user_image\n"
      <> string.join(list.map(images, types.image_identity), "\n")
      <> "\n"
      <> text
    types.ToolOutput(id, output, images) ->
      "tool_output\n"
      <> id
      <> "\n"
      <> output
      <> string.concat(
        list.map(images, fn(image) { "\n" <> types.image_identity(image) }),
      )
    types.Replay(item) -> "replay\n" <> json.to_string(types.replay_json(item))
  }
}

fn hash(text: String) -> String {
  text
  |> bit_array.from_string
  |> crypto.hash(crypto.Sha256, _)
  |> bit_array.base16_encode
  |> string.lowercase
}

/// One provider call, as it is about to be recorded.
pub type Call {
  Call(
    session: String,
    kind: Kind,
    /// The saved profile the request went through.
    profile: String,
    /// How the request reached the provider: protocol and endpoint.
    provider: String,
    /// Non-secret label of the account that served; None without a pool.
    account: Option(String),
    model: String,
    /// The reasoning effort the request asked for, when it set one.
    effort: Option(String),
    started_ms: Int,
    finished_ms: Int,
    outcome: Outcome,
    usage: Option(types.Usage),
    prefix: Prefix,
    /// Where the request asked the provider to cache, and for how long.
    cache_marks: List(types.CacheMark),
    run_id: String,
    /// The request's `input_chain`.
    input_chain: String,
    /// What the attempt streamed before it ended.
    streamed: stream_trace.Streamed,
    /// What the response reported about itself before it ended.
    reported: stream_trace.Reported,
    /// The output limit the request was sent with, as resolved for it.
    max_output_tokens: Option(Int),
    /// The room the window left the request's output, as resolved for it.
    output_room: Option(Int),
    /// The conversation the provider kept with this call's reply, when it
    /// kept one.
    kept: Option(Kept),
  )
}

/// A conversation the provider kept: the reply to continue it from, how many
/// inputs it holds, that reply's own included, and `held_hash` of them.
pub type Kept {
  Kept(thread: String, inputs: Int, hash: String)
}

/// What the provider holds after answering `inputs` under `head` with
/// `output`, when `turn` says it kept the conversation.
pub fn kept(
  head: String,
  inputs: List(types.Input),
  turn: types.Turn,
) -> Option(Kept) {
  use thread <- option.map(turn.thread)
  let held = list.append(inputs, list.map(turn.output, types.Replay))
  Kept(thread, list.length(held), held_hash(head, held))
}

/// Every input a kept conversation holds, hashed in order under its head.
/// Unlike `input_chain`'s shortened marks it decides what a request leaves
/// out, so it is the whole digest.
fn held_hash(head: String, inputs: List(types.Input)) -> String {
  list.fold(inputs, bit_array.from_string(head), chained)
  |> bit_array.base16_encode
  |> string.lowercase
}

/// Where a request goes. A kept conversation is continued only on the route
/// that kept it.
pub type Route {
  Route(
    profile: String,
    provider: String,
    account: Option(String),
    model: String,
  )
}

/// What the session's next turn asks of the provider's copy of its
/// conversation: to continue the one its last completed turn left on this
/// `route`, when `inputs` are exactly what that holds and then only new
/// input, and otherwise to keep a new one. A fold, a rewind, dropped media
/// and a changed prompt or tool each change what is hashed.
pub fn thread(
  database: store.Store,
  session: String,
  route: Route,
  head: String,
  inputs: List(types.Input),
) -> types.Thread {
  let last =
    store.snapshot(database, requests_sql.last_thread(db: _, session:))
    |> result.map(list.first)
  case last {
    Ok(Ok(requests_sql.ThreadRow(
      profile:,
      provider:,
      account:,
      model:,
      thread: Some(thread),
      thread_inputs: Some(count),
      thread_hash: Some(hash),
    ))) -> {
      let #(held, added) = list.split(inputs, count)
      case
        Route(profile, provider, account, model) == route
        && added != []
        && !list.any(added, threads.said_by_the_model)
        && list.length(held) == count
        && held_hash(head, held) == hash
      {
        True -> types.ContinueThread(thread)
        False -> types.StartThread
      }
    }
    _ -> types.StartThread
  }
}

/// Writes one row and answers its id, so the caller can attach the transcript
/// seq the call produced, once the row is committed. The same transaction adds
/// the figures of the row to the total cost of the session.
pub fn record(database: store.Store, call: Call) -> Result(Int, String) {
  record_with_observation(database, call, call.usage)
}

/// Like `record`, but observe only what the provider actually supplied when
/// `call.usage` includes defaults required by the ledger.
pub fn record_with_observation(
  database: store.Store,
  call: Call,
  observed: Option(types.Usage),
) -> Result(Int, String) {
  let Call(session:, reported:, ..) = call
  let saved =
    store.query(database, fn(db) {
      use <- store.transaction(db)
      use id <- result.try(insert_request(db, call))
      use _ <- result.try(spend_in(db, session, reported.cost))
      Ok(id)
    })
  metrics.request(kind_name(call.kind), result.is_ok(saved), observed)
  case call.kind {
    Turn -> delivery.request(session, result.is_ok(saved), observed)
    _ -> Nil
  }
  saved
}

/// Adds the figures of this call to the total cost of the session, in the same
/// transaction as the row. The rows are the record, and the session keeps their
/// total, so a client reads one value and does not scan the rows. Every row
/// counts, because every attempt costs money: a retry, a summarizer call, a
/// cache-warming ping. A call that names no figure adds nothing.
fn spend_in(
  db: sqlight.Connection,
  session: String,
  figures: Option(types.Cost),
) -> Result(Nil, String) {
  case figures {
    None -> Ok(Nil)
    Some(figures) -> {
      use previous <- result.try(read_spend(db, session, "session spend"))
      let spent = cost.add_cost(option.unwrap(previous, cost.no_cost), figures)
      requests_sql.set_session_spend(
        db:,
        usage_spent: Some(cost_text(spent)),
        session:,
      )
    }
  }
}

/// Read the stored total on the caller's connection.
pub fn read_spend(
  db: sqlight.Connection,
  session: String,
  missing: String,
) -> Result(Option(types.Cost), String) {
  use spent <- result.map(
    requests_sql.session_spend(db:, session:)
    |> albedo_sqlite.first(missing:),
  )
  option.then(spent, cost.from_json)
}

fn insert_request(db: sqlight.Connection, call: Call) -> Result(Int, String) {
  let Call(
    session,
    kind,
    profile,
    provider,
    account,
    model,
    effort,
    started_ms,
    finished_ms,
    outcome,
    usage,
    prefix,
    cache_marks,
    run_id,
    input_chain,
    streamed,
    reported,
    max_output_tokens,
    output_room,
    kept,
  ) = call
  let Prefix(head_hash, inputs, replaced, projection_hash, strategy) = prefix
  let #(status, error) = case outcome {
    Completed -> #(None, None)
    Failed(status, detail) -> #(status, Some(bounded(detail)))
  }
  let #(input, output, cached, creation, write_5m, write_1h, reasoning) = case
    usage
  {
    Some(types.Usage(
      input,
      output,
      cached,
      creation,
      write_5m,
      write_1h,
      reasoning,
    )) -> #(
      Some(input),
      Some(output),
      cached,
      creation,
      write_5m,
      write_1h,
      reasoning,
    )
    None -> #(None, None, None, None, None, None, None)
  }
  requests_sql.insert_request(
    db:,
    session:,
    kind: kind_name(kind),
    profile:,
    provider:,
    account:,
    model:,
    started_ms:,
    finished_ms:,
    outcome: case outcome {
      Completed -> "ok"
      Failed(..) -> "error"
    },
    status:,
    error:,
    input_tokens: input,
    cached_input_tokens: cached,
    cache_creation_tokens: creation,
    cache_write_5m_tokens: write_5m,
    cache_write_1h_tokens: write_1h,
    output_tokens: output,
    reasoning_tokens: reasoning,
    head_hash:,
    inputs:,
    replaced:,
    projection_hash:,
    strategy:,
    cache_marks: json.array(cache_marks, cache_mark_json) |> json.to_string,
    run_id: Some(run_id),
    input_chain: Some(input_chain),
    first_event_ms: streamed.first_event_ms,
    streamed_events: Some(streamed.events),
    streamed_thinking_bytes: Some(streamed.thinking_bytes),
    streamed_output_bytes: Some(streamed.output_bytes),
    first_byte_ms: reported.first_byte_ms,
    total_tokens: reported.total_tokens,
    response_id: reported.response_id,
    model_version: reported.model_version,
    trace_id: reported.trace_id,
    effort:,
    cost: option.map(reported.cost, cost_text),
    max_output_tokens:,
    output_room:,
    thread: option.map(kept, fn(kept) { kept.thread }),
    thread_inputs: option.map(kept, fn(kept) { kept.inputs }),
    thread_hash: option.map(kept, fn(kept) { kept.hash }),
  )
  |> albedo_sqlite.first(missing: "provider request row id")
}

/// Attaches the transcript row a recorded call produced, in the transaction
/// that commits that row.
pub fn attach_in(
  db: sqlight.Connection,
  session: String,
  row: Int,
  seq: Int,
) -> Result(Nil, String) {
  requests_sql.attach_request(db:, seq: Some(seq), id: row, session:)
}

/// One stored row, as the read path answers it.
pub type Row {
  Row(
    id: Int,
    session: String,
    seq: Option(Int),
    kind: String,
    profile: String,
    provider: String,
    account: Option(String),
    model: String,
    /// None when the request set no effort, or for a row written before
    /// effort was recorded.
    effort: Option(String),
    started_ms: Int,
    finished_ms: Int,
    outcome: String,
    status: Option(Int),
    error: Option(String),
    input_tokens: Option(Int),
    cached_input_tokens: Option(Int),
    cache_creation_tokens: Option(Int),
    cache_write_5m_tokens: Option(Int),
    cache_write_1h_tokens: Option(Int),
    output_tokens: Option(Int),
    reasoning_tokens: Option(Int),
    head_hash: String,
    inputs: Int,
    replaced: Option(Int),
    projection_hash: Option(String),
    strategy: Option(String),
    cache_marks: List(types.CacheMark),
    run_id: Option(String),
    /// None for a row written before the chain was recorded.
    input_chain: Option(String),
    /// None for a row written before streams were traced.
    streamed: Option(stream_trace.Streamed),
    /// Delay to the response headers; None when none came, or for a row
    /// written before it was recorded.
    first_byte_ms: Option(Int),
    /// The provider's own total, when it reports one: on Gemini routes it
    /// also counts thinking the thought count leaves out.
    total_tokens: Option(Int),
    response_id: Option(String),
    model_version: Option(String),
    trace_id: Option(String),
    /// The cost that the provider reported for the call. None when the provider
    /// names no cost, or for a row written before the ledger kept it.
    cost: Option(types.Cost),
    /// The output limit and window room the request was sent with, so a
    /// restored call sends the same request. None when the route set none,
    /// or for a row written before they were recorded.
    max_output_tokens: Option(Int),
    output_room: Option(Int),
  )
}

/// Rows after `after` finished at or after `since_ms`, oldest first;
/// at most `limit` rows and the id to continue from.
pub fn page(
  database: store.Store,
  session: String,
  after: Int,
  since_ms: Int,
  limit: Int,
) -> Result(#(List(Row), Int), String) {
  store.snapshot(database, fn(db) {
    use rows <- result.try(
      requests_sql.page(db:, session:, after:, since_ms:, limit:)
      |> request_rows,
    )
    let next =
      rows
      |> list.last
      |> result.map(fn(row) { row.id })
      |> result.unwrap(after)
    Ok(#(rows, next))
  })
}

/// The reads `core_store.tables` gathers for `sdk/request_history`, which
/// checks a caller's session rule before it calls them.
pub fn operations() -> core_tables.Requests {
  core_tables.Requests(last_turn: last_turn_identity, outputs:)
}

fn last_turn_identity(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(core_tables.LastTurn), String) {
  use rows <- result.try(requests_sql.last_turn_identity(db:, session:))
  Ok(
    list.first(rows)
    |> option.from_result
    |> option.map(fn(row) {
      core_tables.LastTurn(row.seq, row.head_hash, row.inputs)
    }),
  )
}

fn outputs(
  db: sqlight.Connection,
  session: String,
  ids: List(Int),
) -> Result(List(#(Int, Int)), String) {
  let ids = json.array(ids, json.int) |> json.to_string
  use rows <- result.try(requests_sql.outputs(db:, session:, ids:))
  Ok(list.map(rows, fn(row) { #(row.id, row.output_tokens) }))
}

/// The session's latest completed turn call whose response the transcript
/// holds, with the background calls since then that repeated its prefix
/// (cache-warming pings), oldest first.
pub fn last_turn(
  database: store.Store,
  session: String,
) -> Result(Option(#(Row, List(Row))), String) {
  store.snapshot(database, fn(db) {
    use turns <- result.try(
      requests_sql.last_turn(db:, session:) |> request_rows,
    )
    case turns {
      [] -> Ok(None)
      [turn, ..] -> {
        use pings <- result.map(
          requests_sql.pings(
            db:,
            session:,
            after: turn.id,
            head_hash: turn.head_hash,
            inputs: turn.inputs,
          )
          |> request_rows,
        )
        Some(#(turn, pings))
      }
    }
  })
}

/// The prefix identity a row was recorded with.
pub fn row_prefix(row: Row) -> Prefix {
  Prefix(
    row.head_hash,
    row.inputs,
    row.replaced,
    row.projection_hash,
    row.strategy,
  )
}

/// The usage a row recorded, when the call reported one.
pub fn row_usage(row: Row) -> Option(types.Usage) {
  case row.input_tokens, row.output_tokens {
    Some(input), Some(output) ->
      Some(types.Usage(
        input,
        output,
        row.cached_input_tokens,
        row.cache_creation_tokens,
        row.cache_write_5m_tokens,
        row.cache_write_1h_tokens,
        row.reasoning_tokens,
      ))
    _, _ -> None
  }
}

/// What a request head (its instructions and tools, under the hour-long
/// cache marks) takes up, from the latest call through `profile` to `model`
/// that wrote that head's hour-long entries: its read covered a prefix, and
/// those writes the rest. Any session's call counts, since the head is the
/// same whichever conversation follows it; `None` when none measured it.
pub fn head_tokens(
  database: store.Store,
  profile: String,
  model: String,
  head_hash: String,
) -> Option(Int) {
  store.snapshot(database, requests_sql.head_tokens(
    db: _,
    head_hash:,
    model:,
    profile:,
  ))
  |> albedo_sqlite.first(missing: "")
  |> option.from_result
}

// TODO: a per-model floor from each cache's block size. Argon rounds what it
// caches down by about 2k tokens, flash by up to about 6k, and Claude's reads
// are exact, so one floor has to clear the coarsest of them.
/// The smallest loss worth telling anyone about.
const miss_floor = 8192

/// A loss also has to be a twentieth of the prompt, so a big context rounding
/// a little off is not one.
const miss_share = 20

/// What a call read uncached that the call before it left cached.
pub type Loss {
  /// The provider let go of the prefix the call repeated.
  Missed(tokens: Int)
  /// The call did not repeat it: its history changed before its new inputs,
  /// so albedo sent something the provider had not cached.
  Drifted(tokens: Int)
}

/// How many tokens the call at `row_id` read uncached that the call before it
/// left cached, when nothing explains it: the same model, effort, head and
/// projection, a longer history, and a gap shorter than `whole_for_ms`, how
/// long the provider's cache is expected to keep. `None` when it read what it
/// should.
pub fn cache_loss(
  database: store.Store,
  session: String,
  row_id: Int,
  whole_for_ms: Option(Int),
) -> Option(Loss) {
  store.snapshot(database, fn(db) {
    requests_sql.cache_loss(db:, session:, id: row_id) |> request_rows
  })
  |> result.unwrap([])
  |> fn(rows) {
    case rows, whole_for_ms {
      [current, previous], Some(whole) if current.id == row_id ->
        loss_between(previous, current, whole)
      _, _ -> None
    }
  }
}

/// `cache_loss` for two calls already read.
pub fn loss_between(
  previous: Row,
  current: Row,
  whole_for_ms: Int,
) -> Option(Loss) {
  let warm = current.started_ms - previous.finished_ms < whole_for_ms
  case
    same_cache_prefix(previous, current) && warm,
    previous.cached_input_tokens,
    current.input_tokens
  {
    True, Some(read), Some(input) if read > 0 ->
      classify_cache_loss(previous, current, read, input)
    _, _, _ -> None
  }
}

fn same_cache_prefix(previous: Row, current: Row) -> Bool {
  previous.model == current.model
  && previous.effort == current.effort
  && previous.head_hash == current.head_hash
  && previous.replaced == current.replaced
  && previous.projection_hash == current.projection_hash
  && current.inputs > previous.inputs
}

fn classify_cache_loss(
  previous: Row,
  current: Row,
  read: Int,
  input: Int,
) -> Option(Loss) {
  // What the previous call left cached: all it wrote under its marks,
  // or, from a provider that caches on its own, its whole prompt.
  let left = case previous.cache_creation_tokens, previous.input_tokens {
    Some(written), _ if written > 0 -> read + written
    _, Some(prompt) -> prompt
    _, None -> read
  }
  let lost = left - option.unwrap(current.cached_input_tokens, 0)
  case lost >= miss_floor && lost * miss_share > input {
    False -> None
    True ->
      case drifted(previous, current) {
        True -> Some(Drifted(lost))
        False -> Some(Missed(lost))
      }
  }
}

/// Whether two rows' input chains disagree at a position both kept: the later
/// request did not repeat the earlier one's history. Rows without a chain
/// cannot say, and neither can a later row that kept none of the earlier
/// one's positions.
fn drifted(previous: Row, current: Row) -> Bool {
  case previous.input_chain, current.input_chain {
    Some(earlier), Some(later) -> {
      let later = chain_marks(later)
      list.any(chain_marks(earlier), fn(mark) {
        case list.key_find(later, mark.0) {
          Ok(hash) -> hash != mark.1
          Error(_) -> False
        }
      })
    }
    _, _ -> False
  }
}

/// The `position:hash` pairs of an `input_chain`.
fn chain_marks(chain: String) -> List(#(Int, String)) {
  string.split(chain, ",")
  |> list.filter_map(fn(mark) {
    use #(position, hash) <- result.try(string.split_once(mark, ":"))
    int.parse(position) |> result.map(fn(position) { #(position, hash) })
  })
}

fn request_rows(
  rows: Result(List(requests_sql.RequestRow), String),
) -> Result(List(Row), String) {
  use rows <- result.try(rows)
  list.try_map(rows, request_row)
}

fn request_row(row: requests_sql.RequestRow) -> Result(Row, String) {
  use cache_marks <- result.try(
    json.parse(row.cache_marks, decode.list(cache_mark_decoder()))
    |> result.replace_error("invalid stored cache marks"),
  )
  let streamed =
    option.map(row.streamed_events, fn(events) {
      stream_trace.Streamed(
        row.first_event_ms,
        events,
        option.unwrap(row.streamed_thinking_bytes, 0),
        option.unwrap(row.streamed_output_bytes, 0),
      )
    })
  Ok(Row(
    id: row.id,
    session: row.session,
    seq: row.seq,
    kind: row.kind,
    profile: row.profile,
    provider: row.provider,
    account: row.account,
    model: row.model,
    effort: row.effort,
    started_ms: row.started_ms,
    finished_ms: row.finished_ms,
    outcome: row.outcome,
    status: row.status,
    error: row.error,
    input_tokens: row.input_tokens,
    cached_input_tokens: row.cached_input_tokens,
    cache_creation_tokens: row.cache_creation_tokens,
    cache_write_5m_tokens: row.cache_write_5m_tokens,
    cache_write_1h_tokens: row.cache_write_1h_tokens,
    output_tokens: row.output_tokens,
    reasoning_tokens: row.reasoning_tokens,
    head_hash: row.head_hash,
    inputs: row.inputs,
    replaced: row.replaced,
    projection_hash: row.projection_hash,
    strategy: row.strategy,
    cache_marks:,
    run_id: row.run_id,
    input_chain: row.input_chain,
    streamed:,
    first_byte_ms: row.first_byte_ms,
    total_tokens: row.total_tokens,
    response_id: row.response_id,
    model_version: row.model_version,
    trace_id: row.trace_id,
    cost: option.then(row.cost, cost.from_json),
    max_output_tokens: row.max_output_tokens,
    output_room: row.output_room,
  ))
}

/// A durable cache mark: `{"through":"tools"|"shared"|"system"|"input",
/// "index"?, "ttlSeconds"}`.
fn cache_mark_json(mark: types.CacheMark) -> Json {
  let through = case mark.through {
    types.ToolsSpan -> [#("through", json.string("tools"))]
    types.SharedSystemSpan -> [#("through", json.string("shared"))]
    types.SystemSpan -> [#("through", json.string("system"))]
    types.InputSpan(index) -> [
      #("through", json.string("input")),
      #("index", json.int(index)),
    ]
  }
  json.object(
    list.append(through, [#("ttlSeconds", json.int(mark.ttl_seconds))]),
  )
}

/// The stored form of a cost: the figures that the provider named, as JSON.
fn cost_text(value: types.Cost) -> String {
  json.to_string(cost.to_json(value))
}

fn cache_mark_decoder() -> decode.Decoder(types.CacheMark) {
  use through <- decode.field("through", decode.string)
  use index <- decode.optional_field("index", 0, decode.int)
  use ttl_seconds <- decode.field("ttlSeconds", decode.int)
  case through {
    "tools" -> decode.success(types.ToolsSpan)
    "shared" -> decode.success(types.SharedSystemSpan)
    "system" -> decode.success(types.SystemSpan)
    "input" -> decode.success(types.InputSpan(index))
    _ -> decode.failure(types.SystemSpan, "a cache mark span")
  }
  |> decode.map(types.CacheMark(_, ttl_seconds))
}

/// The ms clock request rows are timestamped with.
pub fn now() -> Int {
  albedo_clock.system_ms()
}

/// Rows a page asks for when it does not say.
/// What reported usage says the transcript rows at `seqs` cost, for each row
/// it can price: a reply costs its call's output tokens, on the last row
/// that call wrote; the rows a call first sent cost the growth of its input
/// over the call whose reply it replayed (`input(n) - input(p) - output(p)`),
/// on the last of them, when both calls had the same model, head, projection
/// and strategy. The other rows of a priced batch cost 0. Rows reported usage
/// cannot price are absent.
pub fn row_costs(
  database: store.Store,
  session: String,
  seqs: List(Int),
) -> Result(dict.Dict(Int, Int), String) {
  store.snapshot(database, fn(db) {
    let seqs = json.array(seqs, json.int) |> json.to_string
    use rows <- result.try(requests_sql.linked_rows(db:, session:, seqs:))
    let ids =
      list.flat_map(rows, fn(row) {
        option.values([row.produced_by, row.first_sent_by])
      })
      |> list.unique
    let ids = json.array(ids, json.int) |> json.to_string
    use calls <- result.map(requests_sql.metering_by_ids(db:, session:, ids:))
    let calls = list.map(calls, fn(call) { #(call.id, call) }) |> dict.from_list
    dict.merge(reply_costs(rows, calls), sent_costs(rows, calls))
  })
}

type Linked =
  requests_sql.LinkedRowsRow

type Metering =
  requests_sql.MeteringByIdsRow

/// Each call's output on the last row it wrote, 0 on its other rows.
fn reply_costs(
  rows: List(Linked),
  calls: dict.Dict(Int, Metering),
) -> dict.Dict(Int, Int) {
  rows
  |> list.filter_map(fn(row) {
    option.to_result(row.produced_by, Nil)
    |> result.map(fn(call) { #(call, row) })
  })
  |> batches
  |> list.flat_map(fn(batch) {
    let #(call, seqs) = batch
    case dict.get(calls, call) {
      Ok(requests_sql.MeteringByIdsRow(output_tokens: Some(output), ..)) ->
        priced(seqs, output)
      _ -> []
    }
  })
  |> dict.from_list
}

/// Each call's input growth over the call it continued, on the last row it
/// first sent that no call wrote, 0 on the others.
fn sent_costs(
  rows: List(Linked),
  calls: dict.Dict(Int, Metering),
) -> dict.Dict(Int, Int) {
  rows
  |> list.filter_map(fn(row) {
    option.to_result(row.first_sent_by, Nil)
    |> result.map(fn(call) { #(call, row) })
  })
  |> batches_of
  |> list.flat_map(fn(batch) {
    let #(call, members) = batch
    let fresh =
      list.filter_map(members, fn(row) {
        case row.produced_by {
          None -> Ok(row.seq)
          Some(_) -> Error(Nil)
        }
      })
    let previous =
      list.filter_map(members, fn(row) {
        option.to_result(row.produced_by, Nil)
      })
      |> list.unique
    case dict.get(calls, call), previous {
      Ok(current), [earlier] ->
        case dict.get(calls, earlier) {
          Ok(earlier) ->
            case growth(earlier, current) {
              Some(tokens) -> priced(fresh, tokens)
              None -> []
            }
          Error(Nil) -> []
        }
      _, _ -> []
    }
  })
  |> dict.from_list
}

/// The input `current` added over `previous` beyond its replayed output,
/// when both carried the same prefix shape.
fn growth(previous: Metering, current: Metering) -> Option(Int) {
  let same =
    previous.model == current.model
    && previous.head_hash == current.head_hash
    && previous.replaced == current.replaced
    && previous.projection_hash == current.projection_hash
    && previous.strategy == current.strategy
  case
    same,
    previous.input_tokens,
    previous.output_tokens,
    current.input_tokens
  {
    True, Some(before), Some(output), Some(after) if after >= before + output ->
      Some(after - before - output)
    _, _, _, _ -> None
  }
}

fn batches(pairs: List(#(Int, Linked))) -> List(#(Int, List(Int))) {
  batches_of(pairs)
  |> list.map(fn(batch) {
    #(batch.0, list.map(batch.1, fn(row: Linked) { row.seq }))
  })
}

fn batches_of(pairs: List(#(Int, Linked))) -> List(#(Int, List(Linked))) {
  list.group(pairs, fn(pair) { pair.0 })
  |> dict.to_list
  |> list.map(fn(group) {
    #(group.0, list.map(list.reverse(group.1), fn(pair) { pair.1 }))
  })
}

/// `tokens` on the last of `seqs`, 0 on the rest.
fn priced(seqs: List(Int), tokens: Int) -> List(#(Int, Int)) {
  case list.reverse(seqs) {
    [] -> []
    [last, ..rest] -> [#(last, tokens), ..list.map(rest, fn(seq) { #(seq, 0) })]
  }
}
