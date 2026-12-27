//// Which owned resources a runtime keeps across preparations, resets, forgets,
//// failed adoptions, cancellations, and reload generation changes, checked
//// against a model of retained compositions.
////
//// Defects: a reset that closes a composition it should keep, or a forget
//// that leaves one running; a preparation that composes again (a second
//// resource) for a session the runtime still holds, or reuses one a forget
//// closed; a failed adoption or cancelled preparation that leaks worker
//// resources; a reload generation change that leaves the previous generation
//// running or drops the surviving generation after a failed reload; a stop
//// that leaves a resource running. The resource is the real worker helper an
//// owned extension starts, so "alive" is the process itself.
//// `runtime_ownership_test` keeps the kill points a sequence cannot reach.

import albedo/assembly/composition/extensions
import albedo/assembly/composition/selection
import albedo/runtime
import albedo/runtime/admission
import albedo/runtime/ownership_support
import albedo/runtime/state as runtime_state
import albedo/session/session_fixture
import albedo/support/scratch
import albedo_property
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/tool
import albedo_sdk/worker
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import qcheck.{type Generator}

type Op {
  Prepare(session: Int)
  Reset(session: Int)
  Forget(session: Int)
  ReloadExtra(session: Int, enabled: Bool)
  ReloadRefuser(session: Int, enabled: Bool)
}

type SessionModel {
  SessionModel(
    extra_enabled: Bool,
    refuser_enabled: Bool,
    loaded: Option(List(Pid)),
  )
}

type WorkerNote {
  WorkerStarted(label: String, preparer: Pid, resource: Pid)
}

fn ops_generator() -> Generator(List(Op)) {
  let session = qcheck.bounded_int(0, 1)
  albedo_property.sequence(
    [
      #(4, qcheck.map(session, Prepare)),
      #(2, qcheck.map(session, Reset)),
      #(2, qcheck.map(session, Forget)),
      #(3, qcheck.map2(session, qcheck.bool(), ReloadExtra)),
      #(2, qcheck.map2(session, qcheck.bool(), ReloadRefuser)),
    ],
    2,
    12,
  )
}

fn session_id(n: Int) -> String {
  "owned-session-" <> int.to_string(n)
}

/// An owned extension: each composition starts one worker and reports it.
fn owned(
  label: String,
  notes: Subject(WorkerNote),
  gate: Option(Subject(Nil)),
) -> extension.Extension {
  extension.Extension(
    label,
    "an owned resource per composition",
    [],
    [
      extension.OwnedManagedPlugin(fn(preparation) {
        use started <- result.map(
          worker.start(preparation.owner, serve, 5000)
          |> result.replace_error("the owned worker did not start"),
        )
        let assert Ok(resource) = process.subject_owner(started.inbox)
        process.send(notes, WorkerStarted(label, process.self(), resource))
        case gate {
          Some(release) -> ownership_support.await_gate(release)
          None -> Nil
        }
        Some(extension.owned(
          extension.Managed(..extension.empty(), tools: [
            tool.text(
              label,
              "answers",
              False,
              [],
              [],
              decode.success(Nil),
              "usage",
              fn(_, _) { Ok("answered") },
            ),
          ]),
          started.adopt,
          started.close,
        ))
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// An owned extension whose worker starts cleanly and then refuses adoption,
/// forcing preparation or reload settlement to close every worker started in
/// that failed generation.
fn refuser_owned(notes: Subject(WorkerNote)) -> extension.Extension {
  extension.Extension(
    "owned-refuser",
    "an owned resource that refuses adoption",
    [],
    [
      extension.OwnedManagedPlugin(fn(preparation) {
        use started <- result.map(
          worker.start(preparation.owner, serve, 5000)
          |> result.replace_error("the refuser worker did not start"),
        )
        let assert Ok(resource) = process.subject_owner(started.inbox)
        process.send(
          notes,
          WorkerStarted("owned-refuser", process.self(), resource),
        )
        Some(extension.owned(
          extension.empty(),
          fn() { Error("adoption refused") },
          started.close,
        ))
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn serve(running: worker.Running(Nil)) -> Nil {
  case worker.receive(running) {
    Ok(_) -> serve(running)
    Error(Nil) -> Nil
  }
}

fn await_down(pid: Pid) -> Bool {
  let monitor = process.monitor(pid)
  let down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(10_000)
  down == Ok(Nil)
}

fn initial_session() -> SessionModel {
  SessionModel(extra_enabled: False, refuser_enabled: False, loaded: None)
}

fn session_state(model: Dict(Int, SessionModel), s: Int) -> SessionModel {
  dict.get(model, s) |> result.unwrap(initial_session())
}

fn expected_labels(session: SessionModel) -> List(String) {
  let base = ["owned-model"]
  let with_extra = case session.extra_enabled {
    True -> list.append(base, ["owned-extra"])
    False -> base
  }
  case session.refuser_enabled {
    True -> list.append(with_extra, ["owned-refuser"])
    False -> with_extra
  }
}

fn collect_started(notes: Subject(WorkerNote), count: Int) -> List(Pid) {
  int.range(0, count, [], fn(acc, _) {
    let assert Ok(WorkerStarted(_, _, resource)) =
      process.receive(notes, 10_000)
    [resource, ..acc]
  })
  |> list.reverse
}

fn assert_all_down(pids: List(Pid), reason: String) -> Nil {
  list.each(pids, fn(pid) {
    assert await_down(pid) as reason
  })
}

fn assert_retained_alive(model: Dict(Int, SessionModel), op: Op) -> Nil {
  dict.each(model, fn(_, session) {
    case session.loaded {
      Some(resources) ->
        list.each(resources, fn(resource) {
          assert process.is_alive(resource)
            as { "a retained resource ended after " <> string.inspect(op) }
        })
      None -> Nil
    }
  })
}

fn run_prepare(
  host: runtime.Runtime,
  workspace: String,
  notes: Subject(WorkerNote),
  session: SessionModel,
  s: Int,
  ops: List(Op),
) -> SessionModel {
  let outcome = runtime.prepare_session(host, session_id(s), workspace)
  case session.loaded {
    Some(_) -> {
      let assert Ok(_) = outcome
      session
    }
    None -> {
      let expected = expected_labels(session)
      let started = collect_started(notes, list.length(expected))
      case session.refuser_enabled {
        True -> {
          let assert Error(_) = outcome
          assert_all_down(
            started,
            "failed preparation left a resource after " <> string.inspect(ops),
          )
          SessionModel(..session, loaded: None)
        }
        False -> {
          let assert Ok(_) = outcome
          SessionModel(..session, loaded: Some(started))
        }
      }
    }
  }
}

fn run_forget(
  host: runtime.Runtime,
  session: SessionModel,
  s: Int,
  ops: List(Op),
) -> SessionModel {
  runtime.forget_session(host, session_id(s))
  case session.loaded {
    Some(resources) ->
      assert_all_down(
        resources,
        "forget left a resource after " <> string.inspect(ops),
      )
    None -> Nil
  }
  SessionModel(..session, loaded: None)
}

fn run_reload(
  host: runtime.Runtime,
  workspace: String,
  notes: Subject(WorkerNote),
  session: SessionModel,
  s: Int,
  change: selection.Change,
  updated: SessionModel,
  ops: List(Op),
) -> SessionModel {
  let outcome = runtime.apply_change(host, session_id(s), workspace, change)
  let expected = expected_labels(updated)
  let started = collect_started(notes, list.length(expected))
  case updated.refuser_enabled {
    True -> {
      let assert runtime_state.ApplyFailed(None, _) = outcome
      assert_all_down(
        started,
        "failed reload left a candidate resource after " <> string.inspect(ops),
      )
      // Previously loaded generation must survive a failed reload.
      SessionModel(..updated, loaded: session.loaded)
    }
    False -> {
      let assert runtime_state.Applied(None, _, _, _) = outcome
      case session.loaded {
        Some(previous) ->
          assert_all_down(
            previous,
            "reload left a previous generation resource after "
              <> string.inspect(ops),
          )
        None -> Nil
      }
      SessionModel(..updated, loaded: Some(started))
    }
  }
}

pub fn owned_resources_follow_retained_compositions_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  use ops <- albedo_property.run(25, ops_generator())
  let workspace = scratch.directory("runtime-workspace-")
  let notes = process.new_subject()
  let assert Ok(host) =
    runtime.start_with_options(
      ":memory:",
      extensions.Config(
        [
          owned("owned-model", notes, None),
          owned("owned-extra", notes, None),
          refuser_owned(notes),
        ],
        ["owned-model"],
      ),
      runtime.Options(..runtime.default_options(), spares: 0),
    )
  let assert Ok(runtime_pid) = process.subject_owner(host.subject)
  let owner = admission.owner(host.admission)
  use <- albedo_protect.finally(after: fn() {
    let _ = albedo_protect.rescue(fn() { runtime.stop(host) })
    process.kill(runtime_pid)
    let _ = await_down(runtime_pid)
    let _ = await_down(owner)
    scratch.cleanup(workspace)
  })
  session_fixture.initialise(host)
  session_fixture.create(host, session_id(0), workspace)
  session_fixture.create(host, session_id(1), workspace)
  let final_model =
    list.fold(ops, dict.new(), fn(model, op) {
      let next = case op {
        Prepare(s) -> {
          let current = session_state(model, s)
          dict.insert(
            model,
            s,
            run_prepare(host, workspace, notes, current, s, ops),
          )
        }
        Reset(s) -> {
          runtime.reset_session(host, session_id(s))
          model
        }
        Forget(s) -> {
          let current = session_state(model, s)
          dict.insert(model, s, run_forget(host, current, s, ops))
        }
        ReloadExtra(s, enabled) -> {
          let current = session_state(model, s)
          let updated = SessionModel(..current, extra_enabled: enabled)
          dict.insert(
            model,
            s,
            run_reload(
              host,
              workspace,
              notes,
              current,
              s,
              selection.SetSession("owned-extra", enabled),
              updated,
              ops,
            ),
          )
        }
        ReloadRefuser(s, enabled) -> {
          let current = session_state(model, s)
          let updated = SessionModel(..current, refuser_enabled: enabled)
          dict.insert(
            model,
            s,
            run_reload(
              host,
              workspace,
              notes,
              current,
              s,
              selection.SetSession("owned-refuser", enabled),
              updated,
              ops,
            ),
          )
        }
      }
      // No op composes a resource the model did not expect.
      assert process.receive(notes, 0) == Error(Nil)
        as { "an extra composition after " <> string.inspect(op) }
      assert_retained_alive(next, op)
      next
    })
  runtime.stop(host)
  dict.each(final_model, fn(_, session) {
    case session.loaded {
      Some(resources) ->
        assert_all_down(
          resources,
          "runtime stop left a resource after " <> string.inspect(ops),
        )
      None -> Nil
    }
  })
}

/// Deterministic history covering cancelled preparation, failed adoption,
/// recovery into generation 1, failed reload keeping generation 1 alive,
/// reset preserving generation 1, reload into generation 2, forget, and
/// final runtime teardown.
pub fn failed_and_cancelled_preparation_histories_clean_up_and_recover_test() -> Nil {
  let workspace = scratch.directory("runtime-history-")
  let notes = process.new_subject()
  let gate = ownership_support.new_gate()
  let assert Ok(host) =
    runtime.start_with_options(
      ":memory:",
      extensions.Config(
        [
          owned("owned-model", notes, Some(gate)),
          owned("owned-extra", notes, None),
          refuser_owned(notes),
        ],
        ["owned-model"],
      ),
      runtime.Options(..runtime.default_options(), spares: 0),
    )
  let assert Ok(runtime_pid) = process.subject_owner(host.subject)
  let owner = admission.owner(host.admission)
  use <- albedo_protect.finally(after: fn() {
    process.send(gate, Nil)
    let _ = albedo_protect.rescue(fn() { runtime.stop(host) })
    process.kill(runtime_pid)
    let _ = await_down(runtime_pid)
    let _ = await_down(owner)
    scratch.cleanup(workspace)
  })
  session_fixture.initialise(host)
  let id = "history-gen"
  session_fixture.create(host, id, workspace)

  // 1. Cancelled preparation: worker and owned resource terminate cleanly.
  let cancelled_reply = process.new_subject()
  let assert Ok(ticket) =
    runtime.prepare_session_request(host, id, workspace, process.send(
      cancelled_reply,
      _,
    ))
  let assert Ok(WorkerStarted("owned-model", preparer, cancelled_resource)) =
    process.receive(notes, 10_000)
  runtime.cancel_request_ticket(ticket)
  let assert Ok(Error(_)) = process.receive(cancelled_reply, 10_000)
  assert await_down(preparer)
  assert await_down(cancelled_resource)
  ownership_support.admission_barrier(host)
  assert !list.contains(runtime.loaded_sessions(host), id)

  // Release the gate for the remaining synchronous generation transitions.
  process.send(gate, Nil)

  // 2. Failed preparation via adoption refusal cleans up all started workers.
  let assert runtime_state.ApplyFailed(None, _) =
    runtime.apply_change(
      host,
      id,
      workspace,
      selection.SetSession("owned-refuser", True),
    )
  let failed_reload_workers = collect_started(notes, 2)
  assert_all_down(failed_reload_workers, "failed initial reload leaked workers")
  let assert Error(_) = runtime.prepare_session(host, id, workspace)
  let failed_prepare_workers = collect_started(notes, 2)
  assert_all_down(failed_prepare_workers, "failed preparation leaked workers")
  assert !list.contains(runtime.loaded_sessions(host), id)

  // 3. Disable refuser -> generation 1 enters service and survives reset.
  let assert runtime_state.Applied(None, _, _, _) =
    runtime.apply_change(
      host,
      id,
      workspace,
      selection.SetSession("owned-refuser", False),
    )
  let assert [gen1_resource] = collect_started(notes, 1)
  assert process.is_alive(gen1_resource)
  runtime.reset_session(host, id)
  assert process.is_alive(gen1_resource)

  // 4. Failed reload keeps generation 1 alive and closes candidate workers.
  let assert runtime_state.ApplyFailed(None, _) =
    runtime.apply_change(
      host,
      id,
      workspace,
      selection.SetSession("owned-refuser", True),
    )
  let failed_candidate_workers = collect_started(notes, 2)
  assert_all_down(failed_candidate_workers, "failed reload leaked candidate")
  assert process.is_alive(gen1_resource)

  // 5. Successful reload into generation 2 closes generation 1.
  let assert runtime_state.Applied(None, _, _, _) =
    runtime.apply_change(
      host,
      id,
      workspace,
      selection.SetSession("owned-refuser", False),
    )
  let assert [gen2_base] = collect_started(notes, 1)
  assert await_down(gen1_resource)
  assert process.is_alive(gen2_base)
  let assert runtime_state.Applied(None, _, _, _) =
    runtime.apply_change(
      host,
      id,
      workspace,
      selection.SetSession("owned-extra", True),
    )
  let gen3_resources = collect_started(notes, 2)
  assert await_down(gen2_base)
  list.each(gen3_resources, fn(pid) {
    assert process.is_alive(pid)
  })

  // 6. Forget closes generation 3; re-prepare starts generation 4; stop closes it.
  runtime.forget_session(host, id)
  assert_all_down(gen3_resources, "forget left generation 3 running")
  let assert Ok(_) = runtime.prepare_session(host, id, workspace)
  let gen4_resources = collect_started(notes, 2)
  assert process.receive(notes, 0) == Error(Nil)
  runtime.stop(host)
  assert_all_down(gen4_resources, "stop left generation 4 running")
}
