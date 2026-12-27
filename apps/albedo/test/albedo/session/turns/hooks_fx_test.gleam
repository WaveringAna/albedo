//// Regressions for agents `Stopping` hooks, `stop_or_continue` steering
//// interactions, `mail.crossed`, `kernel.awaits_wake`, and `answer_parent`
//// deferral while background work is awaited.

import albedo/assembly/composition/composition
import albedo/kernel
import albedo/records/history/conversation
import albedo/records/storage/mail
import albedo/runtime
import albedo/session/session_fixture
import albedo/support/store_fixture
import albedo/support/turn_harness as h
import albedo_ext_agents/extension as agents_extension
import albedo_ext_mail/extension as mail_extension
import albedo_ext_run/extension as run_extension
import albedo_model as types
import albedo_property
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/letter as mail_value
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}
import sqlight

// ---- Tier 1: kernel.awaits_wake property ------------------------------------

fn job_gen() -> Generator(sdk_kernel.Job) {
  use #(service, kind, id) <- qcheck.map(qcheck.tuple3(
    qcheck.bool(),
    qcheck.from_generators(qcheck.return("run"), [
      qcheck.return("cell"),
      qcheck.return("remote"),
    ]),
    qcheck.bounded_int(0, 9),
  ))
  sdk_kernel.Job(
    "job-" <> int.to_string(id),
    Some(100 + id),
    "make",
    service,
    kind,
    None,
    0,
  )
}

fn observation_gen() -> Generator(kernel.Observation) {
  use #(jobs, remote, busy) <- qcheck.map(qcheck.tuple3(
    qcheck.generic_list(job_gen(), qcheck.bounded_int(0, 3)),
    qcheck.bounded_int(0, 2),
    qcheck.bool(),
  ))
  kernel.Observation(
    instance_id: "k",
    build: None,
    linked: True,
    stale: None,
    live_job_count: list.length(jobs) + remote,
    job_ids: list.map(jobs, fn(job) { job.id }),
    running_jobs: jobs,
    awaited_remote_jobs: remote,
    busy:,
  )
}

pub fn kernel_awaits_wake_covers_jobs_and_background_cells_test() -> Nil {
  use observed <- albedo_property.run(300, observation_gen())
  let expected =
    observed.awaited_remote_jobs > 0
    || list.any(observed.running_jobs, fn(job) { !job.service })
  assert kernel.awaits_wake(observed) == expected
}

// ---- Tier 1: mail.crossed property -----------------------------------------

type ReplyRow {
  ReplyRow(
    kind: String,
    created_at: Int,
    delivered_at: Option(Int),
    dropped: Bool,
  )
}

type CrossedCase {
  CrossedCase(req_created: Int, req_delivered: Int, reply: Option(ReplyRow))
}

fn crossed_case_gen() -> Generator(CrossedCase) {
  use req_created <- qcheck.bind(qcheck.bounded_int(100, 500))
  use req_delay <- qcheck.bind(qcheck.bounded_int(1, 200))
  let req_delivered = req_created + req_delay
  use has_reply <- qcheck.bind(qcheck.bool())
  case has_reply {
    False -> qcheck.return(CrossedCase(req_created, req_delivered, None))
    True -> {
      use #(kind, created_at, delivered_kind, dropped) <- qcheck.map(
        qcheck.tuple4(
          qcheck.from_generators(qcheck.return("message"), [
            qcheck.return("request"),
            qcheck.return("unreviewed"),
          ]),
          qcheck.bounded_int(50, 800),
          qcheck.from_generators(qcheck.return("none"), [
            qcheck.return("before"),
            qcheck.return("crossed"),
          ]),
          qcheck.from_weighted_generators(#(3, qcheck.return(False)), [
            #(1, qcheck.return(True)),
          ]),
        ),
      )
      let delivered_at = case delivered_kind {
        "none" -> None
        "before" -> Some(created_at + 10)
        _ -> Some(int.max(created_at, req_created) + 25)
      }
      CrossedCase(
        req_created,
        req_delivered,
        Some(ReplyRow(kind, created_at, delivered_at, dropped)),
      )
    }
  }
}

pub fn mail_crossed_matches_timestamp_model_test() -> Nil {
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  session_fixture.initialise(host)
  let ledger = runtime.ledger(host)
  let now_info = fn(id) {
    session_info.Info(
      id,
      id,
      "/tmp",
      "scripted",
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
    )
  }
  let assert Ok(_) = conversation.create(ledger, now_info("parent"))
  let assert Ok(_) = conversation.create(ledger, now_info("child"))
  albedo_property.run(200, crossed_case_gen(), fn(case_) {
    let assert Ok(_) = store_fixture.write(ledger, "DELETE FROM mail", [])
    let assert Ok(_) =
      store_fixture.write(
        ledger,
        "INSERT INTO mail(id,recipient,sender,sender_name,kind,body,created_at,delivered_at) VALUES('req','parent','child','child','request','q',?,?)",
        [sqlight.int(case_.req_created), sqlight.int(case_.req_delivered)],
      )
    let expected = case case_.reply {
      None -> False
      Some(reply) -> {
        let dropped_at = case reply.dropped {
          True -> sqlight.int(reply.created_at + 1)
          False -> sqlight.null()
        }
        let delivered = case reply.delivered_at {
          Some(ts) -> sqlight.int(ts)
          None -> sqlight.null()
        }
        let assert Ok(_) =
          store_fixture.write(
            ledger,
            "INSERT INTO mail(id,recipient,sender,sender_name,kind,body,created_at,delivered_at,dropped_at) VALUES('rep','child','parent','parent',?,'r',?,?,?)",
            [
              sqlight.text(reply.kind),
              sqlight.int(reply.created_at),
              delivered,
              dropped_at,
            ],
          )
        !reply.dropped
        && { reply.kind == "message" || reply.kind == "request" }
        && reply.created_at < case_.req_delivered
        && {
          reply.created_at >= case_.req_created
          || case reply.delivered_at {
            None -> True
            Some(ts) -> ts > case_.req_created
          }
        }
      }
    }
    assert mail.crossed(ledger, "parent", "child") == Ok(expected)
  })
  runtime.stop(host)
}

// ---- Tier 1: agents Stopping hook unit checks -------------------------------

pub fn agents_stopping_hook_honors_quieted_and_awaiting_test() -> Nil {
  let assert Ok(host) =
    runtime.start_with_extensions(":memory:", [
      mail_extension.extension(),
      agents_extension.extension(),
    ])
  session_fixture.initialise(host)
  session_fixture.create(host, "parent", "/tmp")
  let ledger = runtime.ledger(host)
  let assert Ok(_) =
    conversation.create_child(
      ledger,
      session_info.Info(
        "child",
        "child",
        "/tmp",
        "scripted",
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
      "parent",
      "child",
      "",
      None,
      None,
    )
  let assert Ok(_) =
    mail.post(
      ledger,
      mail.new_id(),
      "child",
      Some("parent"),
      "parent",
      mail_value.Task,
      "do work",
    )
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "UPDATE mail SET delivered_at=100 WHERE recipient='child'",
      [],
    )
  let assert Ok(child_prepared) = runtime.prepare_session(host, "child", "/tmp")
  let child_hooks =
    composition.hooks(child_prepared.composition, "child", "/tmp")

  // Child owing parent with awaiting=True suppresses the reminder.
  let waiting_answer = hook.ask(child_hooks, hook.Stopping("", 0, True, True))
  assert waiting_answer.verdict.block == None

  // Child owing parent with awaiting=False still receives reminder even if quieted.
  let idle_answer = hook.ask(child_hooks, hook.Stopping("", 0, True, False))
  assert option.is_some(idle_answer.verdict.block)

  // Parent owing non-crossed request from child: quieted=False blocks, quieted=True proceeds.
  let assert Ok(_) =
    mail.post(
      ledger,
      mail.new_id(),
      "parent",
      Some("child"),
      "child",
      mail_value.RequestLetter,
      "question",
    )
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "UPDATE mail SET created_at=50 WHERE recipient='child'",
      [],
    )
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "UPDATE mail SET delivered_at=200 WHERE recipient='parent'",
      [],
    )
  let assert Ok(parent_prepared) =
    runtime.prepare_session(host, "parent", "/tmp")
  let parent_hooks =
    composition.hooks(parent_prepared.composition, "parent", "/tmp")
  let unquieted = hook.ask(parent_hooks, hook.Stopping("ok", 0, False, False))
  assert option.is_some(unquieted.verdict.block)
  let quieted = hook.ask(parent_hooks, hook.Stopping("", 0, True, False))
  assert quieted.verdict.block == None

  runtime.stop(host)
}

// ---- Tier 2: in-process turn harness regressions ---------------------------

fn agents_extensions() -> List(extension.Extension) {
  [
    mail_extension.extension(),
    agents_extension.extension(),
    run_extension.extension(),
  ]
}

fn held(
  reply: h.Reply,
  reached: process.Subject(process.Subject(Nil)),
) -> h.Reply {
  let assert h.Reply(events, h.Ends(turn)) = reply
  h.Reply(events, h.Waits(reached, turn))
}

// Mail wakes the session asynchronously. Wait for this turn to start before
// waiting for it to finish, since the session is also idle before delivery.
fn idle_after_first_reply(
  harness: h.Harness,
  reached: process.Subject(process.Subject(Nil)),
) -> Nil {
  let assert Ok(release) = process.receive(reached, 20_000)
  process.send(release, Nil)
  h.idle(harness, 20_000)
}

pub fn end_turn_on_owed_request_does_not_emit_you_owe_a_reply_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start(
      [
        held(h.python("c1", "await end_turn('deliberate defer')"), reached),
        h.text("unexpected second step"),
      ],
      agents_extensions(),
    )
  session_fixture.create(harness.host, "requester", harness.workspace)
  let assert Ok(_) =
    mail.post(
      runtime.ledger(harness.host),
      mail.new_id(),
      harness.id,
      Some("requester"),
      "requester",
      mail_value.RequestLetter,
      "need an answer",
    )
  idle_after_first_reply(harness, reached)
  let seen =
    list.map(h.transcript(harness), h.describe)
    |> string.join("\n")
  assert !string.contains(seen, "You owe a reply to")
  // Unanswered non-crossed request still forwards unreviewed at turn end.
  let assert Ok(forwarded) =
    mail.queued(runtime.ledger(harness.host), "requester")
  assert list.any(forwarded, fn(row) {
    row.letter.kind == mail_value.Answer(unreviewed: True)
  })
  h.stop(harness)
}

pub fn steering_request_during_end_turn_cell_skips_stopping_hook_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start(
      [
        held(h.python("c1", "await end_turn('quiet first')"), reached),
        h.python(
          "c2",
          "await mail.submit('child-peer', 'answered after reading')",
        ),
        h.text("saw and answered"),
      ],
      agents_extensions(),
    )
  session_fixture.create(harness.host, "child-peer", harness.workspace)
  let _ = h.say(harness, "start")
  let assert Ok(release) = process.receive(reached, 20_000)
  let assert Ok(_) =
    mail.post(
      runtime.ledger(harness.host),
      mail.new_id(),
      harness.id,
      Some("child-peer"),
      "child-peer",
      mail_value.RequestLetter,
      "steered question",
    )
  process.send(release, Nil)
  h.idle(harness, 20_000)
  let seen =
    list.map(h.transcript(harness), h.describe)
    |> string.join("\n")
  assert string.contains(seen, "steered question")
  assert !string.contains(seen, "You owe a reply to")
  // Step 1 saw the steered request and replied cleanly.
  assert list.length(h.requests(harness)) == 3
  h.stop(harness)
}

pub fn crossed_request_neither_nags_nor_forwards_unreviewed_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start(
      [
        held(h.text("moving on without duplicating reply"), reached),
        h.text("unexpected"),
      ],
      agents_extensions(),
    )
  let requester = h.child(harness, "worker")
  let ledger = runtime.ledger(harness.host)
  // Parent's reply created at 1000, delivered at 2000; child's request
  // created at 1500 (before reply arrived) and delivered to parent at 1600.
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO mail(id,recipient,sender,sender_name,kind,body,created_at,delivered_at) VALUES('rep-1',?,?,'parent','message','already confirmed',1000,2000)",
      [sqlight.text(requester), sqlight.text(harness.id)],
    )
  let assert Ok(_) =
    mail.post(
      ledger,
      mail.new_id(),
      harness.id,
      Some(requester),
      "worker",
      mail_value.RequestLetter,
      "is it confirmed?",
    )
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "UPDATE mail SET created_at=1500 WHERE recipient=? AND sender=?",
      [sqlight.text(harness.id), sqlight.text(requester)],
    )
  idle_after_first_reply(harness, reached)
  let seen =
    list.map(h.transcript(harness), h.describe)
    |> string.join("\n")
  assert !string.contains(seen, "You owe a reply to")
  let assert Ok(queued_for_worker) = mail.queued(ledger, requester)
  assert !list.any(queued_for_worker, fn(row) {
    row.letter.kind == mail_value.Answer(unreviewed: True)
  })
  h.stop(harness)
}

fn attach_parent_task(harness: h.Harness) -> store.Store {
  let ledger = runtime.ledger(harness.host)
  session_fixture.create(harness.host, "parent-session", harness.workspace)
  let assert Ok(_) =
    store_fixture.write(
      ledger,
      "INSERT INTO session_family(session,parent,name,depth,created_at) VALUES(?,'parent-session','child',1,1)",
      [sqlight.text(harness.id)],
    )
  let assert Ok(_) =
    mail.post(
      ledger,
      mail.new_id(),
      harness.id,
      Some("parent-session"),
      "parent",
      mail_value.Task,
      "run build",
    )
  ledger
}

pub fn child_failure_while_job_runs_still_notifies_parent_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start(
      [
        held(
          h.python("c1", "job = run('sleep', '10')\nawait asyncio.sleep(0.05)"),
          reached,
        ),
        h.Reply([], h.Fails(types.InvalidRequest("terminal failure"))),
      ],
      agents_extensions(),
    )
  let ledger = attach_parent_task(harness)
  idle_after_first_reply(harness, reached)
  let assert Ok(forwarded) = mail.queued(ledger, "parent-session")
  assert list.any(forwarded, fn(row) {
    case row.letter.kind {
      mail_value.Stopped(_, _) -> True
      _ -> False
    }
  })
  h.stop(harness)
}

pub fn child_waiting_on_live_job_suppresses_reminders_and_defers_unreviewed_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start(
      [
        held(
          h.python("c1", "job = run('sleep', '30')\nawait asyncio.sleep(0.05)"),
          reached,
        ),
        h.python("c2", "await end_turn('waiting for sleep job')"),
        h.python("c3", "await mail.submit('parent', 'done after wake')"),
        h.text("finished"),
      ],
      agents_extensions(),
    )
  let ledger = attach_parent_task(harness)
  idle_after_first_reply(harness, reached)
  let seen =
    list.map(h.transcript(harness), h.describe)
    |> string.join("\n")
  assert !string.contains(seen, "You have not answered your parent yet")
  let assert Ok(forwarded) = mail.queued(ledger, "parent-session")
  assert !list.any(forwarded, fn(row) {
    row.letter.kind == mail_value.Answer(unreviewed: True)
  })
  h.stop(harness)
}

pub fn parent_message_after_result_does_not_owe_a_reply_test() -> Nil {
  let reached = process.new_subject()
  let harness =
    h.start(
      [
        held(h.python("c1", "await mail.submit('parent', 'done')"), reached),
        h.python("c2", "await end_turn('ack received')"),
        held(h.text("standing by"), reached),
      ],
      agents_extensions(),
    )
  let ledger = attach_parent_task(harness)
  idle_after_first_reply(harness, reached)
  let assert Ok(_) =
    mail.post(
      ledger,
      mail.new_id(),
      harness.id,
      Some("parent-session"),
      "parent",
      mail_value.Message,
      "thanks, stand by",
    )
  idle_after_first_reply(harness, reached)
  let seen =
    list.map(h.transcript(harness), h.describe)
    |> string.join("\n")
  assert string.contains(seen, "thanks, stand by")
  assert !string.contains(seen, "You have not sent your parent a result")
  let assert Ok(forwarded) = mail.queued(ledger, "parent-session")
  assert !list.any(forwarded, fn(row) {
    row.letter.kind == mail_value.Answer(unreviewed: True)
  })
  h.stop(harness)
}
