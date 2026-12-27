//// The last turn call, rebuilt after a restart (`session_last_call`).
////
//// sent, so a ping reads the prefix the provider cached, and a session
//// whose model changed since gets no call at all.
//// (See extensions/warm/README.md.)
////
//// Defects: a rebuild that drops or reorders a tool round, carries a row
//// written after the call, or differs in any field the provider keys its
//// cache on, or that the session reported, without the output limit it
//// went with; a call restored for another model. Generated turn histories
//// (plain answers, python rounds, calls to a tool the model was not
//// offered) run on the in-process harness; its actor is restarted as a
//// daemon restart starts it, asked to rewarm as a restart asks a session
//// that waits on work, and an observing extension reports what it hears.
//// The end-to-end warm suite keeps one restart through a real kernel.

import albedo/records/history/conversation
import albedo/records/storage/sessions/session_configuration as config
import albedo/runtime
import albedo/session
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_model/size
import albedo_property
import albedo_sdk/extension
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}

type Round {
  Plain
  Python
  Unoffered
}

fn round() -> Generator(Round) {
  qcheck.from_generators(qcheck.return(Plain), [
    qcheck.return(Python),
    qcheck.return(Unoffered),
  ])
}

/// An extension that forwards the calls a restart restores, and the turn
/// calls the session reports as sent.
fn listener(
  restored: Subject(#(extension.SentCall, Int)),
  sent: Subject(extension.SentCall),
) -> extension.Extension {
  extension.Extension(
    "restore-listener",
    "reports restored calls to the test",
    [],
    [
      extension.ManagedPlugin(fn(_) {
        Ok(
          extension.Managed(..extension.empty(), observe: fn(_, event) {
            case event {
              extension.Restored(call, pings) ->
                process.send(restored, #(call, pings))
              extension.CallSent(call) -> process.send(sent, call)
              _ -> Nil
            }
          }),
        )
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

pub fn a_restart_restores_the_request_the_last_turn_sent_test_() -> albedo_property.Timed {
  use <- albedo_property.within(240)
  use rounds <- albedo_property.run(
    6,
    qcheck.generic_list(round(), qcheck.bounded_int(1, 4)),
  )
  let restored = process.new_subject()
  let reported = process.new_subject()
  let harness = h.start([], [listener(restored, reported)])
  list.index_map(rounds, fn(round, index) {
    let id = "call_" <> int.to_string(index)
    h.push(harness, case round {
      Plain -> [h.text("answer " <> id)]
      Python -> [
        h.python(id, "print(" <> int.to_string(index) <> ")"),
        h.text("ran " <> id),
      ]
      Unoffered -> [h.call(id, "not_offered", "x"), h.text("refused " <> id)]
    })
    let _ = h.say(harness, "turn " <> id)
    h.idle(harness, 60_000)
  })
  let sent = turn_requests(harness)
  let assert Ok(last) = list.last(sent)
  // What extensions hear is what the provider got, output limit included:
  // an in-band memory sizes its own limit from it.
  let heard =
    list.map(sent, fn(_) {
      let assert Ok(call) = process.receive(reported, 30_000)
        as string.inspect(rounds)
      call.request
    })
  assert heard == sent as string.inspect(rounds)
  let harness = h.restart(harness)
  session.rewarm(harness.session)
  let assert Ok(#(call, pings)) = process.receive(restored, 30_000)
    as string.inspect(rounds)
  assert call.request == last as string.inspect(rounds)
  assert pings == 0
  h.stop(harness)
}

/// A model chosen after the last turn makes that call another model's:
/// nothing is restored, so nothing warms a prefix the next turn will not
/// read.
pub fn a_model_changed_after_the_call_restores_nothing_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let restored = process.new_subject()
  let harness =
    h.start([h.text("first answer")], [
      listener(restored, process.new_subject()),
    ])
  let _ = h.say(harness, "a turn")
  h.idle(harness, 60_000)
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  let current = captured.configuration
  let assert Ok(_) =
    session.change_configuration(
      harness.session,
      config.Version(current.revision, current.family.revision),
      config.Patch(
        name: None,
        provider_profile: None,
        model: Some("another-model"),
        effort: None,
        tier: None,
        fast: None,
        cyber_access: None,
        context_window: None,
        pinned: None,
        archived: None,
        pin_before: None,
        selection: config.SelectionPatch(None, None, None, None),
        catalog_revision: None,
        prompts: None,
        assistant_name: None,
        live_output: None,
      ),
      None,
    )
  let harness = h.restart(harness)
  session.rewarm(harness.session)
  // The restore runs in the actor; a call answered after it shows it ran.
  let _ = h.session_summary(harness)
  assert process.receive(restored, 2000) == Error(Nil)
  h.stop(harness)
}

/// A catalog that gives every model a 200,000-token window and an output
/// ceiling past it, so each request's limit is the room its prompt leaves.
fn windowed() -> extension.Extension {
  extension.Extension(
    "windowed-catalog",
    "gives the scripted model a window",
    [],
    [
      extension.ModelsPlugin(extension.ModelCatalog(
        lookup: fn(model, _) {
          Some(
            extension.ModelInfo(
              ..extension.blank_model(model, "scripted"),
              context_tokens: Some(200_000),
              max_output_tokens: Some(500_000),
            ),
          )
        },
        list: fn(_, _, _) { extension.Unlisted },
        reload: None,
      )),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// Regression: a restore resolved the call's output limit and room again,
/// with the route's calibration as it stood then, so a report that moved it
/// after the call restored another request than the one sent.
pub fn calibration_after_the_call_leaves_the_restored_request_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let restored = process.new_subject()
  let harness =
    h.start([h.text("an answer")], [
      windowed(),
      listener(restored, process.new_subject()),
    ])
  let _ = h.say(harness, "a turn")
  h.idle(harness, 60_000)
  let assert Ok(last) = list.last(turn_requests(harness))
  let assert Some(room) = last.options.output_room
  assert last.max_output_tokens == Some(room)
  // The route learns its prompts run four times the crude estimate, which
  // leaves the same prompt less room than the call was sent with.
  size.observe(
    size.Route("scripted", last.model, size.by_bytes),
    1_000_000_000,
    last,
  )
  let unresolved =
    types.Request(
      ..last,
      max_output_tokens: None,
      options: types.Options(..last.options, output_room: None),
    )
  assert extension.output_room(Some(200_000), unresolved, "scripted")
    != Some(room)
  let harness = h.restart(harness)
  session.rewarm(harness.session)
  let assert Ok(#(call, _)) = process.receive(restored, 30_000)
  assert call.request == last
  h.stop(harness)
}

/// The requests that carried a turn, oldest first: not title requests.
fn turn_requests(harness: h.Harness) -> List(types.Request) {
  h.requests(harness) |> list.filter(fn(request) { !h.is_title(request) })
}
