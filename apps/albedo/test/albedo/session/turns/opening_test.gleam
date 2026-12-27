//// A turn under a strategy with a horizon reads only the rows from its cut
//// once the session holds the prefix before it (`session_history.opening`),
//// and after a fold moves the cut to a later user row it reads from the
//// earlier cut on and extends the held prefix to the new one. Defects: the
//// tail read from the wrong row, the tail projected unlike the whole history
//// (another provider's replies merged across the cut, rows without a
//// provider, a result whose call is before the cut), a prefix held when its
//// tail does not read the same alone, an extended prefix unlike the one a
//// whole read holds, and the whole history read back wrong. Transcripts with
//// repeated, interleaved and cross-provider rows are committed to a store
//// and read every way at every user row.

import albedo/agent/context/preparation
import albedo/agent/model_loop/history_prefix
import albedo/records/history/conversation
import albedo/records/history/profile_names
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
  let users = user_rows(ledger, upper)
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
          // A fold moves the cut to a later user row.
          case held.prefix {
            None -> Nil
            Some(prefix) ->
              check_extended(
                ledger,
                upper,
                "p",
                types.ChatCompletions,
                prefix,
                cut,
                pick,
              )
          }
        }
      }
    }
  }
}

/// The prefix held at `cut`, opened at a user row after it, is the prefix a
/// whole read holds there, and its window stands for the same history.
fn check_extended(
  ledger: store.Store,
  upper: Int,
  provider: String,
  protocol: types.Protocol,
  prefix: history_prefix.Prefix,
  cut: Int,
  pick: Int,
) -> Nil {
  let later =
    user_rows(ledger, upper)
    |> list.filter(fn(seq) { seq > cut })
  case list.drop(later, pick % int.max(list.length(later), 1)) {
    [] -> Nil
    [later, ..] -> {
      let assert Ok(extended) =
        session_history.opening(
          ledger,
          "s",
          provider,
          protocol,
          upper,
          Some(later),
          Some(prefix),
        )
      let assert Ok(fresh) =
        session_history.opening(
          ledger,
          "s",
          provider,
          protocol,
          upper,
          Some(later),
          None,
        )
      case extended.prefix, fresh.prefix {
        Some(extended), Some(fresh) -> {
          assert extended == fresh
        }
        _, _ -> Nil
      }
      let assert Ok(whole) =
        session_history.opening(
          ledger,
          "s",
          provider,
          protocol,
          upper,
          None,
          None,
        )
      check_opening(extended, whole)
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

/// The seqs of the user rows through `upper`.
fn user_rows(ledger: store.Store, upper: Int) -> List(Int) {
  let assert Ok(rows) = conversation.load_entries_through(ledger, "s", upper)
  list.filter_map(rows, fn(row) {
    case row.input, row.source {
      types.User(_), Some(transcript.SourceRef(_, seq)) -> Ok(seq)
      _, _ -> Error(Nil)
    }
  })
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

/// The opening at `later`, the newest user row, with `prefix` held at an
/// earlier cut: the prefix a whole read holds there, over the same history.
fn check_whole(
  ledger: store.Store,
  upper: Int,
  later: Int,
  prefix: history_prefix.Prefix,
  provider: String,
  protocol: types.Protocol,
) -> session_history.Opening {
  let assert Ok(opened) =
    session_history.opening(
      ledger,
      "s",
      provider,
      protocol,
      upper,
      Some(later),
      Some(prefix),
    )
  let assert Ok(fresh) =
    session_history.opening(
      ledger,
      "s",
      provider,
      protocol,
      upper,
      Some(later),
      None,
    )
  let assert Ok(whole) =
    session_history.opening(ledger, "s", provider, protocol, upper, None, None)
  assert opened.prefix == fresh.prefix
  check_opening(opened, whole)
  opened
}

/// The newest user row through `upper`.
fn newest_user(ledger: store.Store, upper: Int) -> Int {
  let assert Ok(seq) = list.last(user_rows(ledger, upper))
  seq
}

/// The turn after a fold adds only the rows between the two cuts. A row
/// deleted behind the rewrite log's back is still counted, where a whole read
/// would miss it.
pub fn a_later_cut_reads_no_row_before_the_earlier_one_test() -> Nil {
  let ledger = store()
  let #(cut, _, prefix) =
    held(ledger, [types.User("first"), types.Assistant("a")], [
      types.User("task"),
      types.Assistant("done"),
    ])
  let upper = append(ledger, [types.User("next")])
  let assert Ok(_) =
    store_fixture.write(ledger, "DELETE FROM transcript WHERE seq=?", [
      sqlight.int(cut - 2),
    ])
  let assert Ok(_) =
    store_fixture.write(ledger, "DELETE FROM transcript_rewrites", [])
  let assert Some(window) =
    reopen(ledger, upper, newest_user(ledger, upper), prefix).window
  assert history_prefix.count(window) == 4
}

/// Another profile reads the rows before the earlier cut differently, so
/// they are read again under it.
pub fn another_profile_at_a_later_cut_reads_everything_test() -> Nil {
  let ledger = store()
  let #(_, _, prefix) =
    held(ledger, [types.User("old"), call("c1")], [
      types.User("task"),
      types.Assistant("done"),
    ])
  let upper = append(ledger, [types.User("next")])
  let opened =
    check_whole(
      ledger,
      upper,
      newest_user(ledger, upper),
      prefix,
      "q",
      types.ChatCompletions,
    )
  assert opened.prefix != Some(prefix)
}

/// Another protocol reads the rows before the earlier cut differently, so
/// they are read again under it.
pub fn another_protocol_at_a_later_cut_reads_everything_test() -> Nil {
  let ledger = store()
  let #(_, _, prefix) =
    held(ledger, [types.User("old"), call("c1")], [
      types.User("task"),
      types.Assistant("done"),
    ])
  let upper = append(ledger, [types.User("next")])
  let opened =
    check_whole(
      ledger,
      upper,
      newest_user(ledger, upper),
      prefix,
      "p",
      types.Responses,
    )
  assert opened.prefix != Some(prefix)
}

/// `q` taking the name `p` retires the rows tagged `p` and hands it the rows
/// tagged `q`, so the rows before the earlier cut read differently.
pub fn a_rename_at_a_later_cut_reads_everything_test() -> Nil {
  let ledger = store()
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      "s",
      [call("c1"), call("c2")],
      session_info.Idle,
      Some("q"),
    )
  let cut = append(ledger, [types.User("old")]) + 1
  let upper = append(ledger, [types.User("task"), types.Assistant("done")])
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
  let assert Ok(_) = profile_names.rename_provider(ledger, "q", "p")
  let upper = append(ledger, [types.User("next")])
  let opened =
    check_whole(
      ledger,
      upper,
      newest_user(ledger, upper),
      prefix,
      "p",
      types.ChatCompletions,
    )
  assert opened.prefix != Some(prefix)
}

/// Rows traded before the earlier cut since the prefix was held: their
/// newest is another one now, so everything is read again.
pub fn rows_moved_before_the_earlier_cut_read_everything_test() -> Nil {
  let ledger = store()
  let #(cut, _, prefix) =
    held(ledger, [types.User("aa"), types.Assistant("bb")], [
      types.User("task"),
      types.Assistant("done"),
    ])
  let upper = append(ledger, [types.User("next")])
  let assert Ok(_) =
    conversation.move_rows(ledger, "s", [
      #(cut - 2, cut - 1),
      #(cut - 1, cut - 2),
    ])
  let opened =
    check_whole(
      ledger,
      upper,
      newest_user(ledger, upper),
      prefix,
      "p",
      types.ChatCompletions,
    )
  assert opened.prefix != Some(prefix)
}

/// An image fit stored from the earlier cut on swaps the images of every
/// row before it, the held prefix's newest too.
pub fn an_image_fit_after_the_earlier_cut_reads_everything_test() -> Nil {
  let ledger = store()
  let #(_, _, prefix) =
    held(ledger, [types.User("first")], [
      types.User("task"),
      types.Assistant("done"),
    ])
  let upper = append(ledger, [types.User("next")])
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "UPDATE transcript SET row_class='image_fit' WHERE seq=?",
      [sqlight.int(upper)],
    )
  let opened =
    check_whole(
      ledger,
      upper,
      newest_user(ledger, upper),
      prefix,
      "p",
      types.ChatCompletions,
    )
  assert opened.window == None
}

/// A result after the later cut answers a call before the earlier one, where
/// the whole history settles it.
pub fn a_result_answering_a_call_before_the_earlier_cut_test() -> Nil {
  let ledger = store()
  let #(_, _, prefix) =
    held(ledger, [types.User("first"), call("c1")], [
      types.User("task"),
      types.Assistant("done"),
    ])
  let upper =
    append(ledger, [types.User("next"), types.ToolOutput("c1", "late", [])])
  let opened =
    check_whole(
      ledger,
      upper,
      newest_user(ledger, upper),
      prefix,
      "p",
      types.ChatCompletions,
    )
  assert opened.prefix != Some(prefix)
}

/// A cut before the held prefix's own, as a rewind leaves it, reads
/// everything.
pub fn a_cut_before_the_held_one_reads_everything_test() -> Nil {
  let ledger = store()
  let #(cut, upper, prefix) =
    held(ledger, [types.User("first"), types.User("second")], [
      types.User("task"),
      types.Assistant("done"),
    ])
  let opened =
    check_whole(ledger, upper, cut - 1, prefix, "p", types.ChatCompletions)
  assert opened.prefix != Some(prefix)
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
