//// Owner event loop, watcher sweeps, and reservation metric aggregation for
//// `runtime/admission`.

import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_clock
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set

/// How often the owner rescans rows without a wake.
const sweep_ms = 10

pub type Phase {
  Reserved
  Queued
  Forwarded
  Running
  Cancelling
  CancellingNotified
  Terminal
  Retained
  Background
}

pub type SlotInfo(ticket) {
  SlotInfo(
    ticket: ticket,
    requester: Pid,
    phase: Phase,
    bytes: Int,
    id: Option(String),
    generation: Dynamic,
    since: Int,
    relay: Option(Subject(Nil)),
    order: Int,
    owned: Bool,
    worker: Option(Pid),
    worker_monitor: Option(Monitor),
  )
}

pub type OwnerEvent {
  Woken
  Down(process.Down)
}

pub type Owner(ticket) {
  Owner(
    runtime: Monitor,
    watches: Dict(Monitor, ticket),
    next_sample_us: Option(Int),
    selector: process.Selector(OwnerEvent),
    list_rows: fn() -> List(SlotInfo(ticket)),
    clear_wake: fn() -> Nil,
    on_finish: fn() -> Nil,
    on_cancel: fn(ticket, String, Bool) -> Nil,
    on_background_down: fn(Monitor) -> Nil,
    on_background: fn(ticket) -> Nil,
    on_forward: fn(ticket) -> Nil,
    on_notify_cancel: fn(ticket) -> Nil,
  )
}

pub type Counters {
  Counters(
    pool_mailbox: Int,
    pool_bytes: Int,
    table_bytes: Int,
    max_payload_bytes: Int,
    credits: Int,
    unknown_credits: Int,
    cleanup_refused: Int,
    refused: Int,
    cancelled: Int,
    completed: Int,
  )
}

pub fn loop(owner: Owner(ticket)) -> Nil {
  case process.selector_receive(owner.selector, sweep_ms) {
    Ok(Down(down)) if down.monitor == owner.runtime -> owner.on_finish()
    Ok(Down(down)) -> {
      case dict.get(owner.watches, down.monitor) {
        Ok(ticket) -> owner.on_cancel(ticket, "requester stopped", False)
        Error(Nil) -> owner.on_background_down(down.monitor)
      }
      loop(Owner(..owner, watches: dict.delete(owner.watches, down.monitor)))
    }
    Ok(Woken) -> {
      owner.clear_wake()
      loop(sweep(owner))
    }
    Error(Nil) -> loop(sweep(owner))
  }
}

fn sweep(owner: Owner(ticket)) -> Owner(ticket) {
  let rows = owner.list_rows()
  let next_sample_us = sample(rows, metrics.timer(), owner.next_sample_us)
  let ordered =
    list.sort(rows, fn(left, right) { int.compare(left.order, right.order) })
  let live = set.from_list(list.map(ordered, fn(slot) { slot.ticket }))
  let retained =
    dict.filter(owner.watches, fn(watch, ticket) {
      case set.contains(live, ticket) {
        True -> True
        False -> {
          process.demonitor_process(watch)
          False
        }
      }
    })
  let watched = set.from_list(dict.values(retained))
  let watches =
    list.fold(ordered, retained, fn(watches, slot) {
      sweep_row(owner, watched, watches, slot)
    })
  Owner(..owner, watches:, next_sample_us:)
}

/// The daemon has one admission owner. The listener starts later, so sample
/// on the first enabled sweep and at most once a second thereafter. Only the
/// current sweep's pre-forward metadata is needed, never another ETS read.
pub fn sample(
  rows: List(SlotInfo(ticket)),
  now_us: Option(Int),
  next_us: Option(Int),
) -> Option(Int) {
  case now_us, next_us {
    None, _ -> None
    Some(now), Some(next) if now < next -> next_us
    Some(now), _ -> {
      let timestamp = albedo_clock.system_seconds()
      let #(occupied, waiting, oldest_us) =
        list.fold(rows, #(0, 0, 0), fn(counts, slot) {
          let #(used, queued, oldest) = counts
          case slot.owned, slot.phase {
            True, _ -> counts
            False, Queued | False, Forwarded -> #(
              used + 1,
              queued + 1,
              int.max(oldest, now - slot.since),
            )
            False, _ -> #(used + 1, queued, oldest)
          }
        })
      metrics.set(metric.AdmissionOccupied, occupied)
      metrics.set(metric.AdmissionWaiting, waiting)
      metrics.set(metric.AdmissionOldestSeconds, oldest_us / 1_000_000)
      metrics.set(metric.AdmissionTimestamp, timestamp)
      Some(now + 1_000_000)
    }
  }
}

fn sweep_row(
  owner: Owner(ticket),
  watched: set.Set(ticket),
  watches: Dict(Monitor, ticket),
  slot: SlotInfo(ticket),
) -> Dict(Monitor, ticket) {
  let next = case set.contains(watched, slot.ticket) {
    True -> watches
    False -> dict.insert(watches, process.monitor(slot.requester), slot.ticket)
  }
  case process.is_alive(slot.requester) {
    False -> owner.on_cancel(slot.ticket, "requester stopped", False)
    True -> advance_phase(owner, slot.ticket, slot.phase)
  }
  next
}

fn advance_phase(owner: Owner(ticket), ticket: ticket, phase: Phase) -> Nil {
  case phase {
    Background -> owner.on_background(ticket)
    Queued -> owner.on_forward(ticket)
    Cancelling -> owner.on_notify_cancel(ticket)
    _ -> Nil
  }
}

pub fn snapshot(counts: Dict(String, Int)) -> String {
  counts
  |> dict.to_list
  |> list.map(fn(entry) { #(entry.0, json.int(entry.1)) })
  |> json.object
  |> json.to_string
}

pub fn stats(
  current: List(SlotInfo(ticket)),
  now: Int,
  counters: Counters,
) -> Dict(String, Int) {
  let count = fn(keep: fn(SlotInfo(ticket)) -> Bool) {
    list.length(list.filter(current, keep))
  }
  let phase_in = fn(phases: List(Phase)) {
    count(fn(slot) { list.contains(phases, slot.phase) })
  }
  dict.from_list([
    #("reserved", list.length(current)),
    #("public_reserved", count(fn(slot) { !slot.owned })),
    #("cleanup_anchors", phase_in([Retained])),
    #("owned_reserved", count(fn(slot) { slot.owned })),
    #("pool_mailbox", counters.pool_mailbox),
    #("pool_bytes", counters.pool_bytes),
    #("table_bytes", counters.table_bytes),
    #("max_payload_bytes", counters.max_payload_bytes),
    #("cleanup_credits", counters.credits + counters.unknown_credits),
    #("unconfirmed_credits", counters.unknown_credits),
    #("cleanup_refused", counters.cleanup_refused),
    #("queued", phase_in([Queued, Forwarded])),
    #("running", phase_in([Running])),
    #("cancelling", phase_in([Cancelling, CancellingNotified])),
    #("retained_bytes", int.sum(list.map(current, fn(slot) { slot.bytes }))),
    #(
      "oldest_us",
      list.fold(current, 0, fn(oldest, slot) {
        int.max(oldest, now - slot.since)
      }),
    ),
    #("refused", counters.refused),
    #("cancelled", counters.cancelled),
    #("completed", counters.completed),
  ])
}
