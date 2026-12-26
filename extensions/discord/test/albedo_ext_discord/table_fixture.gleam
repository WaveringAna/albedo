//// Core table operations fail unless a test supplies an implementation.

import albedo_sdk/core_tables

pub fn unavailable() -> core_tables.Tables {
  core_tables.Tables(
    sessions: core_tables.Sessions(
      names: unused_two,
      summaries: unused_two,
      find: unused_two,
      all: unused_one,
      occupied: unused_two,
      standing: unused_two,
      importing: unused_two,
      info: unused_two,
      listing: unused_four,
      acp_marker: unused_two,
      context_use: unused_two,
      prompts_metadata: unused_two,
      prompt_snapshot: unused_two,
      assistant_name: unused_two,
      agent_snapshots: unused_two,
      counts_by_cwd: unused_two,
      in_origins: unused_two,
    ),
    family: core_tables.Family(
      member: unused_two,
      children: unused_two,
      named: unused_three,
      address: unused_two,
      remote: unused_three,
      started_by: unused_two,
      role: unused_two,
      set_role: unused_three,
      verifier: unused_two,
      set_verifier: unused_three,
      peer_closed: unused_two,
    ),
    transcript: core_tables.Transcript(
      snapshot: unused_two,
      source_stats: unused_three,
      latest_user_seq: unused_four,
      rows_before: unused_three,
      seqs: unused_four,
      span: unused_three,
      image_fits: unused_four,
      sources: unused_five,
      conversation_page: unused_four,
      user_payload: unused_three,
      uploads: unused_four,
      newest: unused_three,
      bounds: unused_two,
      window: unused_two,
      candidates: unused_three,
      holding: unused_four,
      payloads: unused_four,
    ),
    mail: core_tables.Mail(
      statuses: unused_two,
      queued: unused_two,
      filed: unused_five,
      unfiled_recipients: unused_two,
      file: unused_three,
      requested: unused_two,
      open_counts: unused_two,
    ),
    images: core_tables.Images(payload: unused_two, insert: unused_two),
    requests: core_tables.Requests(last_turn: unused_two, outputs: unused_three),
    trace: core_tables.untraced(),
    transfers: core_tables.Transfers(occurrence: unused_four),
  )
}

fn unused_one(_a: a) -> Result(value, String) {
  Error("unused")
}

fn unused_two(_a: a, _b: b) -> Result(value, String) {
  Error("unused")
}

fn unused_three(_a: a, _b: b, _c: c) -> Result(value, String) {
  Error("unused")
}

fn unused_four(_a: a, _b: b, _c: c, _d: d) -> Result(value, String) {
  Error("unused")
}

fn unused_five(_a: a, _b: b, _c: c, _d: d, _e: e) -> Result(value, String) {
  Error("unused")
}
