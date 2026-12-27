//// A turn under a strategy with a horizon reads only the rows from its cut
//// once the session holds the prefix before it (`session_history.opening`).
//// Defects: the tail read from the wrong row, the tail projected unlike the
//// whole history (another provider's replies merged across the cut, rows
//// without a provider, a result whose call is before the cut), a prefix held
//// when its tail does not read the same alone, and the whole history read
//// back wrong. Transcripts with repeated, interleaved and cross-provider rows
//// are committed to a store and read every way at every user row.

import albedo/agent/context/preparation
import albedo/agent/model_loop/history_prefix
import albedo/records/history/conversation
import albedo/runtime/services/core_store
import albedo/session/history/session_history
import albedo/support/store_fixture
import albedo_model as types
import albedo_property
import albedo_sdk/history
import albedo_sdk/projection
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import qcheck.{type Generator}
import sqlight

/// One commit: its inputs and the provider tag they are written under.
type Batch {
  Batch(inputs: List(types.Input), provider: Option(String))
}

fn call(id: String) -> types.Input {
  let assert Ok(value) =
    json.parse(
      json.to_string(
        json.object([
          #("role", json.string("assistant")),
          #("content", json.string("calling")),
          #(
            "tool_calls",
            json.preprocessed_array([
              json.object([
                #("id", json.string(id)),
                #("type", json.string("function")),
                #(
                  "function",
                  json.object([
                    #("name", json.string("python")),
                    #("arguments", json.string("{}")),
                  ]),
                ),
              ]),
            ]),
          ),
        ]),
      ),
      decode.dynamic,
    )
  types.Replay(types.replay_item(types.ChatCompletions, value))
}

fn input() -> Generator(types.Input) {
  let id = fn(top) {
    qcheck.bounded_int(0, top) |> qcheck.map(fn(n) { "c" <> int.to_string(n) })
  }
  let text = qcheck.bounded_int(0, 4) |> qcheck.map(int.to_string)
  qcheck.from_generators(qcheck.map(text, types.User), [
    qcheck.map(text, types.Assistant),
    qcheck.map(id(5), call),
    qcheck.map2(id(9), text, fn(id, text) { types.ToolOutput(id, text, []) }),
  ])
}

fn batch() -> Generator(Batch) {
  qcheck.map2(
    qcheck.generic_list(input(), qcheck.bounded_int(1, 3)),
    qcheck.from_generators(qcheck.return(Some("p")), [
      qcheck.return(Some("q")),
      qcheck.return(None),
    ]),
    Batch,
  )
}

fn info() -> conversation.Info {
  session_info.Info(
    "s",
    "new session",
    "/tmp",
    "p",
    "model",
    types.ChatCompletions,
    session_info.Idle,
    None,
    None,
    None,
    False,
    None,
    None,
    None,
  )
}

pub fn a_held_prefix_reads_what_the_whole_history_does_model_test() -> Nil {
  use #(before, after, pick) <- albedo_property.run(
    300,
    qcheck.tuple3(
      qcheck.generic_list(batch(), qcheck.bounded_int(2, 8)),
      qcheck.generic_list(batch(), qcheck.bounded_int(0, 4)),
      qcheck.bounded_int(0, 20),
    ),
  )
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, info())
  // The store refuses a call answered twice; such a transcript is skipped.
  let commit = fn(batches) {
    use _ <- result.try(
      list.try_each(batches, fn(batch: Batch) {
        conversation.commit_from(
          ledger,
          "s",
          batch.inputs,
          session_info.Idle,
          batch.provider,
        )
      }),
    )
    conversation.committed_snapshot(ledger, "s")
    |> result.map(fn(snapshot) { snapshot.upper })
  }
  let open = fn(provider, upper, cut, held) {
    session_history.opening(
      ledger,
      "s",
      provider,
      types.ChatCompletions,
      upper,
      cut,
      held,
    )
  }
  use upper <- skip_refused(commit(before))
  let assert Ok(rows) = conversation.load_entries_through(ledger, "s", upper)
  let users =
    list.filter_map(rows, fn(row) {
      case row.input, row.source {
        types.User(_), Some(transcript.SourceRef(_, seq)) -> Ok(seq)
        _, _ -> Error(Nil)
      }
    })
  case list.drop(users, pick % int.max(list.length(users), 1)) {
    [] -> Nil
    [cut, ..] -> {
      let assert Ok(whole) = open("p", upper, None, None)
      let assert Ok(first) = open("p", upper, Some(cut), None)
      check_opening(first, whole)
      case first.prefix {
        None -> Nil
        Some(prefix) -> {
          // The turns after it add rows; the prefix still stands.
          use upper <- skip_refused(commit(after))
          // Read first: a whole read settles late results in the store.
          let assert Ok(held) = open("p", upper, Some(cut), Some(prefix))
          let assert Ok(whole) = open("p", upper, None, None)
          check_opening(held, whole)
          // Another profile reads the rows differently: not under this prefix.
          let assert Ok(other) = open("q", upper, Some(cut), Some(prefix))
          let assert Ok(whole_other) = open("q", upper, None, None)
          check_opening(other, whole_other)
        }
      }
    }
  }
}

/// An opening on a window stands for the `whole` history, and holds the
/// prefix the window is on.
fn check_opening(
  opened: session_history.Opening,
  whole: session_history.Opening,
) -> Nil {
  case opened.window, opened.prefix {
    None, None -> {
      assert opened.entries == whole.entries
    }
    Some(window), Some(_) -> {
      assert history_prefix.whole(window, opened.entries) == Ok(whole.entries)
      assert opened.entries
        == list.take(whole.entries, list.length(opened.entries))
      assert list.length(opened.entries) + history_prefix.omitted(window)
        == list.length(whole.entries)
    }
    _, _ -> panic as "a window and its prefix come together"
  }
}

fn skip_refused(committed: Result(Int, String), next: fn(Int) -> Nil) -> Nil {
  case committed {
    Ok(upper) -> next(upper)
    Error(_) -> Nil
  }
}

fn store() -> store.Store {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, info())
  ledger
}

/// The newest seq after committing `inputs`, each its own row.
fn append(ledger: store.Store, inputs: List(types.Input)) -> Int {
  let assert Ok(_) =
    conversation.commit_from(ledger, "s", inputs, session_info.Idle, Some("p"))
  let assert Ok(snapshot) = conversation.committed_snapshot(ledger, "s")
  snapshot.upper
}

/// A prefix held over `before` with the cut at the first row of `after`.
fn held(
  ledger: store.Store,
  before: List(types.Input),
  after: List(types.Input),
) -> #(Int, Int, history_prefix.Prefix) {
  let cut = append(ledger, before) + 1
  let upper = append(ledger, after)
  let assert Ok(session_history.Opening(prefix: Some(prefix), ..)) =
    session_history.opening(
      ledger,
      "s",
      "p",
      types.ChatCompletions,
      upper,
      Some(cut),
      None,
    )
  #(cut, upper, prefix)
}

fn reopen(
  ledger: store.Store,
  upper: Int,
  cut: Int,
  prefix: history_prefix.Prefix,
) -> session_history.Opening {
  let assert Ok(opened) =
    session_history.opening(
      ledger,
      "s",
      "p",
      types.ChatCompletions,
      upper,
      Some(cut),
      Some(prefix),
    )
  opened
}

type TailPart {
  Upload
  Tool(images: Int)
  Reply
}

pub fn a_fold_reads_the_same_tool_image_as_the_turn_test() -> Nil {
  check_tail([Tool(1)])
}

/// A verbatim suffix must stay on the fast path. A repeated reply before
/// the first image makes a broken suffix look like a prefix match.
pub fn a_verbatim_fold_tail_never_needs_a_whole_read_model_test() -> Nil {
  use parts <- albedo_property.run(
    32,
    albedo_property.sequence(
      [
        #(1, qcheck.return(Upload)),
        #(2, qcheck.map(qcheck.bounded_int(0, 2), Tool)),
        #(1, qcheck.return(Reply)),
      ],
      1,
      8,
    ),
  )
  check_tail(parts)
}

fn check_tail(parts: List(TailPart)) -> Nil {
  let ledger = store()
  let assert Ok(image) = types.image("image/png", "aGVsbG8=", 1, 1, 5)
  let added =
    parts
    |> list.index_map(fn(part, index) {
      let id = "cell" <> int.to_string(index)
      case part {
        Upload -> [types.UserImage("look", [image])]
        Tool(n) -> [
          call(id),
          types.ToolOutput(id, "result", list.repeat(image, n)),
        ]
        Reply -> [types.Assistant("again")]
      }
    })
    |> list.flatten
  let #(cut, upper, prefix) =
    held(ledger, [types.User("old"), types.Assistant("again")], [
      types.User("task"),
      types.Assistant("again"),
      ..added
    ])
  let opened = reopen(ledger, upper, cut, prefix)
  let strategy =
    storage.new(ledger, "strategy", [])
    |> storage.declare([])
    |> storage.bind("s")
  let assert Ok(snapshot) = history.snapshot(strategy, "s")
  let assert Ok(tail) =
    history.fold_sources(strategy, snapshot, cut, upper, [], fn(acc, row) {
      transcript.Continue([row.entry, ..acc])
    })
  let assert Ok(inputs) =
    projection.for_model(
      tail,
      "p",
      types.ChatCompletions,
      preparation.replay_repair,
    )
  assert inputs
    == list.map(list.take(opened.entries, list.length(tail)), fn(entry) {
      entry.input
    })
  let assert Ok(_) = store.close(ledger)
  Nil
}

/// The turn that reads the whole transcript must not carry it through every
/// step: it goes on without the rows before the cut, as the turns after it do.
pub fn a_turn_that_reads_everything_goes_on_with_the_window_test() -> Nil {
  let ledger = store()
  let cut = append(ledger, [types.User("old"), types.Assistant("a")]) + 1
  let upper = append(ledger, [types.User("task"), types.Assistant("b")])
  let assert Ok(first) =
    session_history.opening(
      ledger,
      "s",
      "p",
      types.ChatCompletions,
      upper,
      Some(cut),
      None,
    )
  assert first.window != None
  let assert Some(prefix) = first.prefix
  assert reopen(ledger, upper, cut, prefix).entries == first.entries
}

/// Rows that trade places keep every count and length; the prefix does not
/// stand for them any more.
pub fn rows_moved_before_the_cut_retire_the_prefix_test() -> Nil {
  let ledger = store()
  let #(cut, upper, prefix) =
    held(ledger, [types.User("aa"), types.User("bb")], [
      types.User("task"),
      types.Assistant("done"),
    ])
  let assert Ok(_) =
    conversation.move_rows(ledger, "s", [
      #(cut - 2, cut - 1),
      #(cut - 1, cut - 2),
    ])
  let opened = reopen(ledger, upper, cut, prefix)
  let assert Ok(whole) =
    session_history.opening(
      ledger,
      "s",
      "p",
      types.ChatCompletions,
      upper,
      None,
      None,
    )
  assert opened.prefix != Some(prefix)
  check_opening(opened, whole)
}

/// An image fit swaps the images of every row before it, the prefix's too.
pub fn an_image_fit_after_the_cut_retires_the_prefix_test() -> Nil {
  let ledger = store()
  let #(cut, upper, prefix) =
    held(ledger, [types.User("first")], [
      types.User("task"),
      types.Assistant("done"),
    ])
  assert reopen(ledger, upper, cut, prefix).window != None
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "UPDATE transcript SET row_class='image_fit' WHERE seq=?",
      [sqlight.int(upper)],
    )
  assert reopen(ledger, upper, cut, prefix).window == None
}

/// A result read before any call of its id in the tail answers a call before
/// the cut, where the whole history settles it.
pub fn a_result_ahead_of_its_call_retires_the_tail_test() -> Nil {
  let ledger = store()
  let #(cut, _, prefix) =
    held(ledger, [types.User("first"), call("c1")], [
      types.User("task"),
      types.Assistant("done"),
    ])
  let upper = append(ledger, [types.ToolOutput("c1", "late", []), call("c1")])
  let opened = reopen(ledger, upper, cut, prefix)
  let assert Ok(whole) =
    session_history.opening(
      ledger,
      "s",
      "p",
      types.ChatCompletions,
      upper,
      None,
      None,
    )
  assert opened.window == None
  assert opened.entries == whole.entries
}
