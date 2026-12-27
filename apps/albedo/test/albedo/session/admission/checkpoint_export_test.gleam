import albedo/platform/refusal
import albedo/records/transfer/transfer_pair as pair
import albedo/records/transfer/transfers
import albedo/session/checkpoints
import albedo/support/store_fixture
import albedo_bytes/ids
import albedo_file
import albedo_model as types
import albedo_model/replay
import albedo_sdk/transcript_codec
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import sqlight

fn protect(source: pair.Daemon, session: String) -> Nil {
  let marker = source.home <> "/mesh/protected/" <> session
  let assert Ok(_) = albedo_file.make_parent(marker)
  let assert Ok(_) = albedo_file.create_private_synced(marker, <<>>)
  Nil
}

pub fn checkpoint_stages_on_another_daemon_without_a_move_receipt_test() -> Nil {
  let source = pair.start()
  let target = pair.start()
  let session = ids.seeded_uuid("session")
  let id = ids.seeded_uuid("checkpoint")
  pair.session(source, session, source.home, ["hello"])
  let export = checkpoints.export(
    session,
    id,
    source.home,
    source.host,
    _,
    False,
  )
  let assert Error(refusal.Transfer("transfer_unsupported", _)) = export(None)
  protect(source, session)
  let assert Error(refusal.Transfer("session_busy", _)) = export(Some("lost"))
  let assert Ok(#(raw, activation)) = export(None)
  let assert Error(refusal.Transfer("transfer_conflict", _)) = export(None)
  let assert Error(transfers.Refusal("transfer_not_found", _)) =
    transfers.exported(source.ledger, id)
  let assert Ok(request) =
    json.parse(activation, transfers.activate_request_decoder())
  assert request.sessions == [#(session, "fixture", "fixture")]
  assert request.profiles == []
  assert request.family == pair.no_family
  let assert Ok(manifest) = transfers.decode_manifest(raw)
  assert manifest.sessions == [session]
  assert manifest.watermark > 0
  let assert Ok(_) =
    transfers.stage(
      target.ledger,
      target.home,
      pair.adapters(target),
      [],
      id,
      raw,
      target.home,
    )
  let dir = source.home <> "/transfers/" <> id <> "/checkpoint/"
  let _ =
    list.index_map(manifest.entries, fn(_, index) {
      let assert Ok(bytes) =
        albedo_file.read(dir <> int.to_string(index) <> ".seg")
      let assert Ok(_) =
        transfers.receive(target.ledger, target.home, id, index, 0, bytes)
      Nil
    })
  let assert Ok(_) = transfers.ready(target.ledger, target.home, id)
  pair.stop(source)
  pair.stop(target)
}

pub fn review_accepts_only_a_terminal_outcome_with_no_unanswered_calls_test() -> Nil {
  let source = pair.start()
  let session = ids.seeded_uuid("review")
  pair.session(source, session, source.home, ["hello"])
  protect(source, session)
  let write = store_fixture.write(source.ledger, _, [sqlight.text(session)])
  let assert Ok(_) = write("UPDATE sessions SET stage='interrupted' WHERE id=?")
  let assert Ok(_) =
    write(
      "INSERT INTO input_turns(id, session, state, started_at, ended_at, outcome_code, outcome_detail)
         VALUES('failed', ?, 'failed', 1, 2, 'turn_failed', 'failed')",
    )
  let export = fn(acknowledged) {
    checkpoints.export(
      session,
      pair.transfer_id(),
      source.home,
      source.host,
      None,
      acknowledged,
    )
  }
  let assert Error(refusal.Transfer("session_busy", _)) = export(False)
  let assert Ok(_) = export(True)
  let assert Error(refusal.Transfer("session_busy", _)) = export(False)
  // Cancellation records an end time but has no failure detail.
  let assert Ok(_) =
    write(
      "UPDATE input_turns SET state='interrupted',
       outcome_code=NULL, outcome_detail=NULL WHERE session=?",
    )
  let assert Ok(_) = export(True)
  let call = types.ToolCall("call", "python", "{}")
  let item = replay.message(json.string(""), "", None, [call])
  let assert Ok(stored) =
    json.parse(
      json.to_string(item),
      types.replay_decoder(types.ChatCompletions),
    )
  let assert Ok(_) =
    store_fixture.write(
      source.ledger,
      "INSERT INTO transcript(session, payload, turn_id) VALUES(?, ?, 'failed')",
      [
        sqlight.text(session),
        sqlight.blob(transcript_codec.pack(types.Replay(stored))),
      ],
    )
  let assert Error(refusal.Transfer("session_busy", _)) = export(True)
  pair.stop(source)
}

pub fn idle_stage_alone_does_not_prove_a_clean_checkpoint_test() -> Nil {
  let source = pair.start()
  let statements = [
    "INSERT INTO input_turns(id, session, state, started_at) VALUES('run', ?, 'running', 1)",
    "INSERT INTO mail(id, recipient, sender_name, kind, body, created_at) VALUES('in', ?, 'sender', 'chat', 'wake', 1)",
    "INSERT INTO input_turns(id, session, state, started_at) VALUES('turn', ?, 'interrupted', 1)",
    "INSERT INTO cells(id, session, source, status, started) VALUES('cell', ?, 'work()', 'saved', 1)",
    "INSERT INTO kernel_links(session, kernel, token, run_dir, cwd, modules) VALUES(?, 'kernel', 'token', '/', '/', '')",
    "INSERT INTO moves(id, session, target, state, created_at, updated_at) VALUES('move', ?, 'peer', 'exporting', 1, 1)",
    "UPDATE sessions SET moved = 'peer' WHERE id = ?",
    "INSERT INTO operations(id, fingerprint, kind, target, status, http_status, response, created_at, delivery)
      VALUES('op', '', 'message', ?, 'accepted', 201, '', 1, 'pending')",
    "INSERT INTO input_turns(id, session, state, started_at, ended_at) VALUES('failed', ?, 'failed', 1, 2)",
    "INSERT INTO family_remote(session, member, relation, name, peer, host) VALUES(?, 'remote', 'parent', 'parent', 'peer', 'home')",
  ]
  list.each(statements, fn(sql) {
    let session = ids.seeded_uuid(sql)
    let id = ids.seeded_uuid(session)
    pair.session(source, session, source.home, [])
    protect(source, session)
    let assert Ok(_) =
      store_fixture.write(source.ledger, sql, [sqlight.text(session)])
    let assert Error(refusal.Transfer("session_busy", _)) =
      checkpoints.export(session, id, source.home, source.host, None, True)
    assert !albedo_file.is_directory(source.home <> "/transfers/" <> id)
  })
  pair.stop(source)
}
