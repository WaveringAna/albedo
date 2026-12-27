/// E2E cannot pause admission just before its transaction; this catches close winning that race.
import albedo/platform/settings/family_limits
import albedo/records/history/conversation
import albedo/records/storage/mail
import albedo/records/storage/sessions/family
import albedo/runtime
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_model as types
import albedo_sdk/letter as mail_value
import albedo_sdk/session_info
import albedo_sdk/settings
import albedo_sdk/store
import gleam/dynamic/decode
import gleam/option.{None}
import gleeunit/should

pub fn close_before_mail_commit_rolls_back_turn_and_preserves_letter_test() -> Nil {
  let path = scratch.database()
  let assert Ok(host) = runtime.start(path)
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(_) = family.initialise(ledger)
  let assert Ok(_) = mail.initialise(ledger)
  let parent =
    session_info.Info(
      "parent",
      "parent",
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
  let assert Ok(_) = conversation.create(ledger, parent)
  let assert Ok(_) =
    conversation.create(ledger, session_info.Info(..parent, id: "child"))
  let assert Ok(_) =
    store.query(ledger, fn(connection) {
      family.link_in(
        connection,
        "child",
        "parent",
        "child",
        family_limits.Limits(settings.Limited(12), settings.Limited(3)),
      )
    })
  let assert Ok(True) =
    store.query(ledger, mail.put(
      _,
      mail_value.Letter(
        "closed-letter",
        "child",
        None,
        "github",
        mail_value.Webhook,
        "push",
        1,
      ),
      mail.stored(mail_value.Webhook),
    ))
  let assert Ok(open_letter) =
    mail.post(
      ledger,
      "open-letter",
      "parent",
      None,
      "outside",
      mail_value.Message,
      "open",
    )
  let assert Ok(_) = family.close(ledger, "child")

  // This is the commit an already-admitted letter would attempt after close.
  conversation.commit_operations(
    ledger,
    "child",
    [types.User("task")],
    session_info.Model,
    None,
    ["closed-letter"],
    [],
    [],
    [],
    "turn",
    "/tmp",
    [],
  )
  |> should.equal(Error("session is closed"))
  conversation.load(ledger, "child") |> should.equal(Ok([]))
  mail.undelivered(ledger, "closed-letter") |> should.be_true
  store_fixture.read(
    ledger,
    "SELECT count(*) FROM input_turns",
    [],
    decode.field(0, decode.int, decode.success),
  )
  |> should.equal(Ok([0]))
  // Closed recipients are left out of the dispatcher's work.
  mail.recipients(ledger) |> should.equal(Ok([open_letter.recipient]))

  // The closed family flag does not prohibit manual chat with no letters.
  conversation.commit(
    ledger,
    "child",
    [types.User("manual")],
    session_info.Idle,
  )
  |> should.be_ok
  mail.undelivered(ledger, "closed-letter") |> should.be_true
  runtime.stop(host)
  scratch.remove_database(path)
}
