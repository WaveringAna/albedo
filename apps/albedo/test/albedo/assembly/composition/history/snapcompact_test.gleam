//// Pure archive bounds and portable compaction cursors guard edge cases
//// that require unrealistic provider history sizes or projections in E2E.
//// Frames fitting a provider's edge needs a provider that declares one, and
//// the E2E fake provider declares none. Escape and scalar boundaries are
//// asserted directly because rendered images cannot prove byte integrity.

import albedo/assembly/composition/tool_step_support as tool_step
import albedo_ext_snapcompact/extension as snapcompact
import albedo_model as types
import albedo_model/size
import albedo_rolling/tail
import albedo_sdk/compaction
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import gleeunit/should

pub fn a_full_frame_renders_inside_the_provider_edge_test() -> Nil {
  let limits =
    types.ImageLimits(
      max_edge: 1000,
      max_images: None,
      vision: types.default_vision,
      media: [],
      frame_rate: False,
      clip_budget: types.request_clip_budget,
      max_clip_bytes: types.max_clip_bytes,
      fidelity: types.full_fidelity,
    )
  use model <- list.each(["gemini-3-pro", "gpt-5", "claude-opus-5-5"])
  let shape =
    snapcompact.fit(
      snapcompact.shape(case model {
        "gemini-3-pro" -> types.GeminiGeometry
        "gpt-5" -> types.OpenaiGeometry
        _ -> types.AnthropicGeometry
      }),
      limits,
    )
  let assert [page, ..] =
    snapcompact.paginate(shape, string.repeat("x\u{2588}", 100_000))
  let assert Ok(#(width, height, _)) =
    snapcompact.render_frame_test(page, shape.advance, shape.pitch, shape.width)
  { width <= 1000 && height <= 1000 } |> should.be_true
}

/// Rows sized as a provider-less session sizes them.
fn sizing() -> compaction.Sizing {
  compaction.estimated_sizing(size.Route("", "model", size.by_bytes), "", [])
}

pub fn split_tail_keeps_whole_units_within_budget_test() -> Nil {
  let history = [
    types.User("first"),
    types.Assistant("a1"),
    types.ToolOutput("t1", "o1", []),
    types.User("second"),
    types.Assistant("a2"),
    types.User("third"),
  ]
  // A one-token budget still keeps the newest unit.
  compaction.split_sized_tail(history, 1, sizing())
  |> should.equal(#(list.take(history, 5), [types.User("third")]))
  // A single unit is never split.
  compaction.split_sized_tail(
    [types.User("only"), types.Assistant("a")],
    1,
    sizing(),
  )
  |> should.equal(#([], [types.User("only"), types.Assistant("a")]))
}

pub fn split_tail_never_orphans_a_tool_output_test() -> Nil {
  let history = [
    types.User("first"),
    types.User("second"),
    types.Assistant("calling"),
    types.ToolOutput("t9", "result", []),
    types.User("third"),
  ]
  let #(evicted, tail) = compaction.split_sized_tail(history, 1, sizing())
  evicted |> list.last |> should.equal(Ok(types.ToolOutput("t9", "result", [])))
  tail |> should.equal([types.User("third")])
}

pub fn cut_resumes_across_projection_changes_test() -> Nil {
  let prefix = [types.User("one"), types.Assistant("a"), types.User("two")]
  let cut = compaction.cut_of(prefix)
  cut.users |> should.equal(2)
  // Another provider merges or drops assistant output; users stay put.
  let other = [types.User("one"), types.User("two"), types.Assistant("b")]
  let assert Ok(#(evicted, rest)) =
    compaction.resume(list.append(other, [types.User("three")]), cut)
  evicted |> should.equal(other)
  rest |> should.equal([types.User("three")])
  // A rewritten user message no longer matches.
  compaction.resume(
    [types.User("uno"), types.User("two"), types.User("three")],
    cut,
  )
  |> should.equal(Error(Nil))
  // No user message left after the cut: nothing to resume into.
  compaction.resume(prefix, cut) |> should.equal(Error(Nil))

  let task = types.User("a task too big for one token")
  let reasoning =
    replay(types.Responses, "{\"type\":\"reasoning\",\"id\":\"rs_1\"}")
  let calls = [tool_step.call("a"), tool_step.call("b")]
  let a = types.ToolOutput("a", "one", [])
  let b = types.ToolOutput("b", "two", [])
  let last = [reasoning, ..tool_step.step("c", 500)]
  let history = fn(results) {
    list.flatten([[task, reasoning], calls, results, last])
    |> compaction.unsourced
  }
  let interrupted = history([a])
  assert compaction.row_inputs(tail.split(interrupted, 1, sizing()).rest)
    == last
  let late = list.append(interrupted, compaction.unsourced([b]))
  assert tail.split(late, 1, sizing()).evicted == []
  let split = tail.split(history([a, b]), 1, sizing())
  assert compaction.row_inputs(split.rest) == last
  let cut = tail.cut_of(split.evicted, split, sizing())
  assert tail.task(cut, split.evicted) == []
  let projected =
    list.flatten([[task], calls, [a, b], last]) |> compaction.unsourced
  let assert Ok(#(_, rest)) = tail.resume(projected, cut)
  assert compaction.row_inputs(rest) == last
  assert tail.resume(history([b, a]), cut) == Error(Nil)
}

fn replay(protocol: types.Protocol, body: String) -> types.Input {
  let assert Ok(item) = json.parse(body, types.replay_decoder(protocol))
  types.Replay(item)
}

pub fn responses_items_render_as_text_and_calls_without_reasoning_test() -> Nil {
  let archive =
    snapcompact.normalize([
      replay(
        types.Responses,
        "{\"type\":\"reasoning\",\"id\":\"rs_1\",\"encrypted_content\":\"OPAQUEBLOB\"}",
      ),
      replay(
        types.Responses,
        "{\"type\":\"message\",\"role\":\"assistant\",\"content\":[{\"type\":\"output_text\",\"text\":\"checking\"}]}",
      ),
      replay(
        types.Responses,
        "{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"python\",\"arguments\":\"{\\\"code\\\":\\\"print(1)\\\"}\"}",
      ),
    ])
  string.contains(archive, "OPAQUEBLOB") |> should.be_false
  string.contains(archive, "¶turn:") |> should.be_false
  string.contains(archive, "¶ai: checking") |> should.be_true
  string.contains(archive, "→ python(code = print(1))") |> should.be_true
}

pub fn evicted_capability_notes_do_not_reach_the_archive_test() -> Nil {
  let archive =
    snapcompact.normalize([
      types.User(
        "<system-note origin=\"capabilities changed\">old catalog</system-note>",
      ),
      types.User(
        "<system-note origin=\"python kernel\">kept note</system-note>",
      ),
      types.User("real question"),
    ])
  string.contains(archive, "old catalog") |> should.be_false
  string.contains(archive, "kept note") |> should.be_true
  string.contains(archive, "real question") |> should.be_true
}
