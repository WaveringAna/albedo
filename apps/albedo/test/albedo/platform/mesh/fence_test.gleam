import albedo/platform/mesh/control
import albedo/platform/mesh/fence
import albedo/platform/refusal
import albedo/records/storage/inbox
import albedo/records/storage/operations
import albedo/records/storage/submission
import albedo/records/transfer/moves
import albedo/records/transfer/transfers
import albedo/runtime
import albedo/session
import albedo/support/scratch
import albedo/support/turn_harness as harness
import albedo_file
import gleam/bit_array
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}

pub fn only_an_unambiguous_grant_allows_execution_test() -> Nil {
  let home = scratch.directory("fence-")
  let marker = "mesh/protected/session"
  let _ = scratch.write(home, marker, "")
  scratch.chmod(home, marker, 0o600)
  let request = fn(text) {
    use command <- fence.enter(home, "session", "actor")
    assert command == control.FailoverEnter("session", "actor")
    Ok(bit_array.from_string(text))
  }
  assert request("{\"ok\":true}") == Ok(True)
  list.each(
    [
      "{\"ok\":false}",
      "{\"ok\":\"true\"}",
      "{\"ok\":false,\"ok\":true}",
      "{\"ok\":true}{}",
      "{}",
    ],
    fn(text) {
      let assert Error(_) = request(text)
      Nil
    },
  )
  scratch.cleanup(home)
}

pub fn a_damaged_marker_is_not_local_or_enrolled_test() -> Nil {
  let home = scratch.directory("fence-")
  let path = "mesh/protected/session"
  assert fence.enter(home, "session", "generation", control.exchange(home, _))
    == Ok(False)
  let _ = scratch.write(home, path, "")
  scratch.chmod(home, path, 0o644)
  assert fence.protected(home, "session")
  assert !fence.enrolled(home, "session")
  scratch.replace_with_symlink(home, "missing", path)
  assert fence.protected(home, "session")
  assert !fence.enrolled(home, "session")
  scratch.cleanup(home)
}

fn protect(server: harness.Harness) -> Nil {
  let path = server.home <> "/mesh/protected/" <> server.id
  albedo_file.ensure_parent(path)
  let assert Ok(_) = albedo_file.write_private(path, <<>>)
  assert fence.enrolled(server.home, server.id)
}

pub fn a_disabled_controller_cannot_resume_or_admit_work_test() -> Nil {
  let server = harness.start([], [])
  protect(server)
  let ledger = runtime.ledger(server.host)
  let id = harness.uuid_v7()
  let input =
    submission.Submission(
      "test",
      "test",
      "",
      submission.Chat,
      [],
      Some(id),
      Some(id),
      None,
      [],
      None,
    )
  let request = operations.Request(id, id, operations.Message, server.id, None)
  let assert Error(refusal.Unavailable(_)) =
    session.admit_durable(server.session, request, input, None)
  let assert Error(refusal.Unavailable(_)) =
    session.admit_durable(server.session, request, input, Some("obsolete"))
  assert operations.check(ledger, request) == Ok(None)
  let assert Error(refusal.Unavailable(_)) =
    session.start_shell_command(server.session, id, "false")
  let assert Error(transfers.Refusal("transfer_conflict", _)) =
    moves.start(server.home, ledger, [], id, server.id, "elsewhere", [])
  let assert Ok(_) =
    inbox.post(
      ledger,
      server.id,
      "schedule",
      submission.Submission(
        ..input,
        source: submission.Scheduled,
        operation_id: None,
      ),
    )
  let restarted = harness.restart(server)
  let assert Ok(_) = session.capture(restarted.session)
  assert harness.requests(restarted) == []
  assert harness.transcript(restarted) == []
  let assert Error(_) =
    session.checkpoint_idle(server.id, Some("lost-generation"), False)
  harness.stop(restarted)
}

pub fn enrollment_cannot_pass_a_running_turn_test() -> Nil {
  let entered = process.new_subject()
  let server =
    harness.start(
      [harness.Reply([], harness.Waits(entered, harness.text_turn("done")))],
      [],
    )
  let _ = harness.say(server, "work")
  let assert Ok(release) = process.receive(entered, 20_000)
  protect(server)
  let assert Error(_) = session.checkpoint_idle(server.id, None, False)
  let assert Error(_) = session.checkpoint_idle(server.id, None, True)
  process.send(release, Nil)
  harness.idle(server, 20_000)
  assert session.checkpoint_idle(server.id, None, False) == Ok(Nil)
  assert session.checkpoint_idle(server.id, None, True) == Ok(Nil)
  assert session.live(server.id) == None
  harness.stop(server)
}
