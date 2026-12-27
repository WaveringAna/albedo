//// A message arriving while a fold's summarizer streams waits for the fold,
//// then reaches the turn's own request; cancelling the turn still stops it.

import albedo/records/storage/inbox as session_inbox
import albedo/runtime
import albedo/session
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_process/atomic
import albedo_property
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/input
import albedo_sdk/letter as mail_value
import albedo_sdk/store
import gleam/erlang/process
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string

fn folding() -> extension.Extension {
  let folded = atomic.new(1)
  let strategy =
    compaction.Strategy(
      "folding",
      fn(_, history) {
        Ok(compaction.View(history, None, atomic.get(folded, 1) == 0, 0))
      },
      fn(context, history) {
        case atomic.get(folded, 1) == 1 {
          True -> Ok(False)
          False ->
            case
              context.summarize(compaction.SummaryRequest(
                context.model,
                None,
                history,
                1000,
                "Write a summary.",
                context.current,
                compaction.HistorySummary,
              ))
            {
              Ok(_) -> {
                atomic.put(folded, 1, 1)
                Ok(True)
              }
              Error(error) -> Error(error.reason)
            }
        }
      },
      False,
      compaction.no_horizon,
    )
  extension.Extension(
    "folding",
    "a compaction strategy for the fold restart test",
    [],
    [
      extension.CompactionPlugin(strategy),
      extension.hook_plugin(fn(_, _) { hook.proceed }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn late_event(harness: h.Harness) -> Nil {
  let inbox = session_inbox.extension_inbox()
  let key = "late-event-" <> h.uuid_v7()
  let group = "late-group"
  let event =
    input.Input(
      harness.id,
      input.Outside("discord"),
      mail_value.Event,
      "late message",
      "late message",
      mail_value.Steer,
      input.Filed(key, group),
    )
  let ledger = runtime.ledger(harness.host)
  let assert Ok(True) =
    store.writing(ledger, fn(conn) {
      case inbox.post_in(conn, event) {
        Ok(True) ->
          inbox.defer_events_in(conn, harness.id, group, input.Debounce(1000))
          |> result.replace(True)
        _ -> Error("event not posted")
      }
    })
  Nil
}

pub fn a_message_during_a_fold_is_sent_after_the_fold_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let reached = process.new_subject()
  let harness =
    h.start(
      [
        h.Reply([], h.Waits(reached, h.text_turn("SUMMARY"))),
        h.text("ANSWER"),
      ],
      [folding()],
    )
  let _ = h.say(harness, "first")
  let assert Ok(release) = process.receive(reached, 20_000)
  late_event(harness)
  // The writer sends InboxChanged after replying. Wait for that send and
  // the actor's next read before releasing the summarizer.
  store.query(runtime.ledger(harness.host), fn(_) { Nil })
  let _ = h.session_summary(harness)
  process.send(release, Nil)
  h.idle(harness, 20_000)
  let requests = h.requests(harness)
  assert list.any(requests, fn(request: types.Request) {
    list.any(request.input, fn(input) {
      case input {
        types.User(text) -> string.contains(text, "late message")
        _ -> False
      }
    })
  })
  assert list.any(h.transcript(harness), fn(entry) {
    string.contains(h.describe(entry), "ANSWER")
  })
  h.stop(harness)
}

pub fn a_cancel_during_a_fold_still_stops_it_test_() -> albedo_property.Timed {
  use <- albedo_property.within(30)
  let reached = process.new_subject()
  let harness =
    h.start(
      [
        h.Reply([], h.Waits(reached, h.text_turn("SUMMARY"))),
        h.text("ANSWER"),
      ],
      [folding()],
    )
  let input = h.say(harness, "first")
  let assert Ok(_release) = process.receive(reached, 20_000)
  let assert Ok(session.InterruptRequested) =
    session.cancel_input(harness.session, input, None)
  h.idle(harness, 20_000)
  assert !list.any(h.transcript(harness), fn(entry) {
    string.contains(h.describe(entry), "ANSWER")
  })
  h.stop(harness)
}
