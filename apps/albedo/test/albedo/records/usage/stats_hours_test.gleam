//// The hourly activity counts `GET /stats` reads, compared with a model that
//// counts the rows the contract names. Some of each case's rows exist before
//// the upgrade and are backfilled, the rest arrive after it through the
//// triggers, so the property catches a backfill and a trigger that disagree,
//// a row counted twice, a message typed in an agent's session counted as the
//// person's, a row a fork copied from before its session was created counted
//// again, an imported session's work counted as done here, a turn's ending
//// counted at insert and again at its update, and an hour bucketed wrongly.
//// The backfill runs in small chunks between the later writes and across
//// restarts, so a trigger that counts a row the backfill still has to reach,
//// or a chunk that counts a row twice, shows up too.

import albedo/records/storage/migrations/stats_hours
import albedo/runtime
import albedo/session/registry
import albedo/support/store_fixture
import albedo_clock
import albedo_model as types
import albedo_property
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck
import sqlight

const hour_ms = 3_600_000

/// An hour's start, in October 2026.
const base_ms = 1_790_002_800_000

/// What a session is: an agent's child, being imported, and the hour it was
/// created. Session 0 is always a plain session, the parent of every child.
type Session {
  Session(child: Bool, importing: Bool, created: Int, cwd: String)
}

type Op {
  Said(session: Int, hour: Int, shown: Bool)
  Stop(session: Int, hour: Int)
  Note(session: Int, hour: Int)
  Thought(session: Int, hour: Int, ms: Int)
  Call(session: Int, hour: Int, name: String)
  Turn(session: Int, hour: Int, state: String)
  Finish(turn: Int, state: String)
  Cell(session: Int, hour: Int)
}

/// `gathers` are the chunk sizes the backfill takes between the writes after
/// the upgrade, 0 for none, and `restart_at` the write before which the
/// daemon starts again.
type Case {
  Case(
    sessions: List(Session),
    ops: List(Op),
    upgrade_at: Int,
    gathers: List(Int),
    restart_at: Int,
  )
}

fn pick(values: List(a)) -> qcheck.Generator(a) {
  let assert [first, ..rest] = list.map(values, qcheck.return)
  qcheck.from_generators(first, rest)
}

fn session_generator() -> qcheck.Generator(Session) {
  use child <- qcheck.bind(qcheck.bool())
  use importing <- qcheck.bind(qcheck.bounded_int(0, 4))
  use created <- qcheck.bind(qcheck.bounded_int(0, 6))
  use cwd <- qcheck.map(pick(["/a", "/b"]))
  Session(child, importing == 0, created, cwd)
}

fn op_generator(sessions: Int) -> qcheck.Generator(Op) {
  let session = qcheck.bounded_int(0, sessions - 1)
  let hour = qcheck.bounded_int(0, 12)
  let state =
    pick(["running", "completed", "failed", "interrupted", "abandoned"])
  qcheck.from_generators(qcheck.map3(session, hour, qcheck.bool(), Said), [
    qcheck.map2(session, hour, Stop),
    qcheck.map2(session, hour, Note),
    qcheck.map3(session, hour, qcheck.bounded_int(1, 900), Thought),
    qcheck.map3(session, hour, pick(["python", "web_search"]), Call),
    qcheck.map3(session, hour, state, Turn),
    qcheck.map2(qcheck.bounded_int(0, 8), state, Finish),
    qcheck.map2(session, hour, Cell),
  ])
}

fn case_generator() -> qcheck.Generator(Case) {
  use sessions <- qcheck.bind(qcheck.generic_list(
    session_generator(),
    qcheck.bounded_int(1, 4),
  ))
  // The first session is the parent of every child.
  let sessions = case sessions {
    [first, ..rest] -> [
      Session(..first, child: False, importing: False),
      ..rest
    ]
    [] -> []
  }
  let count = list.length(sessions)
  use ops <- qcheck.bind(qcheck.generic_list(
    op_generator(count),
    qcheck.bounded_int(0, 30),
  ))
  use upgrade_at <- qcheck.bind(qcheck.bounded_int(0, list.length(ops)))
  use gathers <- qcheck.bind(qcheck.generic_list(
    qcheck.bounded_int(0, 3),
    qcheck.bounded_int(0, 30),
  ))
  use restart_at <- qcheck.map(qcheck.bounded_int(0, list.length(ops)))
  Case(sessions, ops, upgrade_at, gathers, restart_at)
}

// The model ------------------------------------------------------------------

type Key =
  #(Int, String, String)

fn at(sessions: List(Session), index: Int) -> Session {
  let assert Ok(session) = list.drop(sessions, index) |> list.first
  session
}

/// A row's time: some minutes into its hour, so bucketing has work to do.
fn stamp(hour: Int) -> Int {
  base_ms + hour * hour_ms + { hour * 7 % 60 } * 60_000
}

fn bucket(hour: Int) -> Int {
  base_ms + hour * hour_ms
}

/// The counts the contract promises: a row counts when its session is not
/// being imported and the row is no older than the session; typed messages
/// and stops only in sessions without a parent.
fn model(case_: Case) -> Dict(Key, Int) {
  let created =
    list.fold(case_.sessions, dict.new(), fn(counts, session) {
      add(
        counts,
        !session.importing,
        #(bucket(session.created), "session", session.cwd),
        1,
      )
    })
  let counts =
    list.fold(case_.ops, created, fn(counts, op) {
      count_op(case_.sessions, counts, op)
    })
  list.fold(final_turns(case_.ops), counts, fn(counts, turn) {
    let #(s, hour, state) = turn
    let counted = !at(case_.sessions, s).importing
    counts
    |> add(counted, #(bucket(hour), "turn", ""), 1)
    |> add(counted && state != "running", #(bucket(hour), "ended", state), 1)
  })
}

fn add(
  counts: Dict(Key, Int),
  when: Bool,
  key: Key,
  by: Int,
) -> Dict(Key, Int) {
  case when {
    True -> dict.upsert(counts, key, fn(count) { option.unwrap(count, 0) + by })
    False -> counts
  }
}

fn count_op(
  sessions: List(Session),
  counts: Dict(Key, Int),
  op: Op,
) -> Dict(Key, Int) {
  let here = fn(index, hour) {
    let session = at(sessions, index)
    !session.importing && stamp(hour) >= stamp(session.created)
  }
  let person = fn(index, hour) {
    here(index, hour) && !at(sessions, index).child
  }
  case op {
    Said(s, hour, shown) ->
      add(counts, !shown && person(s, hour), #(bucket(hour), "typed", ""), 1)
    Stop(s, hour) ->
      add(counts, person(s, hour), #(bucket(hour), "stop", ""), 1)
    Thought(s, hour, ms) ->
      add(counts, here(s, hour), #(bucket(hour), "thought", ""), ms)
    Call(s, hour, name) ->
      add(counts, here(s, hour), #(bucket(hour), "tool", name), 1)
    Cell(s, hour) ->
      add(counts, !at(sessions, s).importing, #(bucket(hour), "cell", ""), 1)
    Note(..) | Turn(..) | Finish(..) -> counts
  }
}

/// Each turn's session, hour and last state: a `Finish` moves only a running
/// turn that already exists.
fn final_turns(ops: List(Op)) -> List(#(Int, Int, String)) {
  list.fold(ops, [], fn(turns, op) {
    case op {
      Turn(s, hour, state) -> list.append(turns, [#(s, hour, state)])
      Finish(turn, state) ->
        list.index_map(turns, fn(entry, index) {
          case index == turn && entry.2 == "running" {
            True -> #(entry.0, entry.1, state)
            False -> entry
          }
        })
      _ -> turns
    }
  })
}

// Applying a case ------------------------------------------------------------

fn session_id(index: Int) -> String {
  "s" <> int.to_string(index)
}

fn write(ledger: store.Store, sql: String, values: List(sqlight.Value)) -> Nil {
  let assert Ok(Nil) = store_fixture.write(ledger, sql, values)
  Nil
}

fn reset(ledger: store.Store) -> Nil {
  list.each(
    [
      "DROP TRIGGER IF EXISTS transcript_stats",
      "DROP TRIGGER IF EXISTS transcript_calls_stats",
      "DROP TRIGGER IF EXISTS input_turns_stats",
      "DROP TRIGGER IF EXISTS input_turns_ended_stats",
      "DROP TRIGGER IF EXISTS cells_stats",
      "DROP TRIGGER IF EXISTS sessions_stats",
      "DELETE FROM transcript_calls",
      "DELETE FROM transcript",
      "DELETE FROM input_turns",
      "DELETE FROM cells",
      "DELETE FROM session_family",
      "DELETE FROM sessions",
      "DELETE FROM stats_hours",
      "DELETE FROM stats_backfill",
    ],
    write(ledger, _, []),
  )
}

fn create(ledger: store.Store, index: Int, session: Session) -> Nil {
  write(
    ledger,
    "INSERT INTO sessions(id,cwd,model,protocol,stage,created_at) VALUES(?,?,'m','responses',?,?)",
    [
      sqlight.text(session_id(index)),
      sqlight.text(session.cwd),
      sqlight.text(case session.importing {
        True -> "importing"
        False -> "idle"
      }),
      sqlight.int(stamp(session.created)),
    ],
  )
  case session.child {
    True ->
      write(
        ledger,
        "INSERT INTO session_family(session,parent,name,depth,created_at) VALUES(?,'s0',?,1,?)",
        [
          sqlight.text(session_id(index)),
          sqlight.text("child" <> int.to_string(index)),
          sqlight.int(stamp(session.created)),
        ],
      )
    False -> Nil
  }
}

fn row(
  ledger: store.Store,
  session: Int,
  hour: Int,
  class: String,
  kind: Option(String),
  thought: Option(Int),
) -> Nil {
  write(
    ledger,
    "INSERT INTO transcript(session,payload,timestamp,row_class,row_kind,thought_ms) VALUES(?,?,?,?,?,?)",
    [
      sqlight.text(session_id(session)),
      sqlight.blob(transcript_codec.pack(types.User("row"))),
      sqlight.int(stamp(hour)),
      sqlight.text(class),
      sqlight.nullable(sqlight.text, kind),
      sqlight.nullable(sqlight.int, thought),
    ],
  )
}

fn apply(ledger: store.Store, op: Op, turns: Int) -> Int {
  case op {
    Said(s, hour, shown) -> {
      let shown = case shown {
        True -> "\"[scheduled #1] check\""
        False -> "null"
      }
      row(
        ledger,
        s,
        hour,
        "user",
        Some("{\"kind\":\"said\",\"shown\":" <> shown <> "}"),
        None,
      )
      turns
    }
    Stop(s, hour) -> {
      row(
        ledger,
        s,
        hour,
        "user",
        Some(
          "{\"kind\":\"note\",\"origin\":\"note\",\"body\":\"The user stopped this response here. A call to python was still being written and did not run.\"}",
        ),
        None,
      )
      turns
    }
    Note(s, hour) -> {
      row(
        ledger,
        s,
        hour,
        "user",
        Some(
          "{\"kind\":\"note\",\"origin\":\"agents\",\"body\":\"You have not answered your parent yet.\"}",
        ),
        None,
      )
      turns
    }
    Thought(s, hour, ms) -> {
      row(ledger, s, hour, "other", None, Some(ms))
      turns
    }
    Call(s, hour, name) -> {
      row(ledger, s, hour, "other", None, None)
      write(
        ledger,
        "INSERT INTO transcript_calls(session,call_id,seq,name,call_index,arguments_bytes) SELECT ?,'call',MAX(seq),?,0,2 FROM transcript",
        [sqlight.text(session_id(s)), sqlight.text(name)],
      )
      turns
    }
    Turn(s, hour, state) -> {
      write(
        ledger,
        "INSERT INTO input_turns(id,session,state,started_at) VALUES(?,?,?,?)",
        [
          sqlight.text("t" <> int.to_string(turns)),
          sqlight.text(session_id(s)),
          sqlight.text(state),
          sqlight.int(stamp(hour)),
        ],
      )
      turns + 1
    }
    Finish(turn, state) -> {
      write(
        ledger,
        "UPDATE input_turns SET state=? WHERE id=? AND state='running'",
        [sqlight.text(state), sqlight.text("t" <> int.to_string(turn))],
      )
      turns
    }
    Cell(s, hour) -> {
      write(
        ledger,
        "INSERT INTO cells(id,session,source,status,created_at) VALUES(?,?,'1','saved',?)",
        [
          sqlight.text("c" <> int.to_string(albedo_clock.monotonic_us())),
          sqlight.text(session_id(s)),
          sqlight.text(albedo_clock.format_rfc3339(stamp(hour))),
        ],
      )
      turns
    }
  }
}

fn counted(ledger: store.Store) -> Dict(Key, Int) {
  let assert Ok(rows) =
    store_fixture.read(
      ledger,
      "SELECT hour_ms,kind,name,count FROM stats_hours",
      [],
      {
        use hour <- decode.field(0, decode.int)
        use kind <- decode.field(1, decode.string)
        use name <- decode.field(2, decode.string)
        use count <- decode.field(3, decode.int)
        decode.success(#(#(hour, kind, name), count))
      },
    )
  dict.from_list(rows)
}

/// Runs the backfill to its end in chunks of two rows, as a restart would.
fn gather_all(ledger: store.Store) -> Nil {
  case stats_hours.gather(ledger, fn(_) { 2 }) {
    Ok(Some(_)) -> gather_all(ledger)
    Ok(None) -> {
      let assert Ok(None) = store.query(ledger, stats_hours.progress)
      Nil
    }
    Error(reason) -> panic as reason
  }
}

fn run_case(ledger: store.Store, case_: Case) -> Nil {
  reset(ledger)
  list.index_map(case_.sessions, fn(session, index) { #(index, session) })
  |> list.each(fn(entry) {
    // Sessions after the first arrive after the upgrade, when it comes first.
    case entry.0 > 0 && case_.upgrade_at == 0 {
      True -> Nil
      False -> create(ledger, entry.0, entry.1)
    }
  })
  let #(before, after) = list.split(case_.ops, case_.upgrade_at)
  let turns = list.fold(before, 0, fn(turns, op) { apply(ledger, op, turns) })
  let assert Ok(Nil) = stats_hours.run(ledger)
  // Running it again adds nothing.
  let assert Ok(Nil) = stats_hours.run(ledger)
  case case_.upgrade_at {
    0 ->
      list.index_map(case_.sessions, fn(session, index) { #(index, session) })
      |> list.each(fn(entry) {
        case entry.0 > 0 {
          True -> create(ledger, entry.0, entry.1)
          False -> Nil
        }
      })
    _ -> Nil
  }
  let _turns =
    list.index_fold(after, turns, fn(turns, op, index) {
      case index + case_.upgrade_at == case_.restart_at {
        True -> {
          let assert Ok(Nil) = stats_hours.run(ledger)
          Nil
        }
        False -> Nil
      }
      case list.drop(case_.gathers, index) {
        [rows, ..] if rows > 0 -> {
          let assert Ok(_) = stats_hours.gather(ledger, fn(_) { rows })
          Nil
        }
        _ -> Nil
      }
      apply(ledger, op, turns)
    })
  gather_all(ledger)
  let expected = model(case_)
  let actual = counted(ledger)
  case actual == expected {
    True -> Nil
    False ->
      panic as {
        "stats_hours "
        <> string.inspect(dict.to_list(actual))
        <> " expected "
        <> string.inspect(dict.to_list(expected))
      }
  }
}

/// Its store writes can outlast eunit's default limit on a loaded CI disk.
pub fn the_hourly_counts_match_the_rows_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  let assert Ok(host) = runtime.start(":memory:")
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  {
    use case_ <- albedo_property.run(60, case_generator())
    run_case(ledger, case_)
  }
  runtime.stop(host)
}

/// A history written before the upgrade, and writes that follow it.
fn fixed_case() -> Case {
  Case(
    sessions: [Session(False, False, 0, "/a"), Session(True, False, 1, "/b")],
    ops: [
      Said(0, 1, False),
      Thought(0, 2, 100),
      Call(0, 3, "python"),
      Turn(1, 5, "completed"),
      Turn(0, 4, "running"),
      Cell(0, 6),
      Stop(0, 7),
      Said(1, 8, False),
      // The running turn waits for the backfill when it ends.
      Finish(1, "failed"),
      Said(0, 9, False),
      Turn(0, 10, "completed"),
    ],
    upgrade_at: 8,
    gathers: [],
    restart_at: 0,
  )
}

/// Writes the case's sessions and its rows from before the upgrade, then
/// upgrades, and returns the writes that follow.
fn upgrade(ledger: store.Store, case_: Case) -> #(List(Op), Int) {
  reset(ledger)
  list.index_map(case_.sessions, fn(session, index) {
    create(ledger, index, session)
  })
  let #(before, after) = list.split(case_.ops, case_.upgrade_at)
  let turns = list.fold(before, 0, fn(turns, op) { apply(ledger, op, turns) })
  let assert Ok(Nil) = stats_hours.run(ledger)
  #(after, turns)
}

fn with_core(body: fn(store.Store) -> Nil) -> Nil {
  let assert Ok(host) = runtime.start(":memory:")
  let ledger = runtime.ledger(host)
  let assert Ok(_) = registry.initialise_core(ledger)
  body(ledger)
  runtime.stop(host)
}

/// A chunk that fails rolls back whole, so a crash between chunks or inside
/// one loses no row and counts none twice once the next start resumes.
pub fn a_crash_mid_backfill_resumes_without_counting_twice_test() -> Nil {
  use ledger <- with_core
  let case_ = fixed_case()
  let #(after, turns) = upgrade(ledger, case_)
  let assert Ok(Some(gathering)) = store.query(ledger, stats_hours.progress)
  assert gathering.done == 0 && gathering.total > 0
  let assert Ok(Some(_)) = stats_hours.gather(ledger, fn(_) { 1 })
  let partial = counted(ledger)
  write(
    ledger,
    "CREATE TRIGGER crash BEFORE UPDATE ON stats_backfill BEGIN SELECT RAISE(ABORT, 'crash'); END",
    [],
  )
  let assert Error(_) = stats_hours.gather(ledger, fn(_) { 2 })
  assert counted(ledger) == partial
  let assert Ok(Some(after_crash)) = store.query(ledger, stats_hours.progress)
  assert after_crash.done == 1
  write(ledger, "DROP TRIGGER crash", [])
  // The next start finds the backfill where the last chunk left it.
  let assert Ok(Nil) = stats_hours.run(ledger)
  let _turns =
    list.fold(after, turns, fn(turns, op) { apply(ledger, op, turns) })
  gather_all(ledger)
  assert counted(ledger) == model(case_)
}

/// A home an older build backfilled in one blocking transaction has
/// unguarded triggers and no watermarks. It is whole: nothing waits, and the
/// guarded triggers that replace the old ones count what follows once.
pub fn a_home_backfilled_by_an_older_build_stays_whole_test() -> Nil {
  use ledger <- with_core
  let case_ = fixed_case()
  let #(after, turns) = upgrade(ledger, case_)
  gather_all(ledger)
  let whole = counted(ledger)
  list.each(
    [
      "DELETE FROM stats_backfill",
      "DROP TRIGGER transcript_stats",
      "CREATE TRIGGER transcript_stats AFTER INSERT ON transcript WHEN 0 BEGIN SELECT 1; END",
    ],
    write(ledger, _, []),
  )
  let assert Ok(Nil) = stats_hours.run(ledger)
  let assert Ok(None) = store.query(ledger, stats_hours.progress)
  let assert Ok(None) = stats_hours.gather(ledger, fn(_) { 100 })
  assert counted(ledger) == whole
  let _turns =
    list.fold(after, turns, fn(turns, op) { apply(ledger, op, turns) })
  assert counted(ledger) == model(case_)
}
