//// Which requests may leave out what the provider already holds. The defects:
//// continuing after anything the provider's copy has was changed here, so the
//// model answers a conversation nobody had; and starting over on every
//// request, which sends the whole history again.

import albedo/assembly/composition/extensions
import albedo/records/history/conversation
import albedo/records/storage/requests
import albedo/records/storage/stream_trace
import albedo/runtime
import albedo/session/session_fixture
import albedo_model as types
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}

const session = "kept"

const route =
  requests.Route(
    "home",
    "responses:http://mac:4318/v1",
    Some("key"),
    "claude/opus",
  )

const head = "0123456789abcdef"

fn answer(text: String) -> types.ReplayItem {
  let assert Ok(item) =
    types.replay_from_json(
      types.Responses,
      json.object([
        #("type", json.string("message")),
        #("role", json.string("assistant")),
        #("content", json.string(text)),
      ]),
    )
  item
}

fn asked() -> List(types.Input) {
  [types.User("notes"), types.Assistant("<memory.md>"), types.User("hi")]
}

/// Records a completed turn that sent `asked()` on `route` and was answered
/// "hello", and attaches it to the transcript as its commit does.
fn answered(
  ledger: store.Store,
  kind: requests.Kind,
  thread: Option(String),
) -> Nil {
  let turn =
    types.Turn(
      Some("resp_1"),
      [answer("hello")],
      [],
      None,
      types.Complete,
      None,
      [],
      thread,
    )
  let assert Ok(row) =
    requests.record(
      ledger,
      requests.Call(
        session:,
        kind:,
        profile: route.profile,
        provider: route.provider,
        account: route.account,
        model: route.model,
        effort: None,
        started_ms: 1,
        finished_ms: 2,
        outcome: requests.Completed,
        usage: None,
        prefix: requests.direct_prefix("", [], asked()),
        cache_marks: [],
        run_id: "run",
        input_chain: "",
        streamed: stream_trace.Streamed(None, 0, 0, 0),
        reported: stream_trace.unreported,
        max_output_tokens: None,
        output_room: None,
        kept: requests.kept(head, asked(), turn),
      ),
    )
  let assert Ok(Nil) =
    store.query(ledger, requests.attach_in(_, session, row, 1))
  Nil
}

fn with_ledger(run: fn(store.Store) -> Nil) -> Nil {
  let assert Ok(host) =
    runtime.start_with_config(":memory:", extensions.Config([], []))
  session_fixture.initialise(host)
  session_fixture.create(host, session, "/tmp")
  let ledger = runtime.ledger(host)
  let assert Ok(_) =
    conversation.commit_from(
      ledger,
      session,
      [types.User("hi")],
      session_info.Idle,
      Some("home"),
    )
  run(ledger)
  runtime.stop(host)
}

fn held() -> List(types.Input) {
  list.append(asked(), [types.Replay(answer("hello"))])
}

pub fn only_the_same_conversation_and_new_input_continues_test() -> Nil {
  use ledger <- with_ledger
  let thread = fn(route, head, inputs) {
    requests.thread(ledger, session, route, head, inputs)
  }
  let more = [types.ToolOutput("call_1", "done", []), types.User("and?")]
  assert thread(route, head, list.append(held(), more)) == types.StartThread
  answered(ledger, requests.Turn, Some("resp_1"))
  assert thread(route, head, list.append(held(), more))
    == types.ContinueThread("resp_1")

  // Each of these starts over.
  let starts = fn(name, route, head, inputs) {
    assert #(name, thread(route, head, inputs)) == #(name, types.StartThread)
  }
  let same = list.append(held(), more)
  starts("instructions or tools", route, "another head", same)
  starts("a fold", route, head, [types.User("[summary]"), ..more])
  starts("a rewind", route, head, list.append(asked(), more))
  starts("an edited message", route, head, [
    types.User("edited"),
    ..list.drop(same, 1)
  ])
  starts(
    "another reply",
    route,
    head,
    list.flatten([
      asked(),
      [types.Replay(answer("goodbye"))],
      more,
    ]),
  )
  starts(
    "a model turn the provider never saw",
    route,
    head,
    list.append(same, [
      types.Assistant("half a reply"),
      types.User("go on"),
    ]),
  )
  starts("nothing new", route, head, held())
  starts("model", requests.Route(..route, model: "claude/sonnet"), head, same)
  starts("profile", requests.Route(..route, profile: "work"), head, same)
  starts(
    "address",
    requests.Route(..route, provider: "responses:http://dawn:4318/v1"),
    head,
    same,
  )
  starts("account", requests.Route(..route, account: Some("other")), head, same)
}

/// Dropped media changes the message that held it.
pub fn shaken_media_starts_over_test() -> Nil {
  use ledger <- with_ledger
  let assert Ok(picture) = types.image("image/png", "aGk=", 1, 1, 2)
  let turn =
    types.Turn(
      Some("r"),
      [answer("a cat")],
      [],
      None,
      types.Complete,
      None,
      [],
      Some("r"),
    )
  let shown = [types.UserImage("look", [picture])]
  let assert Some(before) = requests.kept(head, shown, turn)
  let assert Some(after) = requests.kept(head, [types.User("look")], turn)
  assert before.hash != after.hash
  assert before.inputs == 2
  assert requests.thread(ledger, session, route, head, shown)
    == types.StartThread
}

/// A side call's row never becomes what the next turn continues, and a turn
/// whose provider kept nothing starts over.
pub fn a_side_call_or_an_unkept_turn_leaves_no_thread_test() -> Nil {
  let same = list.append(held(), [types.User("and?")])
  {
    use ledger <- with_ledger
    answered(ledger, requests.Turn, Some("resp_1"))
    answered(ledger, requests.Side, Some("resp_side"))
    answered(ledger, requests.Title, Some("resp_title"))
    assert requests.thread(ledger, session, route, head, same)
      == types.ContinueThread("resp_1")
  }
  use ledger <- with_ledger
  answered(ledger, requests.Turn, Some("resp_1"))
  answered(ledger, requests.Turn, None)
  assert requests.thread(ledger, session, route, head, same)
    == types.StartThread
}
