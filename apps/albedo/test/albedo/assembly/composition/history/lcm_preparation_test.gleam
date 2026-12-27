//// Payload decode counts are a performance invariant invisible to HTTP E2E.
//// A long archived prefix must not be decoded by an ordinary preparation.

import albedo/records/storage/sessions/family as core_family
import albedo_sdk/session_info

import albedo/assembly/composition/extensions
import albedo/records/history/conversation
import albedo/runtime
import albedo/support/trace_lock
import albedo_ext_lcm/extension as lcm_extension
import albedo_ext_lcm/memory
import albedo_lcm as lcm
import albedo_lcm/graph
import albedo_model as types
import albedo_protect
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleeunit/should

/// `run`'s value and how many payload decodes the caller and the store
/// `owner` ran meanwhile, counted by call tracing rather than production
/// metrics.
fn count_decodes(owner: process.Pid, run: fn() -> a) -> #(a, Int) {
  use <- trace_lock.exclusive
  let processes = list.unique([process.self(), owner])
  let patterns = [
    #(codec(), atom.create("unpack"), 2),
    #(codec(), atom.create("unpack_fit"), 2),
  ]
  let started = process.new_subject()
  let tracer =
    process.spawn_unlinked(fn() {
      let requests = process.new_subject()
      process.send(started, requests)
      collect(requests, 0, None)
    })
  let assert Ok(requests) = process.receive(started, 5000)
  list.each(patterns, fn(pattern) { trace_pattern(pattern, True, [Local]) })
  list.each(processes, fn(pid) { trace(pid, True, [Call, Tracer(tracer)]) })
  use <- albedo_protect.finally(after: fn() {
    list.each(processes, fn(pid) { trace(pid, False, [Call]) })
    list.each(patterns, fn(pattern) { trace_pattern(pattern, False, [Local]) })
    process.kill(tracer)
  })
  let value = run()
  let reply = process.new_subject()
  process.send(requests, #(reply, processes))
  #(value, process.receive_forever(reply))
}

type Traced {
  Decoded
  CountRequested(reply: process.Subject(Int), processes: List(process.Pid))
  Delivered(ref: Dynamic)
  Ignored
}

/// The tracer drains its own delivery markers before answering. Call
/// tracing stays enabled until the markers arrive, so queued events count.
fn collect(
  requests: process.Subject(#(process.Subject(Int), List(process.Pid))),
  count: Int,
  finish: Option(#(process.Subject(Int), List(Dynamic))),
) -> Nil {
  let traced =
    process.new_selector()
    |> process.select_map(requests, fn(request) {
      CountRequested(request.0, request.1)
    })
    |> process.select_record(atom.create("trace"), 3, fn(message) {
      case is_decode(message) {
        True -> Decoded
        False -> Ignored
      }
    })
    |> process.select_record(atom.create("trace_delivered"), 2, fn(message) {
      let assert Ok(ref) = decode.run(message, decode.at([2], decode.dynamic))
      Delivered(ref)
    })
    |> process.select_other(fn(_) { Ignored })
  case process.selector_receive_forever(traced), finish {
    Decoded, _ -> collect(requests, count + 1, finish)
    CountRequested(reply, processes), _ -> {
      let refs = list.map(processes, trace_delivered)
      collect(requests, count, Some(#(reply, refs)))
    }
    Delivered(ref), Some(#(reply, refs)) ->
      case list.filter(refs, fn(pending) { pending != ref }) {
        [] -> {
          process.send(reply, count)
          collect(requests, count, None)
        }
        pending -> collect(requests, count, Some(#(reply, pending)))
      }
    _, _ -> collect(requests, count, finish)
  }
}

/// A `{trace, _, call, {transcript_codec, unpack | unpack_fit, [_, _]}}`.
fn is_decode(message: Dynamic) -> Bool {
  let call = {
    use module <- decode.subfield([3, 0], atom.decoder())
    use function <- decode.subfield([3, 1], atom.decoder())
    use arguments <- decode.subfield([3, 2], decode.list(decode.dynamic))
    decode.success(#(module, atom.to_string(function), list.length(arguments)))
  }
  case decode.run(message, call) {
    Ok(#(module, "unpack", 2)) | Ok(#(module, "unpack_fit", 2)) ->
      module == codec()
    _ -> False
  }
}

fn codec() -> atom.Atom {
  atom.create("albedo_sdk@transcript_codec")
}

type PatternFlag {
  Local
}

type TraceFlag {
  Call
  Tracer(process.Pid)
}

@external(erlang, "erlang", "trace_pattern")
fn trace_pattern(
  function: #(atom.Atom, atom.Atom, Int),
  enable: Bool,
  flags: List(PatternFlag),
) -> Int

@external(erlang, "erlang", "trace")
fn trace(pid: process.Pid, enable: Bool, flags: List(TraceFlag)) -> Int

@external(erlang, "erlang", "trace_delivered")
fn trace_delivered(pid: process.Pid) -> Dynamic

pub fn below_trigger_and_stored_prior_do_not_decode_archived_payloads_test() -> Nil {
  let installed = [
    memory.extension(),
    lcm_extension.configured_extension(lcm.Config(Some(2000), Some(90), 1)),
  ]
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(installed, ["lcm-memory", "coding-lcm"]),
    )
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = core_family.initialise(ledger)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        "preparation",
        "test",
        "/tmp",
        "provider",
        "model",
        types.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  let archived =
    list.repeat(Nil, 400)
    |> list.flat_map(fn(_) {
      [types.User("archived user"), types.Assistant("archived answer")]
    })
  let inputs =
    list.append(archived, [types.User("latest"), types.Assistant("tail")])
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      "preparation",
      inputs,
      session_info.Idle,
      Some("provider"),
    )
  let assert Ok(rows) = conversation.load_sources(ledger, "preparation")
  let assert [first, ..] = rows
  let assert Ok(last) = list.last(list.take(rows, 800))
  let assert Ok(_) =
    graph.save_leaves(lcm_storage(ledger), "preparation", [
      graph.Leaf(
        first.source.seq,
        last.source.seq,
        "archived prefix",
        False,
        None,
      ),
    ])
  let #(control, positive_decodes) =
    count_decodes(store.owner(ledger), fn() {
      conversation.load_sources(ledger, "preparation")
    })
  let assert Ok(_) = control
  should.be_true(positive_decodes >= 802)
  let assert Ok(session) = runtime.open_session(host, "preparation", "/tmp")
  let #(prepared, decodes) =
    count_decodes(store.owner(ledger), fn() {
      runtime.prepare_history_with(
        host,
        runtime.prepared(session),
        "model",
        "",
        fn(_) { panic as "below-trigger preparation must not summarize" },
        inputs,
      )
    })
  let assert Ok([
    types.User(summary),
    types.User("latest"),
    types.Assistant("tail"),
  ]) = prepared
  should.be_true(string.contains(summary, "archived prefix"))
  // Only the two rows after the summary, which the request shows as the
  // provider reads them; the archived prefix is never decoded.
  decodes |> should.equal(0)
  let history_rows =
    row.history(
      list.index_map(inputs, fn(input, index) {
        transcript.Entry(
          input,
          None,
          None,
          None,
          Some(transcript.SourceRef("preparation", index + 1)),
          None,
          True,
        )
      }),
    )
    |> result.unwrap([])
  let #(prior, decodes) =
    count_decodes(store.owner(ledger), fn() {
      lcm.stored_prior(lcm_storage(ledger), "preparation", history_rows)
    })
  let assert Ok(_) = prior
  decodes |> should.equal(0)
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      "preparation",
      [types.User("next")],
      session_info.Idle,
      Some("provider"),
    )
  let next = list.append(inputs, [types.User("next")])
  let #(failed, decodes) =
    count_decodes(store.owner(ledger), fn() {
      runtime.compact_history_scoped(
        host,
        runtime.prepared(session),
        "model",
        "model",
        "",
        fn(_) { Error(compaction.Failed("summary unavailable")) },
        next,
      )
    })
  failed |> should.equal(Error("compaction coding-lcm: summary unavailable"))
  decodes |> should.equal(0)
  graph.last_seq(lcm_storage(ledger), "preparation")
  |> should.equal(Ok(last.source.seq))
  let #(compacted, decodes) =
    count_decodes(store.owner(ledger), fn() {
      runtime.compact_history_scoped(
        host,
        runtime.prepared(session),
        "model",
        "model",
        "",
        fn(_) { Ok(compaction.Summary("short", False, None)) },
        next,
      )
    })
  let assert Ok(_) = compacted
  decodes |> should.equal(0)
  graph.last_seq(lcm_storage(ledger), "preparation")
  |> should.equal(Ok(last.source.seq + 2))
  runtime.stop(host)
}

/// LCM's own handle on `ledger`, as its owner lcm-memory receives it.
fn lcm_storage(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "lcm-memory", graph.tables)
}
