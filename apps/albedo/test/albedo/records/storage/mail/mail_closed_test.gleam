//// Closed sessions reject new agent letters and bounce queued ones on close.
////
//// Defects: `mail.send_to`, `mail.post`, and `mail.insert` accept letters to
//// closed children or closed peers and return a normal receipt while
//// `closed_unread` skips delivery forever; `family.close` leaves queued
//// `task`, `request`, and `message` letters waiting silently instead of
//// dropping them and notifying their senders; `mail.recipients` wakes for a
//// closed peer's unread rows; a bounce to a closed parent's child traps that
//// child in `owes_reply`.
//// Tier: in-process store + `forwarding.send` + `family.close` + `mail` (the
//// cheapest tier observing the SQLite transaction, closure checks, and bounce).

import albedo/platform/settings/family_limits
import albedo/records/history/conversation
import albedo/records/storage/mail
import albedo/records/storage/sessions/family
import albedo/records/transfer/forwarding
import albedo/records/transfer/moves
import albedo/runtime
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_model as types
import albedo_property
import albedo_sdk/letter as mail_value
import albedo_sdk/session_info
import albedo_sdk/settings
import albedo_sdk/store
import albedo_wire/transfers as wire
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleeunit/should
import qcheck.{type Generator}
import sqlight

type KindChoice {
  Msg
  Req
  Tsk
}

type Op {
  SpawnChild(parent: Int)
  StartPeer(caller: Int)
  Close(target: Int)
  Send(from: Int, to: Int, kind: KindChoice)
  Admit(from: Int, to: Int, kind: KindChoice)
  PutNoteOrHook(to: Int, hook: Bool)
  DeliverOne(to: Int)
  Reopen(target: Int)
}

type Node {
  Node(id: String, name: String, parent: Option(String), closed: Bool)
}

type QueuedLetter {
  QueuedLetter(
    id: String,
    recipient: String,
    sender: Option(String),
    kind: mail_value.Kind,
    body: String,
  )
}

type Model {
  Model(nodes: List(Node), queued: List(QueuedLetter), next: Int)
}

fn kind_gen() -> Generator(KindChoice) {
  qcheck.from_generators(qcheck.return(Msg), [
    qcheck.return(Req),
    qcheck.return(Tsk),
  ])
}

fn op_gen() -> Generator(Op) {
  let idx = qcheck.bounded_int(0, 7)
  qcheck.from_weighted_generators(#(2, qcheck.map(idx, SpawnChild)), [
    #(1, qcheck.map(idx, StartPeer)),
    #(2, qcheck.map(idx, Close)),
    #(4, qcheck.map3(idx, idx, kind_gen(), Send)),
    #(2, qcheck.map3(idx, idx, kind_gen(), Admit)),
    #(2, qcheck.map2(idx, qcheck.bool(), PutNoteOrHook)),
    #(2, qcheck.map(idx, DeliverOne)),
    #(1, qcheck.map(idx, Reopen)),
  ])
}

fn ops_gen() -> Generator(List(Op)) {
  qcheck.generic_list(op_gen(), qcheck.bounded_int(6, 22))
}

fn to_mail_kind(choice: KindChoice) -> mail_value.Kind {
  case choice {
    Msg -> mail_value.Message
    Req -> mail_value.RequestLetter
    Tsk -> mail_value.Task
  }
}

fn nth(items: List(a), index: Int) -> a {
  let assert Ok(item) =
    list.drop(items, index % list.length(items)) |> list.first
  item
}

fn find_node(model: Model, id: String) -> Node {
  let assert Ok(node) = list.find(model.nodes, fn(n) { n.id == id })
  node
}

fn info(id: String) -> session_info.Info {
  session_info.Info(
    id,
    id,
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
  )
}

fn create_peer(ledger: store.Store, id: String, starter: String) -> Nil {
  let assert Ok(_) = conversation.create(ledger, info(id))
  let assert Ok(_) =
    store_fixture.write(ledger, "UPDATE sessions SET started_by=? WHERE id=?", [
      sqlight.text(starter),
      sqlight.text(id),
    ])
  Nil
}

fn is_bounced_kind(kind: mail_value.Kind) -> Bool {
  case kind {
    mail_value.Message | mail_value.RequestLetter | mail_value.Task -> True
    _ -> False
  }
}

fn count_mail(ledger: store.Store, recipient: String) -> Int {
  let assert Ok([n]) =
    store_fixture.read(
      ledger,
      "SELECT count(*) FROM mail WHERE recipient=?",
      [sqlight.text(recipient)],
      decode.field(0, decode.int, decode.success),
    )
  n
}

fn waiting_ids(ledger: store.Store, recipient: String) -> List(String) {
  let assert Ok(rows) = mail.queued(ledger, recipient)
  list.map(rows, fn(w) { w.letter.id })
}

fn bounce_count(
  ledger: store.Store,
  recipient: String,
  closed_id: String,
) -> Int {
  let assert Ok(rows) = mail.queued(ledger, recipient)
  list.count(rows, fn(w) {
    string.starts_with(w.letter.body, "not delivered:")
    && string.contains(w.letter.body, closed_id)
  })
}

pub fn closed_mail_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  use ops <- albedo_property.run(40, ops_gen())
  let assert Ok(host) = runtime.start_with_extensions(":memory:", [])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let assert Ok(_) = mail.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, info("root"))
  let initial = Model([Node("root", "root", None, False)], [], 1)
  let final_model =
    list.fold(ops, initial, fn(model, op) { apply_mail_op(ledger, model, op) })
  // No closed session should ever appear in mail.recipients for unread letters/jobs.
  let assert Ok(wakeable) = mail.recipients(ledger)
  list.each(final_model.nodes, fn(n) {
    case n.closed {
      True -> {
        assert !list.contains(wakeable, n.id)
      }
      False -> Nil
    }
  })
  runtime.stop(host)
}

fn apply_mail_op(ledger: store.Store, model: Model, op: Op) -> Model {
  case op {
    SpawnChild(parent_idx) -> spawn_child(ledger, model, parent_idx)
    StartPeer(caller_idx) -> start_peer(ledger, model, caller_idx)
    Close(target_idx) -> close_target(ledger, model, target_idx)
    Send(from_idx, to_idx, kind_choice) ->
      send_letter(ledger, model, from_idx, to_idx, kind_choice)
    Admit(from_idx, to_idx, kind_choice) ->
      admit_letter(ledger, model, from_idx, to_idx, kind_choice)
    PutNoteOrHook(to_idx, is_hook) ->
      put_note_or_hook(ledger, model, to_idx, is_hook)
    DeliverOne(to_idx) -> deliver_one(ledger, model, to_idx)
    Reopen(target_idx) -> reopen_target(ledger, model, target_idx)
  }
}

fn spawn_child(ledger: store.Store, model: Model, parent_idx: Int) -> Model {
  let parent = nth(model.nodes, parent_idx)
  let id = "n-" <> int.to_string(model.next)
  let name = "agent-" <> int.to_string(model.next)
  let assert Ok(_) = conversation.create(ledger, info(id))
  case
    store.query(ledger, fn(conn) {
      store.transaction_with(conn, fn(e) { e }, fn() {
        family.link_in(
          conn,
          id,
          parent.id,
          name,
          family_limits.Limits(settings.Unlimited, settings.Unlimited),
        )
        |> result.replace_error("refused")
      })
    })
  {
    Ok(_) ->
      Model(
        nodes: list.append(model.nodes, [
          Node(id, name, Some(parent.id), False),
        ]),
        queued: model.queued,
        next: model.next + 1,
      )
    Error(_) -> Model(..model, next: model.next + 1)
  }
}

fn start_peer(ledger: store.Store, model: Model, caller_idx: Int) -> Model {
  let caller = nth(model.nodes, caller_idx)
  let id = "p-" <> int.to_string(model.next)
  create_peer(ledger, id, caller.id)
  Model(
    nodes: list.append(model.nodes, [Node(id, id, None, False)]),
    queued: model.queued,
    next: model.next + 1,
  )
}

fn close_target(ledger: store.Store, model: Model, target_idx: Int) -> Model {
  let target = nth(model.nodes, target_idx)
  let before_counts: Dict(String, Int) =
    list.fold(model.nodes, dict.new(), fn(acc, n) {
      dict.insert(acc, n.id, bounce_count(ledger, n.id, target.id))
    })
  let assert Ok(Nil) = family.close(ledger, target.id)
  let can_close = target.id != "root" && !target.closed
  case can_close {
    False -> model
    True -> {
      let #(bounced, kept) =
        list.partition(model.queued, fn(q) {
          q.recipient == target.id && is_bounced_kind(q.kind)
        })
      // Check every expected sender got a bounce notice (unless closed).
      let expected_per_sender = expected_bounces(model, target, bounced)
      list.each(model.nodes, fn(n) {
        let want_delta = dict.get(expected_per_sender, n.id) |> result.unwrap(0)
        let prev = dict.get(before_counts, n.id) |> result.unwrap(0)
        let now = bounce_count(ledger, n.id, target.id)
        assert now - prev == want_delta
      })
      // Dropped letters must no longer wait in target's queue.
      let target_waiting = waiting_ids(ledger, target.id)
      list.each(bounced, fn(q) {
        assert !list.contains(target_waiting, q.id)
      })
      let new_bounces = read_bounces(ledger, model, target, expected_per_sender)
      Model(
        nodes: list.map(model.nodes, fn(n) {
          case n.id == target.id {
            True -> Node(..n, closed: True)
            False -> n
          }
        }),
        queued: list.append(kept, new_bounces),
        next: model.next,
      )
    }
  }
}

fn read_bounces(
  ledger: store.Store,
  model: Model,
  target: Node,
  expected_per_sender: Dict(String, a),
) -> List(QueuedLetter) {
  // Bounces added to open senders' queues are modeled too.
  let assert Ok(all_waiting_after) =
    list.try_map(dict.keys(expected_per_sender), fn(s) {
      mail.queued(ledger, s)
    })
    |> result.map(list.flatten)

  list.filter_map(all_waiting_after, fn(w) {
    case
      string.starts_with(w.letter.body, "not delivered:")
      && string.contains(w.letter.body, target.id)
      && !list.any(model.queued, fn(q) { q.id == w.letter.id })
    {
      True ->
        Ok(QueuedLetter(
          w.letter.id,
          w.letter.recipient,
          w.letter.sender,
          w.letter.kind,
          w.letter.body,
        ))
      False -> Error(Nil)
    }
  })
}

fn expected_bounces(
  model: Model,
  target: Node,
  bounced: List(QueuedLetter),
) -> Dict(String, Int) {
  list.fold(bounced, dict.new(), fn(acc, q) {
    case q.sender {
      Some(s) if s != target.id -> {
        let sender_node = find_node(model, s)
        case sender_node.closed {
          True -> acc
          False -> dict.upsert(acc, s, fn(prev) { option.unwrap(prev, 0) + 1 })
        }
      }
      _ -> acc
    }
  })
}

fn send_letter(
  ledger: store.Store,
  model: Model,
  from_idx: Int,
  to_idx: Int,
  kind_choice: KindChoice,
) -> Model {
  let from = nth(model.nodes, from_idx)
  let to = nth(model.nodes, to_idx)
  let kind = to_mail_kind(kind_choice)
  let body = "body-" <> int.to_string(model.next)
  let before = count_mail(ledger, to.id)
  let res = forwarding.send(ledger, from.id, to.id, body, kind)
  case from.id == to.id, to.closed {
    True, _ -> {
      assert result.is_error(res)
      assert count_mail(ledger, to.id) == before
      Model(..model, next: model.next + 1)
    }
    False, True -> {
      let assert Error(reason) = res
      assert string.contains(reason, to.name)
      assert string.contains(reason, to.id)
      assert string.contains(reason, "closed")
      assert count_mail(ledger, to.id) == before
      Model(..model, next: model.next + 1)
    }
    False, False -> {
      let assert Ok(receipt) = res
      assert count_mail(ledger, to.id) == before + 1
      Model(
        ..model,
        queued: list.append(model.queued, [
          QueuedLetter(receipt.id, to.id, Some(from.id), kind, body),
        ]),
        next: model.next + 1,
      )
    }
  }
}

fn admit_letter(
  ledger: store.Store,
  model: Model,
  from_idx: Int,
  to_idx: Int,
  kind_choice: KindChoice,
) -> Model {
  let from = nth(model.nodes, from_idx)
  let to = nth(model.nodes, to_idx)
  let kind = to_mail_kind(kind_choice)
  let id = "adm-" <> int.to_string(model.next)
  let body = "admit-" <> int.to_string(model.next)
  let before = count_mail(ledger, to.id)
  let letter =
    mail_value.Letter(id, to.id, Some(from.id), from.name, kind, body, 1)
  let res = store.query(ledger, mail.insert(_, letter))
  case to.closed {
    True -> {
      let assert Error(reason) = res
      assert string.contains(reason, to.name)
      assert string.contains(reason, to.id)
      assert string.contains(reason, "closed")
      assert count_mail(ledger, to.id) == before
      Model(..model, next: model.next + 1)
    }
    False -> {
      let assert Ok(True) = res
      Model(
        ..model,
        queued: list.append(model.queued, [
          QueuedLetter(id, to.id, Some(from.id), kind, body),
        ]),
        next: model.next + 1,
      )
    }
  }
}

fn put_note_or_hook(
  ledger: store.Store,
  model: Model,
  to_idx: Int,
  is_hook: Bool,
) -> Model {
  let to = nth(model.nodes, to_idx)
  let id = "put-" <> int.to_string(model.next)
  let kind = case is_hook {
    True -> mail_value.Webhook
    False -> mail_value.Note
  }
  let letter =
    mail_value.Letter(id, to.id, None, "outside", kind, "note/hook", 1)
  let assert Ok(True) =
    store.query(ledger, mail.put(_, letter, mail.stored(kind)))
  Model(
    ..model,
    queued: list.append(model.queued, [
      QueuedLetter(id, to.id, None, kind, "note/hook"),
    ]),
    next: model.next + 1,
  )
}

fn deliver_one(ledger: store.Store, model: Model, to_idx: Int) -> Model {
  let to = nth(model.nodes, to_idx)
  case
    list.find(model.queued, fn(q) {
      q.recipient == to.id && { !to.closed || !mail.is_letter(q.kind) }
    })
  {
    Error(Nil) -> model
    Ok(q) -> {
      let assert Ok(Nil) = store.query(ledger, mail.receive(_, to.id, [q.id]))
      Model(..model, queued: list.filter(model.queued, fn(x) { x.id != q.id }))
    }
  }
}

fn reopen_target(ledger: store.Store, model: Model, target_idx: Int) -> Model {
  let target = nth(model.nodes, target_idx)
  case target.closed {
    False -> model
    True -> {
      let assert Ok(Nil) =
        store_fixture.write(
          ledger,
          "UPDATE session_family SET closed_at=NULL WHERE session=?",
          [sqlight.text(target.id)],
        )
      let assert Ok(Nil) =
        store_fixture.write(
          ledger,
          "UPDATE sessions SET peer_closed_at=NULL WHERE id=?",
          [sqlight.text(target.id)],
        )
      Model(
        ..model,
        nodes: list.map(model.nodes, fn(n) {
          case n.id == target.id {
            True -> Node(..n, closed: False)
            False -> n
          }
        }),
      )
    }
  }
}

pub fn send_to_closed_child_and_peer_fails_naming_session_test() -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let assert Ok(_) = mail.initialise(ledger)
  let assert Ok(_) = moves.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, info("root"))
  let assert Ok(_) = conversation.create(ledger, info("child-id"))
  create_peer(ledger, "peer-id", "root")
  let assert Ok(_) =
    store.query(ledger, fn(conn) {
      family.link_in(
        conn,
        "child-id",
        "root",
        "scout",
        family_limits.Limits(settings.Limited(12), settings.Limited(3)),
      )
    })
  let assert Ok(Nil) = family.close(ledger, "child-id")
  let assert Ok(Nil) = family.close(ledger, "peer-id")

  let assert Error(by_name) =
    forwarding.send(
      ledger,
      "root",
      "scout",
      "urgent guardrail",
      mail_value.Message,
    )
  string.contains(by_name, "scout") |> should.be_true
  string.contains(by_name, "child-id") |> should.be_true
  string.contains(by_name, "closed") |> should.be_true

  let assert Error(by_id) =
    forwarding.send(
      ledger,
      "root",
      "child-id",
      "please confirm",
      mail_value.RequestLetter,
    )
  string.contains(by_id, "scout") |> should.be_true
  string.contains(by_id, "child-id") |> should.be_true
  string.contains(by_id, "closed") |> should.be_true

  let assert Error(peer_err) =
    forwarding.send(ledger, "root", "peer-id", "ping peer", mail_value.Message)
  string.contains(peer_err, "peer-id") |> should.be_true
  string.contains(peer_err, "closed") |> should.be_true

  // A peer can queue other SDK kinds or one we don't know yet. Decode
  // the batch once and let each letter reach its own admission decision.
  let letter =
    wire.ForwardedLetter(
      "fwd-1",
      "child-id",
      "remote-sender",
      "remote",
      "message",
      "forwarded ping",
    )
  let before = count_mail(ledger, "root")
  let note =
    wire.ForwardedLetter(..letter, id: "fwd-2", recipient: "root", kind: "note")
  let assert Ok(request) =
    wire.AdmitForwardedMailRequest("remote-peer", "remote-host", [
      wire.ForwardedLetter(..note, id: "fwd-3", kind: "future"),
      letter,
      note,
    ])
    |> wire.encode_admit_forwarded_mail_request
    |> json.to_string
    |> json.parse(wire.admit_forwarded_mail_request_decoder())
  let assert [unknown, ack, note] =
    forwarding.admit(ledger, request.origin, request.host, request.letters)
  let assert Some(kind_err) = unknown.error
  string.contains(kind_err, "future") |> should.be_true
  unknown.retry |> should.be_false
  assert note == wire.ForwardedAck("fwd-2", None, False)
  assert count_mail(ledger, "root") == before + 1
  ack.retry |> should.be_false
  let assert Some(ack_err) = ack.error
  string.contains(ack_err, "scout") |> should.be_true
  string.contains(ack_err, "child-id") |> should.be_true
  string.contains(ack_err, "closed") |> should.be_true

  count_mail(ledger, "child-id") |> should.equal(0)
  count_mail(ledger, "peer-id") |> should.equal(0)

  runtime.stop(host)
  scratch.remove_database(path)
}

pub fn close_bounces_queued_letters_and_notifies_senders_test() -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let assert Ok(_) = mail.initialise(ledger)
  let assert Ok(_) = conversation.create(ledger, info("parent"))
  let assert Ok(_) = conversation.create(ledger, info("child"))
  let assert Ok(_) = conversation.create(ledger, info("sibling"))
  let assert Ok(_) = conversation.create(ledger, info("grandchild"))
  let assert Ok(_) = conversation.create(ledger, info("closed-sib"))
  let assert Ok(_) =
    store.query(ledger, fn(conn) {
      let limits =
        family_limits.Limits(settings.Limited(12), settings.Limited(3))
      use _ <- result.try(family.link_in(
        conn,
        "child",
        "parent",
        "scout",
        limits,
      ))
      use _ <- result.try(family.link_in(
        conn,
        "sibling",
        "parent",
        "helper",
        limits,
      ))
      use _ <- result.try(family.link_in(
        conn,
        "grandchild",
        "child",
        "leaf",
        limits,
      ))
      family.link_in(conn, "closed-sib", "parent", "dead", limits)
    })

  // Queue task, request, message from open/closed senders, plus a webhook and note.
  let assert Ok(_) =
    mail.post(
      ledger,
      "l-task",
      "child",
      Some("parent"),
      "parent",
      mail_value.Task,
      "do task",
    )
  let assert Ok(_) =
    mail.post(
      ledger,
      "l-req",
      "child",
      Some("sibling"),
      "helper",
      mail_value.RequestLetter,
      "need status",
    )
  let assert Ok(_) =
    mail.post(
      ledger,
      "l-from-leaf",
      "child",
      Some("grandchild"),
      "leaf",
      mail_value.Message,
      "question for parent",
    )
  let assert Ok(_) =
    mail.post(
      ledger,
      "l-from-dead",
      "child",
      Some("closed-sib"),
      "dead",
      mail_value.Message,
      "from soon-closed",
    )
  let assert Ok(Nil) = family.close(ledger, "closed-sib")
  let assert Ok(True) =
    store.query(ledger, mail.put(
      _,
      mail_value.Letter(
        "l-hook",
        "child",
        None,
        "github",
        mail_value.Webhook,
        "push",
        1,
      ),
      mail.stored(mail_value.Webhook),
    ))
  let assert Ok(True) =
    store.query(ledger, mail.put(
      _,
      mail_value.Letter(
        "l-note",
        "child",
        None,
        "kernel",
        mail_value.Note,
        "saved",
        1,
      ),
      mail.stored(mail_value.Note),
    ))

  let assert Ok(Nil) = family.close(ledger, "child")
  // Repeat close must be idempotent and not duplicate bounces.
  let assert Ok(Nil) = family.close(ledger, "child")

  // task/request/message were dropped; webhook and note stayed.
  mail.undelivered(ledger, "l-task") |> should.be_false
  mail.undelivered(ledger, "l-req") |> should.be_false
  mail.undelivered(ledger, "l-from-leaf") |> should.be_false
  mail.undelivered(ledger, "l-from-dead") |> should.be_false
  mail.undelivered(ledger, "l-hook") |> should.be_true
  mail.undelivered(ledger, "l-note") |> should.be_true

  // Open senders received exactly 1 bounce letter each; closed-sib received 0.
  let assert Ok([parent_bounce]) = mail.queued(ledger, "parent")
  string.contains(parent_bounce.letter.body, "not delivered:") |> should.be_true
  string.contains(parent_bounce.letter.body, "scout") |> should.be_true
  string.contains(parent_bounce.letter.body, "child") |> should.be_true
  string.contains(parent_bounce.letter.body, "l-task") |> should.be_true

  let assert Ok([sibling_bounce]) = mail.queued(ledger, "sibling")
  string.contains(sibling_bounce.letter.body, "not delivered:")
  |> should.be_true
  string.contains(sibling_bounce.letter.body, "l-req") |> should.be_true

  let assert Ok([leaf_bounce]) = mail.queued(ledger, "grandchild")
  string.contains(leaf_bounce.letter.body, "not delivered:") |> should.be_true
  string.contains(leaf_bounce.letter.body, "l-from-leaf") |> should.be_true
  // Receiving the bounce must NOT trap grandchild in owing a reply to closed child.
  let assert Ok(Nil) =
    store.query(ledger, mail.receive(_, "grandchild", [leaf_bounce.letter.id]))
  mail.owes_reply(ledger, "grandchild", "child") |> should.equal(Ok(False))

  mail.queued(ledger, "closed-sib") |> should.equal(Ok([]))
  // Closed child must not appear in mail.recipients for its remaining webhook.
  let assert Ok(wakeable) = mail.recipients(ledger)
  list.contains(wakeable, "child") |> should.be_false

  runtime.stop(host)
  scratch.remove_database(path)
}
