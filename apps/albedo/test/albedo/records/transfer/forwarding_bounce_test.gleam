//// A letter queued for a moved session that its daemon never takes bounces
//// to its sender once, a day after it was queued (forwarding.gleam). A
//// defect bounces too early, twice, a letter that was delivered, or never.
//// The sweep takes the time, so the day passes here without a daemon
//// restarted at a scaled clock.

import albedo/records/transfer/forwarding
import albedo/records/transfer/transfer_pair.{type Daemon}
import albedo/support/store_fixture
import gleam/dynamic/decode
import gleam/list
import gleam/string
import sqlight

const day = 86_400_000

const queued = 1_700_000_000_000

pub fn an_undelivered_letter_bounces_once_after_a_day_test() -> Nil {
  let here = transfer_pair.start()
  transfer_pair.session(here, "parent", "/w", [])
  transfer_pair.session(here, "child", "/w", [])
  let assert Ok(_) =
    store_fixture.write(
      here.ledger,
      "UPDATE sessions SET moved=? WHERE id='child'",
      [
        sqlight.text("{\"host\":\"vassago\",\"workspace\":\"vassago:/w\"}"),
      ],
    )
  outbox(here, "pushed", "push", "vassago:/w", "")
  outbox(here, "collected", "pull", "peer-identity", "")
  outbox(here, "delivered", "push", "vassago:/w", ", delivered_at=1")

  forwarding.bounce_expired(here.ledger, queued + day - 1)
  assert bounces(here) == []

  forwarding.bounce_expired(here.ledger, queued + day + 1)
  let first = bounces(here)
  assert list.length(first) == 2
  assert list.any(first, string.contains(
    _,
    "vassago was out of reach for a day",
  ))
  assert list.any(first, string.contains(_, "did not collect it for a day"))
  assert bounced(here) == ["collected", "pushed"]

  forwarding.bounce_expired(here.ledger, queued + 2 * day)
  assert bounces(here) == first
  transfer_pair.stop(here)
}

fn outbox(
  here: Daemon,
  id: String,
  direction: String,
  peer: String,
  extra: String,
) -> Nil {
  let assert Ok(_) =
    store_fixture.write(
      here.ledger,
      "INSERT INTO mail_outbox(id,recipient,sender,sender_name,kind,body,created_at,peer,host,direction) VALUES(?,'child','parent','parent','message','anyone there?',?,?,'vassago',?)",
      [
        sqlight.text(id),
        sqlight.int(queued),
        sqlight.text(peer),
        sqlight.text(direction),
      ],
    )
  case extra {
    "" -> Nil
    _ -> {
      let assert Ok(_) =
        store_fixture.write(
          here.ledger,
          "UPDATE mail_outbox SET delivered_at=1 WHERE id=?",
          [sqlight.text(id)],
        )
      Nil
    }
  }
}

/// Letters written back to the sender, from the recipient.
fn bounces(here: Daemon) -> List(String) {
  let assert Ok(found) =
    store_fixture.read(
      here.ledger,
      "SELECT body FROM mail WHERE recipient='parent' AND sender='child' ORDER BY body",
      [],
      decode.field(0, decode.string, decode.success),
    )
  found
}

fn bounced(here: Daemon) -> List(String) {
  let assert Ok(found) =
    store_fixture.read(
      here.ledger,
      "SELECT id FROM mail_outbox WHERE bounced_at IS NOT NULL ORDER BY id",
      [],
      decode.field(0, decode.string, decode.success),
    )
  found
}
