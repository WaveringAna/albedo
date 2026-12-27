//// Optional host observation of SDK-owned operations. The SDK supplies only
//// typed facts and microseconds. The host owns the storage and exposition.

import albedo_clock
import albedo_process/pinned
import albedo_protect
import albedo_sqlite/checkpoint as wal
import gleam/option.{type Option, None, Some}

pub type Counter {
  StoreBatchCommitted
  StoreBatchFallback
  CountSkipped
  CountAnswered
  CountRefused
  CountInvalid
  CountTransportError
  RotationRateLimited
  RotationCredentialRejected
  RotationHop
  RotationWait
  RotationExhausted
}

pub type Duration {
  WriterWait
  WriterCallback
  BatchCommit
  ReaderWait
  CaptureWait
  CountExchange
}

type Observer {
  Observer(
    count: fn(Counter) -> Nil,
    sample: fn(Duration, Int) -> Nil,
    backfill: fn(wal.Backfill, Int) -> Nil,
    writer: fn(Option(Int)) -> Nil,
  )
}

fn owner() -> pinned.Pinned(Observer) {
  pinned.new("albedo_sdk/observation")
}

/// The host installs one observer for the VM, not one per store. Callbacks
/// run directly on writer, reader and provider paths. They must be bounded
/// and nonblocking: never send, query the store or call out to extensions.
pub fn install(
  count: fn(Counter) -> Nil,
  sample: fn(Duration, Int) -> Nil,
  backfill: fn(wal.Backfill, Int) -> Nil,
  writer: fn(Option(Int)) -> Nil,
) -> Nil {
  pinned.put(owner(), "observer", Observer(count, sample, backfill, writer))
}

/// Signal one dispatch through delivery, including any batch fallback. A
/// writer that exits during the group has no completion signal.
pub fn writer_group() -> fn() -> Nil {
  case pinned.get(owner(), "observer") {
    Error(Nil) -> noop
    Ok(Observer(writer:, ..)) -> {
      signal_writer(writer, Some(albedo_clock.monotonic_us()))
      fn() { signal_writer(writer, None) }
    }
  }
}

fn noop() -> Nil {
  Nil
}

fn signal_writer(writer: fn(Option(Int)) -> Nil, started: Option(Int)) -> Nil {
  let _observed = albedo_protect.rescue(fn() { writer(started) })
  Nil
}

/// Resolve the host observer per attempt, not when the store starts. The
/// daemon installs it after opening the database and binding its listeners.
pub fn checkpoint() -> fn(wal.Backfill) -> Nil {
  case pinned.get(owner(), "observer") {
    Error(Nil) -> fn(_) { Nil }
    Ok(observer) -> {
      let started = albedo_clock.monotonic_us()
      fn(outcome) {
        let elapsed = albedo_clock.monotonic_us() - started
        let _observed =
          albedo_protect.rescue(fn() { observer.backfill(outcome, elapsed) })
        Nil
      }
    }
  }
}

pub fn uninstall() -> Nil {
  pinned.erase(owner(), "observer")
}

pub fn count(event: Counter) -> Nil {
  case pinned.get(owner(), "observer") {
    Error(Nil) -> Nil
    Ok(observer) -> {
      let _observed = albedo_protect.rescue(fn() { observer.count(event) })
      Nil
    }
  }
}

pub fn timer() -> Option(Int) {
  case pinned.get(owner(), "observer") {
    Error(Nil) -> None
    Ok(_) -> Some(albedo_clock.monotonic_us())
  }
}

pub fn elapsed(phase: Duration, started: Option(Int)) -> Nil {
  case started {
    None -> Nil
    Some(at) -> observe_us(phase, albedo_clock.monotonic_us() - at)
  }
}

fn observe_us(phase: Duration, microseconds: Int) -> Nil {
  case pinned.get(owner(), "observer") {
    Error(Nil) -> Nil
    Ok(observer) -> {
      let _observed =
        albedo_protect.rescue(fn() { observer.sample(phase, microseconds) })
      Nil
    }
  }
}
