//// Letters between linked computers and between sessions split by a move. The source can
//// reach the target through its own relay (`transfer/relays.gleam`); the
//// target usually can't reach the source (a laptop asleep), so the source
//// drives both directions:
////
//// - a letter for a moved session is stored here, settled in `mail`, and
////   queued in `mail_outbox` (`push`); one pusher per target sends what waits
////   to `POST /mail/forwarded` and goes quiet when nothing does.
//// - a letter from a moved session to a relative left on the source is
////   queued in the target's `mail_outbox` (`pull`); the source keeps one
////   long-poll open (`POST /mail/forwarded/collect`, `collect_from`) while it
////   has sessions related to moved ones, acknowledging what it admitted on
////   the next call.
////
//// Either side admits a letter once by its id. A peer is a stored
//// move target where this daemon pushes, or the identity of the daemon that
//// collects from here. A letter that waits a day bounces to its sender.

import albedo/generated/sql/records/transfer/forwarding_sql
import albedo/generated/sql/records/transfer/moves_sql
import albedo/platform/mesh/address as mesh_address
import albedo/records/storage/mail
import albedo/records/storage/sessions/family as daemon_family
import albedo/records/transfer/relays
import albedo/records/transfer/transfer_files
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo/workspace/ssh
import albedo_clock
import albedo_env/log as env_log
import albedo_process
import albedo_process/registry.{type Registry}
import albedo_sdk/family
import albedo_sdk/letter as mail_value
import albedo_sdk/session_identity as identity
import albedo_sdk/session_info
import albedo_sdk/settings
import albedo_sdk/storage
import albedo_sdk/store
import albedo_wire/transfers as wire
import albedo_wire_http as http
import albedo_wire_operations as ops
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// How long a letter waits for its daemon before it bounces: a day of wall
/// clock, compared with the wall-clock time it was queued. It is not a timer,
/// so a test time scale does not shorten it; a test passes `bounce_expired`
/// the time it needs instead.
const bounce_after_ms = 86_400_000

/// How long one collect call waits for a letter before it answers empty.
const collect_wait_ms = 300_000

const batch = 50

const relay_open_ms = 30_000

// ---- sending ----------------------------------------------------------------

fn locate(
  db: store.Store,
  from: String,
  to: String,
) -> Result(identity.Destination, String) {
  case mesh_address.split(to) {
    Some(#(id, session)) -> {
      use #(_, host) <- result.map(
        mesh_address.lookup(settings.home(), id)
        |> result.map_error(mesh_address.describe),
      )
      identity.There(
        identity.Address(to, session),
        mesh_address.target(id),
        host,
      )
    }
    None ->
      family.locate(
        storage.host(db),
        from,
        to,
        daemon_family.correspondents(db),
      )
  }
}

/// One agent writes to another, wherever it lives: here (`mail.send_to`),
/// moved to another daemon (pushed there), or on the daemon this one's
/// session moved from (collected from here).
pub fn send(
  db: store.Store,
  from: String,
  to: String,
  body: String,
  kind: mail_value.Kind,
) -> Result(mail_value.Receipt, String) {
  use destination <- result.try(locate(db, from, to))
  case destination {
    identity.Here(address) ->
      case moved_to(db, address.session) {
        None -> mail.send_to(db, from, address, body, kind)
        Some(#(peer, host)) -> {
          use letter <- result.try(mail.post(
            db,
            mail.new_id(),
            address.session,
            Some(from),
            family.name_of(storage.host(db), from),
            kind,
            body,
          ))
          use _ <- result.try(settle(db, letter.id))
          use _ <- result.try(queue(db, outgoing(letter, from), peer, host))
          wake(db, peer)
          receipt(db, letter.id, address)
        }
      }
    identity.There(address, peer, host) -> {
      let name = family.name_of(storage.host(db), from)
      use id <- result.try(enqueue(
        db,
        from,
        name,
        address.session,
        kind,
        body,
        peer,
        host,
      ))
      receipt(db, id, address)
    }
  }
}

fn enqueue(
  db: store.Store,
  from: String,
  name: String,
  to: String,
  kind: mail_value.Kind,
  body: String,
  peer: String,
  host: String,
) -> Result(String, String) {
  use _ <- result.try(mail.check(body, Some(from), to))
  let letter =
    wire.ForwardedLetter(
      mail.new_id(),
      to,
      from,
      name,
      mail_value.kind_name(kind),
      body,
    )
  use _ <- result.try(queue(db, letter, peer, host))
  wake(db, peer)
  Ok(letter.id)
}

/// Automatic replies run on the store writer. The incoming letter already
/// records the authenticated peer; don't wait on the network or controller.
pub fn answer(
  db: store.Store,
  from: String,
  name: String,
  to: String,
  kind: mail_value.Kind,
  body: String,
) -> Result(Nil, String) {
  case mesh_address.split(to) {
    None ->
      mail.post(db, mail.new_id(), to, Some(from), name, kind, body)
      |> result.replace(Nil)
    Some(#(id, _)) ->
      enqueue(db, from, name, to, kind, body, mesh_address.target(id), id)
      |> result.replace(Nil)
  }
}

fn receipt(
  db: store.Store,
  id: String,
  address: identity.Address,
) -> Result(mail_value.Receipt, String) {
  use forwarding <- result.map(mail.forwarding_text(db, id))
  mail_value.Receipt(id, address.session, address.name, "queued", forwarding)
}

/// A letter the dispatcher found for a moved session: one from a session
/// here is pushed to where it moved; False for anything else, which the
/// caller refuses as before.
pub fn forward(db: store.Store, letter: mail_value.Letter) -> Bool {
  let agent = case letter.kind {
    mail_value.Task
    | mail_value.RequestLetter
    | mail_value.Message
    | mail_value.Answer(_)
    | mail_value.Stopped(..) -> True
    _ -> False
  }
  case agent, letter.sender {
    True, Some(sender) ->
      case moved_to(db, sender), moved_to(db, letter.recipient) {
        None, Some(#(peer, host)) ->
          case queue(db, outgoing(letter, sender), peer, host) {
            Ok(_) -> {
              wake(db, peer)
              True
            }
            Error(reason) -> {
              env_log.warning("forwarding: letter not queued: " <> reason)
              False
            }
          }
        _, _ -> False
      }
    _, _ -> False
  }
}

fn outgoing(letter: mail_value.Letter, sender: String) -> wire.ForwardedLetter {
  wire.ForwardedLetter(
    letter.id,
    letter.recipient,
    sender,
    letter.sender_name,
    mail_value.kind_name(letter.kind),
    letter.body,
  )
}

/// Where a moved session went: the move's `host:/abs` target and its host.
fn moved_to(db: store.Store, session: String) -> Option(#(String, String)) {
  let record = {
    use host <- decode.field("host", decode.string)
    use workspace <- decode.field("workspace", decode.string)
    decode.success(#(workspace, host))
  }
  store.reading(db, fn(connection) {
    moves_sql.moved(db: connection, id: session)
  })
  |> result.unwrap([])
  |> list.first
  |> result.try(fn(text) {
    json.parse(text, record) |> result.replace_error(Nil)
  })
  |> option.from_result
}

/// Marks a stored letter settled here so the dispatcher leaves it; it counts
/// as delivered from now, so a request waits for an answer from now on.
fn settle(db: store.Store, id: String) -> Result(Nil, String) {
  let delivered_at = albedo_clock.system_ms()
  store.writing(db, forwarding_sql.settle(
    db: _,
    delivered_at: Some(delivered_at),
    id: id,
  ))
}

fn queue(
  db: store.Store,
  letter: wire.ForwardedLetter,
  peer: String,
  host: String,
) -> Result(Nil, String) {
  let created_at = albedo_clock.system_ms()
  store.writing(db, forwarding_sql.queue(
    db: _,
    id: letter.id,
    recipient: letter.recipient,
    sender: letter.sender,
    sender_name: letter.sender_name,
    kind: letter.kind,
    body: letter.body,
    created_at: created_at,
    peer: peer,
    host: host,
    direction: direction(peer),
  ))
  // INSERT OR IGNORE confirms a handoff, not necessarily a new outbox row.
  |> result.map(fn(_) { metrics.count(metric.ForwardHandoff) })
}

/// Pushed to a `host:/abs` target, collected by a daemon's identity.
fn direction(peer: String) -> String {
  use <- bool.guard(when: string.contains(peer, ":"), return: "push")
  "pull"
}

/// Starts or wakes what carries `peer`'s letters: its pusher, or the
/// collect call waiting here.
fn wake(db: store.Store, peer: String) -> Nil {
  case direction(peer) {
    "push" -> push(db, peer)
    _ -> registry.call(listeners(), peer, missing: Nil, crashed: Nil)
  }
}

// ---- pushing ----------------------------------------------------------------

/// Wakes `peer`'s pusher, starting one when none runs.
fn push(db: store.Store, peer: String) -> Nil {
  let name = "push " <> peer
  case poke(name) {
    True -> Nil
    False -> start(name, fn() { pusher(db, peer, None, 0) })
  }
}

fn pusher(
  db: store.Store,
  peer: String,
  relay: Option(relays.Relay),
  attempt: Int,
) -> Nil {
  case waiting(db, "push", peer) {
    Error(reason) -> {
      env_log.warning("forwarding: outbox unreadable: " <> reason)
      close(relay)
    }
    Ok([]) -> close(relay)
    Ok(letters) -> {
      let sent = {
        use relay <- result.try(case relay {
          Some(relay) -> Ok(relay)
          None -> relays.reach(peer, ssh.boot_wait_ms, relay_open_ms)
        })
        let body =
          wire.encode_admit_forwarded_mail_request(
            wire.AdmitForwardedMailRequest(
              origin: transfer_files.identity(settings.home())
                |> result.unwrap(""),
              host: hostname(),
              letters:,
            ),
          )
          |> http.json_body
        metrics.time(metric.ForwardPush, fn() {
          relays.call_json(
            relay,
            ops.op_admit_forwarded_mail,
            [],
            body,
            relays.call_ms,
            with_legacy_acks(wire.admit_forwarded_mail_response200_decoder()),
          )
        })
        |> result.map(fn(reply) { #(relay, reply.acks) })
        |> result.map_error(fn(trouble) {
          relays.close(relay)
          trouble
        })
      }
      case sent {
        Ok(#(relay, acks)) -> {
          let _marked = reachable(db, peer)
          settle_acks(db, peer, letters, acks)
          pusher(
            db,
            peer,
            Some(relay),
            next_attempt(retry_batch(acks), attempt),
          )
        }
        Error(trouble) -> {
          metrics.count(metric.ForwardPushFailed)
          let _marked = unreachable(db, peer, relays.describe(trouble))
          pusher(db, peer, None, next_attempt(True, attempt))
        }
      }
    }
  }
}

fn retry_batch(acks: List(wire.ForwardedAck)) -> Bool {
  acks == [] || list.any(acks, fn(ack) { ack.retry })
}

fn next_attempt(retry: Bool, attempt: Int) -> Int {
  use <- bool.guard(!retry, 0)
  let _poked = pause(relays.backoff(attempt))
  attempt + 1
}

fn close(relay: Option(relays.Relay)) -> Nil {
  case relay {
    Some(relay) -> relays.close(relay)
    None -> Nil
  }
}

/// Older peers left out retry for a terminal acknowledgement. Repair only
/// that omission and let the same schema check the rest of either envelope.
pub fn with_legacy_acks(decoder: decode.Decoder(a)) -> decode.Decoder(a) {
  let fields = decode.dict(decode.dynamic, decode.dynamic)
  let previous = {
    use envelope <- decode.then(fields)
    use acks <- decode.field("acks", decode.list(fields))
    let key = dynamic.string("retry")
    let updated =
      list.map(acks, fn(ack) {
        let values = case dict.has_key(ack, key) {
          True -> ack
          False -> dict.insert(ack, key, dynamic.bool(False))
        }
        dynamic.properties(dict.to_list(values))
      })
    let raw =
      dict.insert(envelope, dynamic.string("acks"), dynamic.list(updated))
      |> dict.to_list
      |> dynamic.properties
    case decode.run(raw, decoder) {
      Ok(value) -> decode.success(value)
      Error(_) -> decoder
    }
  }
  decode.one_of(decoder, [previous])
}

/// Settles what the other daemon said of each letter sent from here.
fn settle_acks(
  db: store.Store,
  peer: String,
  letters: List(wire.ForwardedLetter),
  acks: List(wire.ForwardedAck),
) -> Nil {
  list.each(acks, fn(ack) {
    case ack.error, ack.retry {
      None, _ -> {
        let delivered_at = albedo_clock.system_ms()
        let marked =
          store.writing(db, forwarding_sql.settle_acks(
            db: _,
            delivered_at: Some(delivered_at),
            id: ack.id,
            peer: peer,
          ))
        // A replayed ACK can succeed without changing a row.
        case marked {
          Ok(_) -> metrics.count(metric.ForwardAcknowledged)
          Error(reason) -> env_log.warning("forwarding: " <> reason)
        }
      }
      Some(_), True -> metrics.count(metric.ForwardRetry)
      Some(reason), False ->
        case list.find(letters, fn(letter) { letter.id == ack.id }) {
          Ok(letter) ->
            bounce(db, peer, letter.id, letter.sender, letter.recipient, reason)
          Error(_) -> Nil
        }
    }
  })
}

/// The letters waiting for `peer` in one direction, oldest first.
fn waiting(
  db: store.Store,
  direction: String,
  peer: String,
) -> Result(List(wire.ForwardedLetter), String) {
  use rows <- result.map(
    store.reading(db, forwarding_sql.waiting(
      db: _,
      direction:,
      param: peer,
      // A direct letter can fill the entire HTTP envelope after JSON escaping.
      param_2: case peer {
        "iroh://" <> _ if direction == "push" -> 1
        _ -> batch
      },
    )),
  )
  // Keep legacy and future names intact here. Admission on the peer
  // answers each letter separately, so one unknown kind cannot stall a page.
  list.map(rows, fn(row) {
    wire.ForwardedLetter(
      id: row.id,
      recipient: row.recipient,
      sender: row.sender,
      sender_name: row.sender_name,
      kind: row.kind,
      body: row.body,
    )
  })
}

fn unreachable(
  db: store.Store,
  peer: String,
  why: String,
) -> Result(Nil, String) {
  let host = relays.target_host(peer)
  let unreachable_since = albedo_clock.system_ms()
  store.writing(db, forwarding_sql.unreachable(
    db: _,
    peer: peer,
    host: host,
    unreachable_since: Some(unreachable_since),
    last_error: Some(why),
  ))
}

fn reachable(db: store.Store, peer: String) -> Result(Nil, String) {
  store.writing(db, forwarding_sql.reachable(db: _, peer: peer))
}

// ---- bouncing ---------------------------------------------------------------

/// Bounces every letter that waited a day, and starts a pusher for each
/// target with letters waiting (after a restart, or a pusher that stopped
/// as one was queued). The dispatcher calls it on its tick.
pub fn sweep(db: store.Store) -> Nil {
  bounce_expired(db, albedo_clock.system_ms())
  store.reading(db, fn(connection) { forwarding_sql.sweep(db: connection) })
  |> result.unwrap([])
  |> list.each(push(db, _))
}

/// Bounces, as of `now` in wall-clock milliseconds, every letter still
/// undelivered a day after it was queued. `sweep` passes the clock; a test
/// passes the time it needs.
pub fn bounce_expired(db: store.Store, now: Int) -> Nil {
  let cutoff = now - bounce_after_ms
  let expired =
    store.reading(db, forwarding_sql.expired_letters(
      db: _,
      cutoff:,
      page_size: batch,
    ))
    |> result.unwrap([])
  list.each(expired, fn(row) {
    let peer = row.peer
    let host = row.host
    let direction = row.direction
    let reason = case direction {
      "push" -> host <> " was out of reach for a day"
      _ -> host <> " did not collect it for a day"
    }
    bounce(db, peer, row.id, row.sender, row.recipient, reason)
  })
}

/// Writes back to a letter's sender that it was not delivered, from its
/// recipient, and marks it bounced. Written after the letter, it answers an
/// open request.
fn bounce(
  db: store.Store,
  peer: String,
  id: String,
  sender: String,
  recipient: String,
  reason: String,
) -> Nil {
  let marked =
    store.query(db, fn(connection) {
      forwarding_sql.bounce(
        db: connection,
        bounced_at: Some(albedo_clock.system_ms()),
        last_error: Some(reason),
        id:,
      )
    })
  case marked {
    Ok([host]) -> {
      metrics.count(metric.ForwardBounced)
      let name = recipient_name(db, sender, recipient)
      let body =
        "not delivered: "
        <> name
        <> " on "
        <> host
        <> " ("
        <> recipient
        <> "): "
        <> reason
      let back =
        wire.ForwardedLetter(
          mail.new_id(),
          sender,
          recipient,
          name,
          mail_value.kind_name(mail_value.Message),
          body,
        )
      case admit_here(db, peer, host, back) {
        Ok(_) -> Nil
        Error(_) ->
          env_log.warning("forwarding: bounce not written back to " <> sender)
      }
    }
    Ok(_) -> Nil
    Error(reason) ->
      env_log.warning("forwarding: bounce not marked: " <> reason)
  }
}

/// How the sender knows the recipient of a letter that bounced.
fn recipient_name(
  db: store.Store,
  sender: String,
  recipient: String,
) -> String {
  case
    family.remote(
      storage.host(db),
      sender,
      recipient,
      daemon_family.correspondents(db),
    )
  {
    Ok(Some(stub)) -> stub.name
    _ -> family.name_of(storage.host(db), recipient)
  }
}

// ---- admitting --------------------------------------------------------------

/// Admits letters another daemon (`peer`, on `host`) sent here, each once by
/// its id: a repeat of one already here is taken again without a copy.
pub fn pushed(
  db: store.Store,
  home: String,
  source: String,
  batch: wire.AdmitForwardedMailRequest,
) -> List(wire.ForwardedAck) {
  // A single relay can carry both direct and move-related mail. Only
  // direct addresses need a mesh lookup, once per batch, never per letter.
  let direct =
    list.any(batch.letters, fn(letter) {
      string.contains(letter.recipient, "~")
    })
  let route = case direct && mesh_address.endpoint(source) {
    True ->
      mesh_address.lookup(home, source)
      |> result.map_error(fn(error) {
        case error {
          mesh_address.Unavailable -> Retry(mesh_address.describe(error))
          mesh_address.Unknown -> Refused(mesh_address.describe(error))
        }
      })
    False -> Error(Refused("direct mail requires a linked sender"))
  }
  list.map(batch.letters, fn(letter) {
    let status = case mesh_address.split(letter.recipient) {
      Some(#(target, session)) -> {
        use #(local, host) <- result.try(route)
        use <- bool.guard(
          local != target,
          Error(Refused("addressed to a different computer")),
        )
        use <- bool.guard(
          !mesh_address.bare(letter.sender),
          Error(Refused("invalid mesh sender")),
        )
        let sender = mesh_address.qualify(source, letter.sender)
        use _ <- result.try(
          mail.check(letter.body, Some(sender), session)
          |> result.map_error(Refused),
        )
        let addressed =
          wire.ForwardedLetter(..letter, sender:, recipient: session)
        admit_here(db, mesh_address.target(source), host, addressed)
      }
      None -> admit_legacy(db, batch.origin, batch.host, letter)
    }
    acknowledge(letter.id, status)
  })
}

pub fn admit(
  db: store.Store,
  peer: String,
  host: String,
  letters: List(wire.ForwardedLetter),
) -> List(wire.ForwardedAck) {
  list.map(letters, fn(letter) {
    acknowledge(letter.id, admit_legacy(db, peer, host, letter))
  })
}

// Only the receiving controller can attach a machine identity to a sender.
fn admit_legacy(
  db: store.Store,
  peer: String,
  host: String,
  letter: wire.ForwardedLetter,
) -> Result(Nil, Admission) {
  case mesh_address.split(letter.sender) {
    Some(_) -> Error(Refused("unexpected qualified sender"))
    None -> admit_here(db, peer, host, letter)
  }
}

fn acknowledge(
  id: String,
  status: Result(Nil, Admission),
) -> wire.ForwardedAck {
  case status {
    Ok(_) -> wire.ForwardedAck(id, None, False)
    Error(Retry(reason)) -> wire.ForwardedAck(id, Some(reason), True)
    Error(Refused(reason)) -> wire.ForwardedAck(id, Some(reason), False)
  }
}

type Admission {
  Retry(String)
  Refused(String)
}

fn admit_here(
  db: store.Store,
  peer: String,
  host: String,
  letter: wire.ForwardedLetter,
) -> Result(Nil, Admission) {
  use kind <- result.try(
    mail_value.parse_kind(letter.kind)
    |> result.replace_error(Refused("unknown letter kind " <> letter.kind)),
  )
  let found =
    store.reading(db, fn(connection) {
      forwarding_sql.admit_here(
        db: connection,
        letter_id: letter.id,
        recipient: letter.recipient,
        sender: letter.sender,
      )
      |> result.map(
        list.map(_, fn(row) {
          let known = row.known
          let stage = row.stage
          let stage =
            option.then(stage, fn(name) {
              session_info.parse_stage(name) |> option.from_result
            })
          let moved = row.moved
          let local = row.local
          #(known > 0, stage, moved == Some(1), local > 0)
        }),
      )
    })
  case found {
    Error(reason) -> Error(Refused(reason))
    Ok([#(True, _, _, _)]) -> Ok(Nil)
    Ok([#(False, Some(stage), False, local)])
      if stage != session_info.Importing
    -> {
      let sender = case local {
        True -> Some(letter.sender)
        False -> None
      }
      let stored =
        mail_value.Letter(
          letter.id,
          letter.recipient,
          sender,
          letter.sender_name,
          kind,
          letter.body,
          albedo_clock.system_ms(),
        )
      let inserted =
        store.query(db, fn(connection) {
          store.transaction(connection, fn() {
            insert_forwarded_in(connection, stored, local, letter, peer, host)
          })
        })
      case inserted {
        Ok(True) -> Ok(Nil)
        Ok(False) -> Error(Retry("recipient's inbox is full"))
        Error(reason) -> Error(Refused(reason))
      }
    }
    Ok([#(False, Some(_), True, _)]) ->
      Error(Refused("the session moved on from this daemon"))
    Ok(_) -> Error(Refused("no such session here"))
  }
}

fn insert_forwarded_in(
  connection: sqlight.Connection,
  stored: mail_value.Letter,
  local: Bool,
  letter: wire.ForwardedLetter,
  peer: String,
  host: String,
) -> Result(Bool, String) {
  use inserted <- result.try(mail.insert(connection, stored))
  case inserted, local {
    True, False ->
      forwarding_sql.record_remote_sender(
        db: connection,
        letter: letter.id,
        sender: letter.sender,
        peer: peer,
        host: host,
      )
      |> result.replace(True)
    _, _ -> Ok(inserted)
  }
}

// ---- collecting -------------------------------------------------------------

/// Answers a collect call from `peer`: settles what it acknowledged, then
/// hands it the letters waiting for it, waiting up to `wait_ms` for one
/// when none does.
pub fn collect(
  db: store.Store,
  peer: String,
  host: String,
  acks: List(wire.ForwardedAck),
  wait_ms: Int,
) -> Result(List(wire.ForwardedLetter), String) {
  use sent <- result.try(waiting(db, "pull", peer))
  settle_acks(db, peer, sent, acks)
  use _ <- result.try({
    let collected_at = albedo_clock.system_ms()
    store.writing(db, forwarding_sql.collect(
      db: _,
      peer: peer,
      host: host,
      collected_at: Some(collected_at),
    ))
  })
  use found <- result.try(waiting(db, "pull", peer))
  case found {
    [] -> {
      let woken = process.new_subject()
      registry.register(listeners(), peer, fn() { process.send(woken, Nil) })
      let found = case waiting(db, "pull", peer) {
        Ok([]) -> {
          let _waited =
            process.receive(woken, int.clamp(wait_ms, 0, collect_wait_ms))
          waiting(db, "pull", peer)
        }
        other -> other
      }
      registry.forget(listeners(), peer)
      found
    }
    found -> Ok(found)
  }
}

/// Keeps one collect call open to `peer` for as long as `related` holds,
/// admitting what it brings and acknowledging it on the next call; a
/// dropped connection is opened again with backoff.
pub fn collect_from(
  db: store.Store,
  peer: String,
  related: fn() -> Bool,
) -> Nil {
  start("collect " <> peer, fn() { collector(db, peer, related, None, [], 0) })
}

fn collector(
  db: store.Store,
  peer: String,
  related: fn() -> Bool,
  relay: Option(relays.Relay),
  acks: List(wire.ForwardedAck),
  attempt: Int,
) -> Nil {
  use <- guard_related(related, relay)
  let wait = collect_wait_ms
  let called = {
    use relay <- result.try(case relay {
      Some(relay) -> Ok(relay)
      None -> relays.reach(peer, ssh.boot_wait_ms, relay_open_ms)
    })
    let body =
      wire.encode_collect_forwarded_mail_request(
        wire.CollectForwardedMailRequest(
          origin: transfer_files.identity(settings.home()) |> result.unwrap(""),
          host: hostname(),
          acks:,
          wait_ms: wait,
        ),
      )
      |> http.json_body
    metrics.time(metric.ForwardCollect, fn() {
      relays.call_json(
        relay,
        ops.op_collect_forwarded_mail,
        [],
        body,
        wait + 60_000,
        wire.collect_forwarded_mail_response200_decoder(),
      )
    })
    |> result.map(fn(reply) { #(relay, reply.letters) })
    |> result.map_error(fn(trouble) {
      relays.close(relay)
      trouble
    })
  }
  case called {
    Ok(#(relay, letters)) -> {
      let acks = admit(db, peer, relays.target_host(peer), letters)
      collector(db, peer, related, Some(relay), acks, 0)
    }
    Error(_) -> {
      metrics.count(metric.ForwardCollectFailed)
      let _poked = pause(relays.backoff(attempt))
      collector(db, peer, related, None, acks, attempt + 1)
    }
  }
}

fn guard_related(
  related: fn() -> Bool,
  relay: Option(relays.Relay),
  next: fn() -> Nil,
) -> Nil {
  case related() {
    True -> next()
    False -> close(relay)
  }
}

// ---- this daemon ------------------------------------------------------------

/// The table `albedo_forward_listeners`, from peer to the closure that wakes
/// its waiting collect call.
fn listeners() -> Registry(String, fn() -> Nil) {
  registry.new(atom.create("albedo_forward_listeners"))
}

/// This machine's name, without its domain.
pub fn hostname() -> String {
  let name = case gethostname() {
    Ok(name) -> charlist.to_string(name)
    Error(_) -> ""
  }
  case string.split_once(name, ".") {
    Ok(#(short, _)) -> short
    Error(Nil) -> name
  }
}

/// The global name of one worker (a daemon's pusher or collector),
/// `{albedo_forwarding, Name}`.
type WorkerName {
  AlbedoForwarding(name: String)
}

/// Runs `work` in a process registered as `name` unless one already runs.
fn start(name: String, work: fn() -> Nil) -> Nil {
  use <- bool.guard(
    when: global_whereis(AlbedoForwarding(name)) != undefined(),
    return: Nil,
  )
  let _worker =
    process.spawn_unlinked(fn() {
      case global_register(AlbedoForwarding(name), process.self()) {
        True -> work()
        False -> Nil
      }
    })
  Nil
}

/// Wakes the worker registered as `name`. False when none runs.
fn poke(name: String) -> Bool {
  case albedo_process.decode_pid(global_whereis(AlbedoForwarding(name))) {
    Ok(worker) -> {
      let _sent = send_raw(worker, poke_message())
      True
    }
    Error(Nil) -> False
  }
}

/// Waits `ms`, cut short by a poke, taking every poke already queued. True
/// when one came. A retry's wait is the peer's network time, so it is never
/// scaled.
fn pause(ms: Int) -> Bool {
  case process.selector_receive(pokes(), int.max(0, ms)) {
    Ok(Nil) -> {
      drain_pokes()
      True
    }
    Error(Nil) -> False
  }
}

fn drain_pokes() -> Nil {
  case process.selector_receive(pokes(), 0) {
    Ok(Nil) -> drain_pokes()
    Error(Nil) -> Nil
  }
}

/// `{albedo_forwarding, poke}`, the only message sent under that tag.
fn pokes() -> process.Selector(Nil) {
  process.new_selector()
  |> process.select_record(
    tag: atom.create("albedo_forwarding"),
    fields: 1,
    mapping: fn(_) { Nil },
  )
}

fn poke_message() -> #(atom.Atom, atom.Atom) {
  #(atom.create("albedo_forwarding"), atom.create("poke"))
}

fn undefined() -> Dynamic {
  atom.to_dynamic(atom.create("undefined"))
}

/// `global` has no Gleam library. `whereis_name` answers a pid or `undefined`.
@external(erlang, "global", "whereis_name")
fn global_whereis(name: WorkerName) -> Dynamic

/// `register_name` answers `yes` or `no`, which this reads as a Bool.
fn global_register(name: WorkerName, pid: process.Pid) -> Bool {
  register_name(name, pid) == atom.to_dynamic(atom.create("yes"))
}

@external(erlang, "global", "register_name")
fn register_name(name: WorkerName, pid: process.Pid) -> Dynamic

@external(erlang, "erlang", "send")
fn send_raw(pid: process.Pid, message: message) -> message

@external(erlang, "inet", "gethostname")
fn gethostname() -> Result(charlist.Charlist, Dynamic)
