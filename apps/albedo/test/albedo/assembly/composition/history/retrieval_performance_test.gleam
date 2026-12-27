//// Trace actual BEAM reads and decodes: E2E cannot observe discarded matches,
//// sparse keyset query counts, or how many source and node rows were decoded.

import albedo/records/storage/sessions/family as core_family
import albedo_sdk/session_info
import albedo_sqlite

import albedo/records/history/conversation
import albedo/records/storage/transcript/transcript_text
import albedo/runtime
import albedo/support/store_fixture
import albedo/support/trace_lock
import albedo_ext_agents/sessions
import albedo_lcm/graph
import albedo_model as types
import albedo_protect
import albedo_sdk/history
import albedo_sdk/search
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/tool
import albedo_sdk/transcript_codec
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import sqlight

pub type Counts {
  Counts(pages: Int, decoded: Int, sources: Int, nodes: Int, kept: Int)
}

/// `run`'s value and the BEAM calls and returned rows it caused on the
/// caller and the store `owner`, counted by call tracing.
fn measure(owner: process.Pid, run: fn() -> a) -> #(a, Counts) {
  // EUnit's inherited inparallel mode can overlap tests from this module.
  // Trace patterns are VM-wide, so measurements must not disable one
  // another's patterns while a different test is still running.
  trace_lock.exclusive(fn() { measure_locked(owner, run) })
}

fn measure_locked(owner: process.Pid, run: fn() -> a) -> #(a, Counts) {
  let processes = list.unique([process.self(), owner])
  let patterns = [
    #(atom.create("albedo_sdk@search"), atom.create("pages"), 3),
    #(atom.create("albedo_sdk@transcript_codec"), atom.create("unpack"), 2),
    #(
      atom.create("albedo_sdk@transcript_codec"),
      atom.create("sourced_entry"),
      3,
    ),
  ]
  let rows = #(atom.create("sqlight"), atom.create("query"), 4)
  list.each([rows, ..patterns], fn(pattern) {
    let #(loaded, _) = ensure_loaded(pattern.0)
    assert loaded == atom.create("module")
  })
  let started = process.new_subject()
  let tracer =
    process.spawn_unlinked(fn() {
      let requests = process.new_subject()
      process.send(started, requests)
      collect(requests, Tally(Counts(0, 0, 0, 0, 0), dict.new()), None)
    })
  let assert Ok(requests) = process.receive(started, 5000)
  list.each(patterns, fn(pattern) { trace_pattern(pattern, True, [Local]) })
  trace_pattern_spec(rows, return_trace(), [Local])
  list.each(processes, fn(pid) { trace(pid, True, [Call, Tracer(tracer)]) })
  use <- albedo_protect.finally(after: fn() {
    list.each(processes, fn(pid) { trace(pid, False, [Call]) })
    list.each([rows, ..patterns], fn(pattern) {
      trace_pattern(pattern, False, [Local])
    })
    process.kill(tracer)
  })
  let value = run()
  let reply = process.new_subject()
  process.send(requests, #(reply, processes))
  #(value, process.receive_forever(reply))
}

/// The counts so far, and for each process inside `sqlight.query` whether its
/// query reads graph nodes.
type Tally {
  Tally(counts: Counts, queries: dict.Dict(Dynamic, Bool))
}

type Traced {
  Page(kept: Int)
  Read
  Sourced
  Rows(pid: Dynamic, nodes: Bool)
  Returned(pid: Dynamic, rows: Int)
  Requested(reply: process.Subject(Counts), processes: List(process.Pid))
  Delivered(ref: Dynamic)
  Ignored
}

/// Delivery markers share the mailbox with trace events, so the counts are
/// reported once every marker arrived, while call tracing is still on.
fn collect(
  requests: process.Subject(#(process.Subject(Counts), List(process.Pid))),
  tally: Tally,
  finish: Option(#(process.Subject(Counts), List(Dynamic))),
) -> Nil {
  let events =
    process.new_selector()
    |> process.select_map(requests, fn(request) {
      Requested(request.0, request.1)
    })
    |> process.select_record(atom.create("trace"), 3, called)
    |> process.select_record(atom.create("trace"), 4, returned)
    |> process.select_record(atom.create("trace_delivered"), 2, fn(message) {
      let assert Ok(ref) = decode.run(message, decode.at([2], decode.dynamic))
      Delivered(ref)
    })
    |> process.select_other(fn(_) { Ignored })
  case process.selector_receive_forever(events), finish {
    Requested(reply, processes), _ ->
      collect(
        requests,
        tally,
        Some(#(reply, list.map(processes, trace_delivered))),
      )
    Delivered(ref), Some(#(reply, refs)) ->
      case list.filter(refs, fn(pending) { pending != ref }) {
        [] -> {
          process.send(reply, tally.counts)
          collect(requests, tally, None)
        }
        pending -> collect(requests, tally, Some(#(reply, pending)))
      }
    event, _ -> collect(requests, count(tally, event), finish)
  }
}

fn count(tally: Tally, event: Traced) -> Tally {
  let Tally(counts, queries) = tally
  case event {
    Page(kept) ->
      Tally(
        ..tally,
        counts: Counts(
          ..counts,
          pages: counts.pages + 1,
          kept: int.max(counts.kept, kept),
        ),
      )
    Read ->
      Tally(..tally, counts: Counts(..counts, decoded: counts.decoded + 1))
    Sourced ->
      Tally(..tally, counts: Counts(..counts, sources: counts.sources + 1))
    Rows(pid, nodes) ->
      Tally(..tally, queries: dict.insert(queries, pid, nodes))
    Returned(pid, rows) -> {
      let rows = case dict.get(queries, pid) {
        Ok(True) -> rows
        _ -> 0
      }
      Tally(
        Counts(..counts, nodes: counts.nodes + rows),
        dict.delete(queries, pid),
      )
    }
    _ -> tally
  }
}

/// A `{trace, Pid, call, {Module, Function, Arguments}}` event.
fn called(message: Dynamic) -> Traced {
  let call = {
    use pid <- decode.field(1, decode.dynamic)
    use module <- decode.subfield([3, 0], atom.decoder())
    use function <- decode.subfield([3, 1], atom.decoder())
    use arguments <- decode.subfield([3, 2], decode.list(decode.dynamic))
    decode.success(#(
      pid,
      atom.to_string(module),
      atom.to_string(function),
      arguments,
    ))
  }
  case decode.run(message, call) {
    Ok(#(_, "albedo_sdk@search", "pages", [_, _, accumulated])) ->
      Page(page_size(accumulated))
    Ok(#(_, "albedo_sdk@transcript_codec", "unpack", _)) -> Read
    Ok(#(_, "albedo_sdk@transcript_codec", "sourced_entry", _)) -> Sourced
    Ok(#(pid, "sqlight", "query", [sql, _, _, _])) ->
      case decode.run(sql, decode.string) {
        Ok(sql) -> {
          let sql = string.lowercase(sql)
          let reads_summary = case string.split_once(sql, " from ") {
            Ok(#(projection, _)) ->
              string.contains(projection, "summary")
              && string.contains(sql, "from lcm_compaction_node")
            Error(_) -> False
          }
          Rows(pid, reads_summary)
        }
        Error(_) -> Rows(pid, False)
      }
    _ -> Ignored
  }
}

/// How many matches a `{page, _, Matches}` accumulator holds, or 0.
fn page_size(accumulated: Dynamic) -> Int {
  let page = {
    use tag <- decode.field(0, atom.decoder())
    use matches <- decode.field(2, decode.list(decode.dynamic))
    decode.success(#(atom.to_string(tag), list.length(matches)))
  }
  case is_tuple(accumulated) && tuple_size(accumulated) == 3 {
    True ->
      case decode.run(accumulated, page) {
        Ok(#("page", size)) -> size
        _ -> 0
      }
    False -> 0
  }
}

/// A `{trace, Pid, return_from, {sqlight, query, 4}, Result}`
/// event: the rows an `{ok, Rows}` result holds.
fn returned(message: Dynamic) -> Traced {
  let return = {
    use pid <- decode.field(1, decode.dynamic)
    use kind <- decode.field(2, atom.decoder())
    use function <- decode.field(3, decode.dynamic)
    use result <- decode.field(4, decode.dynamic)
    decode.success(#(pid, atom.to_string(kind), function, result))
  }
  let rows = #(atom.create("sqlight"), atom.create("query"), 4)
  case decode.run(message, return) {
    Ok(#(pid, "return_from", function, result)) ->
      case function == tuple_dynamic(rows) {
        True ->
          Returned(
            pid,
            decode.run(result, {
              use tag <- decode.field(0, atom.decoder())
              use values <- decode.field(1, decode.list(decode.dynamic))
              decode.success(#(atom.to_string(tag), list.length(values)))
            })
              |> result.map(fn(found) {
                case found {
                  #("ok", length) -> length
                  _ -> 0
                }
              })
              |> result.unwrap(0),
          )
        False -> Ignored
      }
    _ -> Ignored
  }
}

/// `[{'_', [], [{return_trace}]}]`: trace calls and their returns.
fn return_trace() -> Dynamic {
  let any = atom.to_dynamic(atom.create("_"))
  let action = dynamic.array([atom.to_dynamic(atom.create("return_trace"))])
  dynamic.list([
    dynamic.array([any, dynamic.list([]), dynamic.list([action])]),
  ])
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

@external(erlang, "erlang", "trace_pattern")
fn trace_pattern_spec(
  function: #(atom.Atom, atom.Atom, Int),
  match_spec: Dynamic,
  flags: List(PatternFlag),
) -> Int

@external(erlang, "erlang", "trace")
fn trace(pid: process.Pid, enable: Bool, flags: List(TraceFlag)) -> Int

@external(erlang, "erlang", "trace_delivered")
fn trace_delivered(pid: process.Pid) -> Dynamic

@external(erlang, "erlang", "is_tuple")
fn is_tuple(term: Dynamic) -> Bool

@external(erlang, "erlang", "tuple_size")
fn tuple_size(term: Dynamic) -> Int

@external(erlang, "gleam_stdlib", "identity")
fn tuple_dynamic(tuple: #(atom.Atom, atom.Atom, Int)) -> Dynamic

@external(erlang, "code", "ensure_loaded")
fn ensure_loaded(module: atom.Atom) -> #(atom.Atom, atom.Atom)

fn fixture() -> #(runtime.Runtime, store.Store) {
  // No extensions: this module measures store, search, graph and tool reads
  // directly, so the default install would put 43 extensions' initialisers
  // and schema migrations inside runtime.start's 10s start ack for tables
  // none of the queries touch. The schemas the queries need are created
  // below.
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = graph.initialise(lcm_storage(ledger))
  let assert Ok(_) = core_family.initialise(ledger)
  let assert Ok(_) = transcript_text.install(ledger)
  let _ =
    list.each(["wanted", "other"], fn(session) {
      let assert Ok(_) =
        conversation.create(
          ledger,
          session_info.Info(
            session,
            "fixture",
            "/tmp",
            "fixture",
            "fixture",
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
    })
  #(host, ledger)
}

fn insert(ledger: store.Store, session: String, seq: Int, text: String) -> Nil {
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO transcript(seq,session,payload,row_class) VALUES(?,?,?,'user')",
      [
        sqlight.int(seq),
        sqlight.text(session),
        sqlight.blob(transcript_codec.pack(types.User(text))),
      ],
    )
  Nil
}

pub fn sparse_scoped_search_advances_by_rows_not_global_sequence_gaps_test() -> Nil {
  let #(host, ledger) = fixture()
  insert(ledger, "other", 1, "needle")
  insert(ledger, "wanted", 200_000, "needle older")
  insert(ledger, "other", 400_000, "needle")
  insert(ledger, "wanted", 600_000, "needle newer")
  let #(result, counts) =
    measure(store.owner(ledger), fn() {
      search.page(storage.host(ledger), "wanted", "needle", 0, 700_000, 0, 20)
    })
  let assert Ok(page) = result
  page.count |> should.equal(2)
  list.map(page.matches, fn(match) { match.seq })
  |> should.equal([200_000, 600_000])
  should.be_true(counts.pages <= 4)
  counts.decoded |> should.equal(2)
  let #(result, counts) =
    measure(store.owner(ledger), fn() {
      search.newest(storage.host(ledger), "wanted", "needle", 1)
    })
  let assert Ok([newest]) = result
  newest.seq |> should.equal(600_000)
  counts.pages |> should.equal(1)
  counts.decoded |> should.equal(1)
  runtime.stop(host)
}

pub fn exact_search_count_keeps_only_requested_twenty_matches_test() -> Nil {
  let #(host, ledger) = fixture()
  let _ =
    list.each(
      list.index_map(list.repeat(Nil, 2200), fn(_, index) { index + 1 }),
      fn(seq) { insert(ledger, "wanted", seq, "needle") },
    )
  let #(result, counts) =
    measure(store.owner(ledger), fn() {
      search.page(storage.host(ledger), "wanted", "needle", 0, 3000, 30, 20)
    })
  let assert Ok(page) = result
  page.count |> should.equal(2200)
  list.length(page.matches) |> should.equal(20)
  counts.decoded |> should.equal(2200)
  should.be_true(counts.pages * 20 < 2200)
  counts.kept |> should.equal(20)
  runtime.stop(host)
}

pub fn node_listing_decodes_only_page_and_source_read_stops_after_page_test() -> Nil {
  let #(host, ledger) = fixture()
  let _ =
    list.each(
      list.index_map(list.repeat(Nil, 300), fn(_, index) { index + 1 }),
      fn(seq) { insert(ledger, "wanted", seq, "body") },
    )
  let assert Ok(_) =
    graph.save_leaves(
      lcm_storage(ledger),
      "wanted",
      list.map(
        list.index_map(list.repeat(Nil, 45), fn(_, index) { index + 1 }),
        fn(seq) { graph.Leaf(seq, seq, "summary", False, None) },
      ),
    )
  // Positive control: the tracer observes the old full node-read operation.
  let #(all, control) =
    measure(store.owner(ledger), fn() {
      store.query(ledger, fn(db) {
        albedo_sqlite.rows(
          "SELECT id,depth,first_seq,last_seq,summary FROM lcm_compaction_node WHERE session=? ORDER BY id",
          on: db,
          with: [sqlight.text("wanted")],
          expecting: decode.field(0, decode.int, decode.success),
        )
      })
    })
  let assert Ok(all) = all
  list.length(all) |> should.equal(45)
  control.nodes |> should.equal(45)
  let #(page, counts) =
    measure(store.owner(ledger), fn() {
      graph.list_page(lcm_storage(ledger), "wanted", 7, 5)
    })
  let assert Ok(page) = page
  page.total |> should.equal(45)
  counts.nodes |> should.equal(7)
  let assert Ok(snapshot) = history.snapshot(storage.host(ledger), "wanted")
  let #(page, counts) =
    measure(store.owner(ledger), fn() {
      tool.source_page(storage.host(ledger), snapshot, 200, 300, "row", 0, 1)
    })
  let assert Ok(#("[", 1, True)) = page
  should.be_true(counts.sources <= 101)
  let #(page, counts) =
    measure(store.owner(ledger), fn() {
      tool.source_page(storage.host(ledger), snapshot, 1, 300, "row", 0, 1)
    })
  let assert Ok(#("[", 1, True)) = page
  should.be_true(counts.sources > 0 && counts.sources < 300)
  runtime.stop(host)
}

pub fn session_search_stops_once_the_page_is_full_test() -> Nil {
  let #(host, ledger) = fixture()
  let _ =
    list.each([#("wanted", 2), #("other", 1)], fn(pair) {
      let assert Ok(_) =
        store_fixture.write(
          ledger,
          "UPDATE sessions SET activity_seq=? WHERE id=?",
          [
            sqlight.int(pair.1),
            sqlight.text(pair.0),
          ],
        )
    })
  let _ =
    list.each(
      list.index_map(list.repeat(Nil, 2200), fn(_, index) { index + 1 }),
      fn(seq) {
        insert(ledger, "other", seq, "needle")
        insert(ledger, "wanted", seq + 2200, "needle")
      },
    )
  let found = fn(offset) {
    measure(store.owner(ledger), fn() {
      sessions.find(
        storage.host(ledger),
        "caller",
        "NEEDLE",
        "",
        False,
        False,
        offset,
        1,
      )
    })
  }
  let #(result, counts) = found(0)
  let assert Ok([sessions.Found(info, hits)]) = result
  info.id |> should.equal("wanted")
  list.map(hits, fn(hit) { hit.seq }) |> should.equal([4400, 4399, 4398])
  counts.pages |> should.equal(1)
  counts.decoded |> should.equal(3)
  let #(result, counts) = found(1)
  let assert Ok([sessions.Found(info, hits)]) = result
  info.id |> should.equal("other")
  list.map(hits, fn(hit) { hit.seq }) |> should.equal([2200, 2199, 2198])
  counts.pages |> should.equal(2)
  counts.decoded |> should.equal(6)
  runtime.stop(host)
}

pub fn an_indexed_search_reads_only_sessions_that_may_match_test() -> Nil {
  let #(host, ledger) = fixture()
  let _ =
    list.each(
      list.index_map(list.repeat(Nil, 2200), fn(_, index) { index + 1 }),
      fn(seq) { insert(ledger, "wanted", seq, "chatter") },
    )
  insert(ledger, "other", 2201, "pushed to git.klbr.net")
  let found = fn() {
    measure(store.owner(ledger), fn() {
      sessions.find(
        storage.host(ledger),
        "caller",
        "git.klbr.net",
        "",
        False,
        False,
        0,
        5,
      )
    })
  }
  // Unindexed rows are read as before: both sessions, the busy one in two
  // pages.
  let #(result, counts) = found()
  let assert Ok([sessions.Found(info, [hit])]) = result
  #(info.id, hit.seq) |> should.equal(#("other", 2201))
  counts.pages |> should.equal(3)
  transcript_text.drain(ledger, fn() { True })
  let #(result, counts) = found()
  let assert Ok([sessions.Found(info, [hit])]) = result
  #(info.id, hit.seq) |> should.equal(#("other", 2201))
  counts.pages |> should.equal(1)
  counts.decoded |> should.equal(1)
  runtime.stop(host)
}

/// LCM's own handle on `ledger`, as its owner lcm-memory receives it.
fn lcm_storage(ledger: store.Store) -> storage.Storage {
  storage.new(ledger, "lcm-memory", graph.tables)
}
