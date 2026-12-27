//// An outer call must produce one outcome even when a hook, kernel or
//// commit fails. Only the tool step sees both sides of those boundaries.
//// A static tool exercises dispatch without booting a Python interpreter.

import albedo/agent/model_loop/tool_step.{ToolStep}
import albedo/assembly/composition/extensions
import albedo/observation/metrics_fixture
import albedo/runtime
import albedo/runtime/state
import albedo/session/session_fixture
import albedo/telemetry/metric
import albedo_model as types
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/tool
import albedo_sdk/transcript
import gleam/erlang/process
import gleam/option.{None, Some}

fn probe() -> extension.Extension {
  let probe =
    extension.Tool(
      types.Tool("probe", "test", tool.schema([], []), False),
      fn(context, _) {
        case context.call_id {
          "failed" -> Ok(extension.Output("", [], True))
          "refused" -> Error(extension.Refused("not allowed"))
          "fatal" -> Error(extension.Fatal("fatal"))
          _ -> Ok(extension.text("done"))
        }
      },
      fn(_) { None },
    )
  extension.Extension(
    "probe",
    "test",
    [],
    [
      extension.ToolPlugin(
        extension.ToolContribution(..extension.empty_tool_contribution, tools: [
          probe,
        ]),
      ),
      extension.hook_plugin(fn(_, event) {
        case event {
          hook.Calling(hook.Call("block", ..)) ->
            hook.Verdict(..hook.proceed, block: Some("block"))
          hook.Calling(hook.Call("before", ..))
          | hook.Called(hook.Call("after", ..), ..) ->
            hook.Verdict(..hook.proceed, halt: Some("stop"))
          _ -> hook.proceed
        }
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

pub fn each_accepted_call_has_one_outcome_before_commit_test() -> Nil {
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config([probe()], ["probe"]),
    )
  use <- albedo_protect.finally(after: fn() { runtime.stop(host) })
  session_fixture.initialise(host)
  session_fixture.create(host, "s", "/tmp")
  let assert Ok(prepared) = runtime.prepare_session(host, "s", "/tmp")
  let session =
    state.Session(
      prepared.id,
      prepared.cwd,
      process.self(),
      prepared.owner,
      prepared.composition,
      prepared.instructions,
      prepared.context,
      state.Resumed,
      prepared.compaction_policy,
    )
  use registry <- metrics_fixture.record()
  let count = metrics_fixture.value(registry, _)
  let waits = fn() { metrics_fixture.samples(registry, metric.ToolWait) }
  let step =
    ToolStep(
      host:,
      prepared:,
      acquire: fn() { Ok(session) },
      images: types.any_images,
      generation: "gen",
      run_id: "run",
      progress_running: fn(_, _, _, id, _) { id != "cancelled" },
      progress_finish: fn(_) { Nil },
      commit: fn(inputs, _, _, _, _) {
        let assert [input] = inputs
        let source = Some(transcript.SourceRef("s", 1))
        Ok([transcript.Entry(input, None, None, None, source, None, True)])
      },
      publish: fn(_) { True },
    )
  let run = fn(step, id, name) {
    tool_step.run(step, "run", 1, 1, 0, types.ToolCall(id, name, "{}"), 0)
  }
  let assert Error(_) = run(step, "cancelled", "files.read")
  assert count(metric.ToolStarted) == 0
  let assert Ok(_) = run(step, "ok", "probe")
  assert count(metric.ToolSucceeded) == 1
  let assert Ok(_) = run(step, "block", "files.read")
  assert count(metric.ToolRewritten) == 1
  assert count(metric.ToolBlocked) == 1
  let unavailable = ToolStep(..step, acquire: fn() { Error("no kernel") })
  let assert Ok(_) = run(unavailable, "offline", "probe")
  assert count(metric.ToolUnavailable) == 1
  let assert Ok(_) = run(step, "missing", "not-a-binding")
  assert count(metric.ToolUnknown) == 1
  let assert Ok(_) = run(step, "refused", "probe")
  assert count(metric.ToolRefused) == 1
  let assert Ok(_) = run(step, "failed", "probe")
  assert count(metric.ToolFailed) == 1
  let assert Error(_) = run(step, "before", "probe")
  let assert Error(_) = run(step, "fatal", "probe")
  assert count(metric.ToolAborted) == 2
  let assert Error(_) = run(step, "after", "probe")
  assert count(metric.ToolSucceeded) == 2
  let broken =
    ToolStep(..step, commit: fn(_, _, _, _, _) { Error("write failed") })
  let assert Error("write failed") = run(broken, "write", "probe")
  let malformed =
    ToolStep(..step, commit: fn(_, _, _, _, _) {
      assert count(metric.ToolSucceeded) == 4
      assert waits() == 11
      Ok([])
    })
  let assert Error(_) = run(malformed, "missing row", "probe")
  assert count(metric.ToolCommitFailed) == 2
  assert count(metric.ToolAborted) == 2
  assert count(metric.ToolStarted) == 11
  assert count(metric.ToolRewritten) == 1
}
