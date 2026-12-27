//// Who names a session, and when a title is generated, against a model.
////
//// Defects: a pending title overwriting a newer name from the person or the
//// model; the model renaming over the person; a second initial title, or
//// one started by a message that is not a person's; a title retried after a
//// reload once it settled, or not retried when a reload interrupted it; a
//// stop that leaves an initial title to be retried; a regeneration admitted
//// while another runs. The rules are robot-docs/sessions.md "Generated
//// titles" and the name sources `commands.rename` reports. Ops run on the
//// in-process harness, whose title requests are scripted apart from turns,
//// with actor restarts over the same store; no pure test reaches the actor's
//// title job and the saved `auto_title_attempted` together.

import albedo/platform/refusal
import albedo/records/history/conversation
import albedo/records/storage/sessions/session_configuration as config
import albedo/records/storage/submission
import albedo/runtime
import albedo/session
import albedo/session/actor/coordinator
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo_model as types
import albedo_property
import albedo_property/poll
import albedo_sdk/history
import albedo_sdk/storage
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/string
import qcheck.{type Generator}
import sqlight

fn select(
  session: session.Session,
  name: Option(String),
) -> Result(json.Json, String) {
  actor.call(session, 5000, session.ChangeName(name, _))
}

fn suggest(
  session: session.Session,
  name: String,
) -> Result(json.Json, String) {
  actor.call(session, 5000, session.SuggestName(name, _))
}

fn read(session: session.Session) -> Result(json.Json, String) {
  actor.call(session, 5000, session.ReadName)
}

/// How the next title request answers.
type Title {
  Named
  Fails
  Held
}

type Op {
  Human(Title)
  Note
  Person(Option(Int))
  ModelRename(Int)
  Regenerate(Title)
  Release
  Interrupt
  Restart(Title)
  /// A configuration patch that is not naming intent.
  Archive(Bool)
}

type Source {
  ByPerson
  ByModel
  Automatically
}

/// A running title job. `fresh` is False once newer naming intent
/// superseded it: it still runs, and its answer is dropped.
type Job {
  Job(initial: Bool, title: String, fresh: Bool)
}

type Model {
  Model(
    person: Option(String),
    by_model: Option(String),
    latest: String,
    attempted: Int,
    job: Option(Job),
    titles: Int,
    messages: Int,
  )
}

/// Histories of three to fourteen operations, each drawn in proportion to
/// its weight (`albedo_property.sequence`). Shrinking shortens the history.
fn ops() -> Generator(List(Op)) {
  let reply =
    qcheck.from_weighted_generators(#(2, qcheck.return(Named)), [
      #(1, qcheck.return(Fails)),
      #(3, qcheck.return(Held)),
    ])
  let n = qcheck.bounded_int(0, 2)
  albedo_property.sequence(
    [
      #(4, qcheck.map(reply, Human)),
      #(1, qcheck.return(Note)),
      #(
        2,
        qcheck.map(n, fn(n) {
          Person(case n {
            2 -> None
            n -> Some(n)
          })
        }),
      ),
      #(2, qcheck.map(n, fn(n) { ModelRename(n % 2) })),
      #(2, qcheck.map(reply, Regenerate)),
      #(3, qcheck.return(Release)),
      #(1, qcheck.return(Interrupt)),
      #(2, qcheck.map(reply, Restart)),
      #(1, qcheck.map(n, fn(n) { Archive(n == 0) })),
    ],
    3,
    14,
  )
}

fn person_name(n: Int) -> String {
  "Person name " <> int.to_string(n)
}

fn model_name(n: Int) -> String {
  "Model name " <> int.to_string(n)
}

fn title_text(n: Int) -> String {
  "Generated title " <> int.to_string(n)
}

fn message_text(n: Int) -> String {
  "message number " <> int.to_string(n)
}

/// Start a title job answering `reply`: a named or failed one settles at
/// once, a held one waits for `Release`.
fn start(model: Model, initial: Bool, reply: Title) -> Model {
  let name = title_text(model.titles)
  let model = Model(..model, titles: model.titles + 1)
  case reply {
    Held -> Model(..model, job: Some(Job(initial, name, True)))
    Named -> settle(Model(..model, job: Some(Job(initial, name, True))), True)
    Fails -> settle(Model(..model, job: Some(Job(initial, name, True))), False)
  }
}

/// The running job ends: answered with its title, or not.
fn settle(model: Model, answered: Bool) -> Model {
  case model.job {
    None -> model
    Some(Job(initial, name, fresh)) -> {
      let answered = answered && fresh
      let model = Model(..model, job: None)
      let model = case initial {
        True -> Model(..model, attempted: 1)
        False -> model
      }
      case answered, initial {
        False, _ -> model
        // An initial title is the model's choice; a regeneration is named
        // for the person.
        True, True -> Model(..model, by_model: Some(name))
        True, False -> Model(..model, person: Some(name))
      }
    }
  }
}

/// A rename by the model, a stop, or a close stops a pending title.
fn stop(model: Model) -> Model {
  settle(model, False)
}

/// The person's naming intent supersedes a pending title without stopping
/// it: its answer is dropped when it ends.
fn supersede(model: Model) -> Model {
  case model.job {
    Some(job) -> Model(..model, job: Some(Job(..job, fresh: False)))
    None -> model
  }
}

/// The expected next model and whether the op is refused. Written from
/// robot-docs/sessions.md, not from `session_naming`.
fn step(model: Model, op: Op) -> #(Model, Bool) {
  case op {
    Human(reply) -> human_step(model, reply)
    Note -> #(model, False)
    Person(name) -> #(
      Model(..supersede(model), person: option.map(name, person_name)),
      False,
    )
    ModelRename(n) -> model_rename_step(model, n)
    Regenerate(reply) -> regenerate_step(model, reply)
    Release -> #(settle(model, True), False)
    Interrupt -> #(stop(model), False)
    Archive(_) -> #(model, False)
    Restart(reply) -> restart_step(model, reply)
  }
}

fn human_step(model: Model, reply: Title) -> #(Model, Bool) {
  let text = message_text(model.messages)
  let model = Model(..model, latest: text, messages: model.messages + 1)
  case model.attempted {
    0 ->
      case model.person, model.by_model, model.job {
        None, None, None -> #(
          start(Model(..model, attempted: 2), True, reply),
          False,
        )
        // A named session's first message starts nothing, and nothing
        // later is a first message.
        _, _, _ -> #(Model(..model, attempted: 1), False)
      }
    _ -> #(model, False)
  }
}

fn model_rename_step(model: Model, n: Int) -> #(Model, Bool) {
  case model.person {
    Some(_) -> #(model, True)
    None -> #(Model(..stop(model), by_model: Some(model_name(n))), False)
  }
}

fn regenerate_step(model: Model, reply: Title) -> #(Model, Bool) {
  case model.job, model.messages {
    Some(_), _ -> #(model, True)
    // With no human text to name it fails before asking the provider.
    None, 0 -> #(model, False)
    None, _ -> #(start(model, False, reply), False)
  }
}

fn restart_step(model: Model, reply: Title) -> #(Model, Bool) {
  // Closing cancels the job without settling an initial attempt, so
  // the reload retries it while nobody has named the session.
  let model = Model(..model, job: None)
  case model.attempted, model.person, model.by_model {
    2, None, None -> #(start(model, True, reply), False)
    _, _, _ -> #(model, False)
  }
}

fn source(model: Model) -> Source {
  case model.person, model.by_model {
    Some(_), _ -> ByPerson
    None, Some(_) -> ByModel
    None, None -> Automatically
  }
}

fn display(model: Model) -> String {
  case model.person, model.by_model {
    Some(name), _ | None, Some(name) -> name
    None, None -> model.latest
  }
}

type World {
  World(harness: h.Harness, held: Option(Subject(Nil)))
}

fn title_reply(
  reply: Title,
  name: String,
  reached: Subject(Subject(Nil)),
) -> h.Reply {
  case reply {
    Named -> h.text(name)
    Fails -> h.Reply([], h.Fails(types_invalid()))
    Held -> h.Reply([], h.Waits(reached, h.text_turn(name)))
  }
}

fn types_invalid() -> types.Error {
  types.InvalidRequest("title fixture failure")
}

/// Push the reply for a title the model expects to start, and after the op
/// wait for a held one to reach the provider.
fn with_title(
  world: World,
  before: Model,
  after: Model,
  reply: Title,
  run: fn(h.Harness) -> #(h.Harness, Bool),
) -> #(World, Bool) {
  let reached = process.new_subject()
  let started = after.titles > before.titles
  case started {
    True ->
      h.push_titles(world.harness, [
        title_reply(reply, title_text(before.titles), reached),
      ])
    False -> Nil
  }
  let #(harness, refused) = run(world.harness)
  let held = case started, reply {
    True, Held -> {
      let assert Ok(release) = process.receive(reached, 20_000)
      Some(release)
    }
    _, _ -> world.held
  }
  #(World(harness, held), refused)
}

fn run_op(world: World, before: Model, after: Model, op: Op) -> #(World, Bool) {
  let session = world.harness.session
  case op {
    Human(reply) ->
      with_title(world, before, after, reply, fn(harness) {
        h.push(harness, [h.text("answer")])
        let _ = h.say(harness, message_text(before.messages))
        h.idle(harness, 30_000)
        #(harness, False)
      })
    Note -> {
      h.push(world.harness, [h.text("answer")])
      let _ = h.say_from(world.harness, "a note", submission.Note("schedule"))
      h.idle(world.harness, 30_000)
      #(world, False)
    }
    Person(name) -> {
      let assert Ok(_) = select(session, option.map(name, person_name))
      #(world, False)
    }
    ModelRename(n) -> #(world, result_refused(suggest(session, model_name(n))))
    Regenerate(reply) -> regenerate_title(world, before, after, reply)
    Release -> {
      case world.held {
        Some(release) -> process.send(release, Nil)
        None -> Nil
      }
      #(World(..world, held: None), False)
    }
    Interrupt -> {
      let _ = session.interrupt(session)
      #(world, False)
    }
    Archive(archived) -> {
      let assert Ok(observed) =
        conversation.capture(
          runtime.ledger(world.harness.host),
          world.harness.id,
        )
      let assert Ok(_) =
        session.change_configuration(
          session,
          config.Version(
            observed.configuration.revision,
            observed.configuration.family.revision,
          ),
          config.Patch(
            name: None,
            provider_profile: None,
            model: None,
            effort: None,
            tier: None,
            fast: None,
            cyber_access: None,
            context_window: None,
            pinned: None,
            archived: Some(archived),
            pin_before: None,
            selection: config.SelectionPatch(None, None, None, None),
            catalog_revision: None,
            prompts: None,
            assistant_name: None,
            live_output: None,
          ),
          None,
        )
      #(world, False)
    }
    Restart(reply) ->
      with_title(World(..world, held: None), before, after, reply, fn(harness) {
        #(h.restart(harness), False)
      })
  }
}

fn regenerate_title(
  world: World,
  before: Model,
  after: Model,
  reply: Title,
) -> #(World, Bool) {
  let mark = h.session_summary(world.harness).cursor.sequence
  let #(world, refused) =
    with_title(world, before, after, reply, fn(harness) {
      #(harness, case session.generate_title(harness.session) {
        Ok(Nil) -> False
        Error(refusal.TitleGenerationInProgress) -> True
        Error(other) -> panic as string.inspect(other)
      })
    })
  // An admitted regeneration always starts a worker, even one with no
  // human text to name, which fails without asking the provider. The model
  // settles it at once, so wait for the worker to end: its finish
  // publishes an invalidation, and no turn runs to publish anything else.
  case refused, after.job {
    False, None -> await_cursor(world.harness, mark, 10_000)
    _, _ -> Nil
  }
  #(world, refused)
}

fn await_cursor(harness: h.Harness, mark: Int, left: Int) -> Nil {
  let assert True =
    poll.eventually(left, 20, fn() {
      h.session_summary(harness).cursor.sequence > mark
    })
    as "the title worker never finished"
  Nil
}

fn result_refused(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> False
    Error(_) -> True
  }
}

fn observe(harness: h.Harness) -> #(String, String, Int, Int) {
  let assert Ok(named) = read(harness.session)
  let decoder = {
    use name <- decode.field("name", decode.string)
    use source <- decode.field("source", decode.string)
    decode.success(#(name, source))
  }
  let assert Ok(#(name, source)) = json.parse(json.to_string(named), decoder)
  let assert Ok([#(attempted, titles)]) =
    store_fixture.read(
      runtime.ledger(harness.host),
      "SELECT auto_title_attempted,(SELECT COUNT(*) FROM provider_requests WHERE session=?1 AND kind='title') FROM sessions WHERE id=?1",
      [sqlight.text(harness.id)],
      {
        use attempted <- decode.field(0, decode.int)
        use titles <- decode.field(1, decode.int)
        decode.success(#(attempted, titles))
      },
    )
  #(name, source, attempted, titles)
}

fn expected(model: Model) -> #(String, String, Int, Int) {
  #(
    display(model),
    case source(model) {
      ByPerson -> "user"
      ByModel -> "model"
      Automatically -> "automatic"
    },
    model.attempted,
    // A title request is recorded once it ends.
    case model.job {
      Some(_) -> model.titles - 1
      None -> model.titles
    },
  )
}

/// Title jobs settle off the actor: wait until what the session reports
/// matches, then compare once more.
fn converge(
  harness: h.Harness,
  want: a,
  read: fn(h.Harness) -> a,
  left: Int,
) -> a {
  poll.settle(left, 20, fn() { read(harness) }, fn(got) { got == want })
}

fn initial_model() -> Model {
  Model(None, None, "harness session", 0, None, 0, 0)
}

pub fn naming_follows_its_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(600)
  // A failing case waits out its convergence bound, so shrinking is bounded
  // in time: a defect fails the test rather than outlasting its eunit limit.
  use ops <- albedo_property.run_shrinking_for(30, 60_000, ops())
  let harness = h.start([], [])
  let initial = initial_model()
  let #(world, _) =
    list.fold(ops, #(World(harness, None), initial), fn(state, op) {
      let #(world, model) = state
      let #(next, refused) = step(model, op)
      let #(world, got_refused) = run_op(world, model, next, op)
      assert got_refused == refused
        as { "after " <> string.inspect(op) <> ": refusal differs" }
      let want = expected(next)
      let got = converge(world.harness, want, observe, 10_000)
      assert got == want
        as {
          "after "
          <> string.inspect(op)
          <> " in "
          <> string.inspect(ops)
          <> ": "
          <> string.inspect(got)
          <> " != "
          <> string.inspect(want)
        }
      #(world, next)
    })
  case world.held {
    Some(release) -> process.send(release, Nil)
    None -> Nil
  }
  h.stop(world.harness)
}

/// An agent is named by whoever started it: the model may not rename it,
/// nor may a title be generated for it.
pub fn an_agent_is_named_by_whoever_started_it_test() -> Nil {
  let harness = h.start([], [])
  let child = h.child(harness, "scout")
  let assert Ok(info) =
    history.get(storage.host(runtime.ledger(harness.host)), child)
  let assert Ok(worker) = coordinator.start(harness.host, info, harness.home)
  let assert Error(_) = suggest(worker, "mine")
  let assert Ok(named) = read(worker)
  assert string.contains(json.to_string(named), "\"source\":\"agent\"")
  let assert Error(refusal.Unavailable(_)) = session.generate_title(worker)
  session.close(worker)
  h.stop(harness)
}

/// The model's name is a few words: a blank or long one is refused and the
/// automatic name keeps following the messages.
pub fn a_name_must_be_a_few_words_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = h.start([h.text("answer")], [])
  let _ = h.say(harness, "tell me about pears")
  h.idle(harness, 30_000)
  let named =
    converge(harness, #("Harness title", "model", 1, 1), observe, 10_000)
  let assert Error(_) = suggest(harness.session, string.repeat("x", 81))
  let assert Error(_) = suggest(harness.session, "   ")
  assert observe(harness) == named
  h.stop(harness)
}

/// A stop ends the initial title only when its captured input boundary
/// covers the message that started it; a stale stop leaves it running.
pub fn a_stop_cancels_the_title_only_within_its_boundary_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let stale = fn(stale: Bool) {
    let main = process.new_subject()
    let titled = process.new_subject()
    let harness = h.start([h.Reply([], h.Hangs(main))], [])
    h.push_titles(harness, [
      h.Reply([], h.Waits(titled, h.text_turn("Kept title"))),
    ])
    let assert Ok(before) = session.capture(harness.session)
    let _ = h.say(harness, "explain upload retries")
    let assert Ok(release) = process.receive(titled, 20_000)
    let assert Ok(Nil) = process.receive(main, 20_000)
    let assert Ok(current) = session.capture(harness.session)
    let boundary = case stale {
      True -> before.input_order
      False -> current.input_order
    }
    let assert Ok(_) =
      session.interrupt_captured(
        harness.session,
        Some(#(current.status.run_id, boundary)),
      )
    process.send(release, Nil)
    let want = case stale {
      True -> #("Kept title", "model", 1, 1)
      False -> #("explain upload retries", "automatic", 1, 1)
    }
    let got = converge(harness, want, observe, 10_000)
    assert got == want
    h.stop(harness)
  }
  stale(True)
  stale(False)
}

/// A settled initial attempt is never retried by a reload, even when it
/// failed and nobody named the session.
pub fn a_reload_does_not_retry_a_settled_title_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = h.start([h.text("answer")], [])
  h.push_titles(harness, [h.Reply([], h.Fails(types_invalid()))])
  let _ = h.say(harness, "first message")
  h.idle(harness, 30_000)
  let assert #(_, "automatic", 1, 1) =
    converge(harness, #("first message", "automatic", 1, 1), observe, 10_000)
  // A title the reload wrongly resumes would still be waiting on this.
  let reached = process.new_subject()
  h.push_titles(harness, [h.Reply([], h.Waits(reached, h.text_turn("late")))])
  let harness = h.restart(harness)
  assert session.generate_title(harness.session) == Ok(Nil)
    as "a reload retried a settled initial title"
  let assert Ok(release) = process.receive(reached, 20_000)
  process.send(release, Nil)
  h.stop(harness)
}

/// Only naming intent supersedes a pending title: archiving the session
/// meanwhile leaves the generated title to land.
pub fn a_patch_that_is_not_naming_keeps_the_pending_title_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness = h.start([h.text("answer")], [])
  let titled = process.new_subject()
  h.push_titles(harness, [
    h.Reply([], h.Waits(titled, h.text_turn("New title"))),
  ])
  let _ = h.say(harness, "explain upload retries")
  let assert Ok(release) = process.receive(titled, 20_000)
  h.idle(harness, 30_000)
  let #(world, _) =
    run_op(
      World(harness, None),
      initial_model(),
      initial_model(),
      Archive(True),
    )
  process.send(release, Nil)
  let want = #("New title", "model", 1, 1)
  assert converge(world.harness, want, observe, 10_000) == want
  h.stop(world.harness)
}

/// A regeneration names the conversation: the person's messages and the
/// model's visible replies.
pub fn a_regeneration_reads_the_conversation_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let harness =
    h.start([h.text("Use exponential backoff."), h.text("Add jitter too.")], [])
  let _ = h.say(harness, "Fix upload retries")
  h.idle(harness, 30_000)
  let _ = h.say(harness, "Include jitter")
  h.idle(harness, 30_000)
  h.push_titles(harness, [h.text("Uploader backoff")])
  assert session.generate_title(harness.session) == Ok(Nil)
  let want = #("Uploader backoff", "user", 1, 2)
  assert converge(harness, want, observe, 10_000) == want
  let assert [_, regenerated] = h.title_requests(harness)
  let sent = string.inspect(regenerated.input)
  assert string.contains(sent, "Fix upload retries")
  assert string.contains(sent, "Include jitter")
  assert string.contains(sent, "exponential backoff")
  h.stop(harness)
}
