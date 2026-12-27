//// Selected side effects and readbacks on the kernel host path. A timed-out
//// helper can still finish. Observe only, never retry or inspect parameters.

import albedo/telemetry/delivery_receipts
import albedo/telemetry/followup
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_bytes/scalars
import albedo_clock
import albedo_model as model
import albedo_process/local
import albedo_protect
import albedo_sdk/helper_trace as helper
import albedo_sdk/host
import albedo_sdk/rpc
import gleam/bool
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/json.{type Json}
import gleam/option.{type Option, None, Some}
import gleam/string

pub type Operation {
  Write(followup.Cause)
  Read(followup.Cause)
}

fn operation(method: String) -> Option(Operation) {
  case method {
    "discord.send" | "discord.dm" -> Some(Write(followup.Discord))
    "discord.history" -> Some(Read(followup.Discord))
    "agents.start" | "agents.spawn" -> Some(Write(followup.Agents))
    "agents.get" | "agents.children" | "agents.sessions" ->
      Some(Read(followup.Agents))
    _ -> None
  }
}

/// The kernel invokes the route once in its own short-lived host worker.
/// Neither a failed setup nor a failed observation may re-run a side effect.
pub fn handle(
  routes: List(host.Route),
  context: host.Context,
  method: String,
  args: Dynamic,
) -> String {
  case operation(method), metrics.delivery() {
    Some(op), Some(tables) -> {
      case albedo_protect.rescue(fn() { begin(tables, context.session, op) }) {
        Ok(observe) ->
          rpc.handle_observed(routes, context, method, args, observe)
        Error(_) -> rpc.handle(routes, context, method, args)
      }
    }
    _, _ -> rpc.handle(routes, context, method, args)
  }
}

/// The kernel driver supplies the session. A trace frame's optional side
/// channel never becomes part of the journal's public trace payload.
pub fn remember(session: String, frame: Dynamic) -> Nil {
  case metrics.delivery() {
    Some(tables) -> delivery_receipts.remember(tables.late, session, frame)
    None -> Nil
  }
}

/// Called only after the journal has authorized the session and cell.
pub fn trace(session: String, id: String, raw: Dynamic) -> Json {
  case metrics.delivery() {
    None -> model.encode_value(raw)
    Some(tables) -> delivery_receipts.read(tables.late, session, id, raw)
  }
}

/// Count only turn-ledger writes between the triggering result and the next
/// selected host call. They can include retries or unrelated background work.
pub fn request(
  session: String,
  saved: Bool,
  usage: Option(model.Usage),
) -> Nil {
  case metrics.delivery() {
    None -> Nil
    Some(tables) -> {
      let value = case saved, usage {
        False, _ -> followup.WriteFailed
        True, None -> followup.Missing
        True, Some(u) -> followup.Reported(u.input_tokens, u.output_tokens)
      }
      followup.record(
        tables.pending,
        session,
        value,
        albedo_clock.monotonic_ms(),
      )
      |> loss
    }
  }
}

fn loss(reason: Option(followup.Loss)) -> Nil {
  case reason {
    Some(reason) -> metrics.count(metric.DeliveryLost(reason))
    None -> Nil
  }
}

/// A read means a history or agent inspection request, not proof of intent,
/// successful delivery, or even that the caller inspected the same target.
fn next_call(previous: followup.Match, op: Operation) -> Nil {
  let cause = previous.cause
  let next = case op {
    Read(action) if action == cause -> metric.Check
    Write(action) if action == cause -> metric.Repeat
    _ -> metric.OtherCall
  }
  let wrote = previous.reported + previous.missing + previous.failed > 0
  metrics.count(metric.DeliveryNext(cause, next, wrote))
  case next {
    metric.Check -> {
      metrics.add(metric.DeliveryReported(cause), previous.reported)
      metrics.add(metric.DeliveryMissing(cause), previous.missing)
      metrics.add(metric.DeliveryFailed(cause), previous.failed)
      metrics.add(metric.DeliveryInput(cause), previous.input)
      metrics.add(metric.DeliveryOutput(cause), previous.output)
    }
    _ -> Nil
  }
}

fn previous(
  table: followup.Table,
  session: String,
  op: Operation,
) -> List(#(String, Json)) {
  case followup.take(table, session, albedo_clock.monotonic_ms()) {
    Ok(Some(found)) -> {
      next_call(found, op)
      [#("previous_serial", json.int(found.serial))]
    }
    Ok(None) -> []
    Error(reason) -> {
      loss(Some(reason))
      []
    }
  }
}

// Do not match public error strings: a normal refusal may use the same text.
type Creation {
  Waiting
  Committed
  Crashed
}

fn creation() -> local.Key(Nil, Creation) {
  local.key("albedo/telemetry/delivery", Nil)
}

pub fn coordinator_crashed() -> Nil {
  mark(Crashed)
}

pub fn agent_committed() -> Nil {
  mark(Committed)
}

fn mark(state: Creation) -> Nil {
  case local.get(creation()) {
    Some(Waiting) -> local.put(creation(), state)
    _ -> Nil
  }
}

/// Only timings, never the request, reply, channel or session, travel back
/// with the host response. Random serials avoid reusing a previous VM's key.
@internal
pub fn begin(
  tables: metrics.Delivery,
  session: String,
  op: Operation,
) -> fn(Bool) -> Option(Json) {
  let serial = case crypto.strong_random_bytes(7) {
    <<number:52, _:4>> -> number + 1
    _ -> 0
  }
  use <- bool.guard(serial == 0, fn(_) { None })
  let prior = previous(tables.pending, session, op)
  let started = albedo_clock.monotonic_us()
  case op {
    Write(followup.Discord) -> {
      let identity = case string.code_unit_size(session) <= 256 {
        True -> scalars.take_bytes(session, 256)
        False -> ""
      }
      helper.begin(late_observer(tables.late, identity, serial))
    }
    Read(followup.Discord) -> helper.begin(fn(_, _, _) { Nil })
    Write(followup.Agents) -> local.put(creation(), Waiting)
    Read(followup.Agents) -> Nil
  }
  fn(ok) {
    let elapsed = albedo_clock.monotonic_us() - started
    let span = helper.finish()
    let stage = case op {
      Write(followup.Agents) -> local.take(creation())
      _ -> None
    }
    observe(tables.pending, session, serial, op, ok, span, stage)
    Some(
      json.object([
        #("serial", json.int(serial)),
        #("host_us", json.int(elapsed)),
        ..timing(span, prior, stage, ok)
      ]),
    )
  }
}

fn late_observer(
  table: delivery_receipts.Table,
  session: String,
  serial: Int,
) -> fn(helper.Late, Int, Option(helper.Work)) -> Nil {
  fn(result, elapsed, work) {
    late(table, session, serial, result, elapsed, work)
  }
}

fn late(
  table: delivery_receipts.Table,
  session: String,
  serial: Int,
  result: helper.Late,
  elapsed: Int,
  work: Option(helper.Work),
) -> Nil {
  metrics.count(case result {
    helper.LateSuccess -> metric.DeliveryLateSuccess
    helper.LateError -> metric.DeliveryLateError
    helper.Evicted -> metric.DeliveryLateEvicted
  })
  delivery_receipts.put(table, session, serial, result, elapsed, work)
}

fn classify(
  action: followup.Cause,
  ok: Bool,
  span: Option(helper.Span),
  stage: Option(Creation),
) -> metric.Counter {
  case action, ok, span {
    followup.Discord, _, Some(helper.Span(outcome: helper.TimedOut, ..)) ->
      metric.DiscordTimeout
    followup.Discord, True, _ -> metric.DiscordSent
    followup.Discord, False, Some(helper.Span(outcome: helper.Answered, ..)) ->
      metric.DiscordAfterReply
    followup.Discord, False, _ -> metric.DiscordError
    followup.Agents, False, _ if stage == Some(Crashed) -> metric.AgentsUnknown
    followup.Agents, False, _ if stage == Some(Committed) ->
      metric.AgentsAfterCommit
    followup.Agents, True, _ -> metric.AgentsSent
    followup.Agents, False, _ -> metric.AgentsError
  }
}

fn observe(
  table: followup.Table,
  session: String,
  serial: Int,
  op: Operation,
  ok: Bool,
  span: Option(helper.Span),
  stage: Option(Creation),
) -> Nil {
  case op {
    Read(_) -> Nil
    Write(action) -> {
      let outcome = classify(action, ok, span, stage)
      metrics.count(outcome)
      case outcome {
        metric.DiscordTimeout
        | metric.AgentsUnknown
        | metric.AgentsAfterCommit ->
          followup.arm(
            table,
            session,
            action,
            serial,
            albedo_clock.monotonic_ms(),
          )
          |> loss
        _ -> Nil
      }
    }
  }
}

fn timing(
  span: Option(helper.Span),
  tail: List(#(String, Json)),
  stage: Option(Creation),
  ok: Bool,
) -> List(#(String, Json)) {
  case span {
    None if !ok && stage == Some(Committed) -> [
      #("phase", json.string("after_commit_error")),
      ..tail
    ]
    None if stage == Some(Crashed) -> [
      #("phase", json.string("unknown")),
      ..tail
    ]
    None -> [#("phase", json.string("no_helper")), ..tail]
    Some(s) -> {
      let phase = case s.outcome {
        helper.Answered -> "answered"
        helper.Refused -> "refused"
        helper.TimedOut -> "timeout"
        helper.Unavailable -> "unavailable"
      }
      let rest = case s.work {
        None -> tail
        Some(work) -> [#("work", delivery_receipts.encode_work(work)), ..tail]
      }
      [
        #("phase", json.string(phase)),
        #("before_us", json.int(s.before_us)),
        #("wait_us", json.int(s.wait_us)),
        ..rest
      ]
    }
  }
}
