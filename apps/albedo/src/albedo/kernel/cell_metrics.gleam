//// Per-execution observations travel with live kernel results only. Keep the
//// wire object out of the report and every field out of the durable outcome.

import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_json/fields
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/result

pub opaque type Observation {
  Observation(
    stage: metric.Counter,
    spawn_ok: Int,
    spawn_missing: Int,
    spawn_invalid: Int,
    start_ok: Int,
    start_missing: Int,
    start_invalid: Int,
    saturated: Bool,
    validation: Option(Validation),
  )
}

type Validation {
  Validation(
    parallel_argument: Int,
    display_content: Int,
    output_limit: Int,
    run_timeout: Int,
    repeated: Int,
  )
}

/// The kernel may be old or its report malformed. Never fail a result on
/// account of telemetry. A missing or malformed sibling cannot invalidate
/// the original fixed aggregate.
pub fn read(frame: Dynamic) -> Option(Observation) {
  use <- bool.guard(!metrics.enabled(), None)
  v1(frame) |> option.from_result
}

fn v1(frame: Dynamic) -> Result(Observation, Nil) {
  use data <- result.try(fields.object(frame, "cell_metrics_v1"))
  use <- fields.require(map_size(data) == 8)
  use name <- result.try(fields.string(data, "stage"))
  use stage <- result.try(case name {
    "ok" -> Ok(metric.StageOk)
    "compile_error" -> Ok(metric.StageCompileError)
    "runtime_error" -> Ok(metric.StageRuntimeError)
    "interrupted" -> Ok(metric.StageInterrupted)
    "deadline" -> Ok(metric.StageDeadline)
    "memory" -> Ok(metric.StageMemory)
    _ -> Error(Nil)
  })
  use spawn_ok <- result.try(count(data, "spawn_ok"))
  use spawn_missing <- result.try(count(data, "spawn_missing"))
  use spawn_invalid <- result.try(count(data, "spawn_invalid"))
  use start_ok <- result.try(count(data, "start_ok"))
  use start_missing <- result.try(count(data, "start_missing"))
  use start_invalid <- result.try(count(data, "start_invalid"))
  use saturated <- result.try(
    decode.run(data, decode.at(["saturated"], decode.bool))
    |> result.replace_error(Nil),
  )
  Ok(Observation(
    stage:,
    spawn_ok:,
    spawn_missing:,
    spawn_invalid:,
    start_ok:,
    start_missing:,
    start_invalid:,
    saturated:,
    validation: option.from_result(validation_v1(frame)),
  ))
}

fn validation_v1(frame: Dynamic) -> Result(Validation, Nil) {
  use data <- result.try(fields.object(frame, "binding_errors_v1"))
  use <- fields.require(map_size(data) == 5)
  use parallel_argument <- result.try(count(data, "parallel_argument"))
  use display_content <- result.try(count(data, "display_content"))
  use output_limit <- result.try(count(data, "output_limit"))
  use run_timeout <- result.try(count(data, "run_timeout"))
  use repeated <- result.try(count(data, "repeated"))
  Ok(Validation(
    parallel_argument:,
    display_content:,
    output_limit:,
    run_timeout:,
    repeated:,
  ))
}

// `fields.object` established the map shape. Check its size without walking
// untrusted keys or values to materialise a Gleam dict.
@external(erlang, "erlang", "map_size")
fn map_size(object: Dynamic) -> Int

fn count(data: Dynamic, key: String) -> Result(Int, Nil) {
  use n <- result.try(fields.int(data, key))
  use <- fields.require(n >= 0 && n <= 65_535)
  Ok(n)
}

/// Only after the journal confirms a terminal result, never on wire receipt.
pub fn record(observation: Option(Observation)) -> Nil {
  case observation {
    None -> metrics.count(metric.BindingMissing)
    Some(o) -> {
      metrics.count(metric.BindingCovered)
      metrics.count(o.stage)
      metrics.add(metric.SpawnOk, o.spawn_ok)
      metrics.add(metric.SpawnMissing, o.spawn_missing)
      metrics.add(metric.SpawnInvalid, o.spawn_invalid)
      metrics.add(metric.StartOk, o.start_ok)
      metrics.add(metric.StartMissing, o.start_missing)
      metrics.add(metric.StartInvalid, o.start_invalid)
      record_validation(o.validation)
      case o.saturated {
        True -> metrics.count(metric.BindingSaturated)
        False -> Nil
      }
    }
  }
}

fn record_validation(validation: Option(Validation)) -> Nil {
  case validation {
    None -> metrics.count(metric.ValidationMissing)
    Some(v) -> {
      metrics.count(metric.ValidationCovered)
      metrics.add(metric.ValidationParallel, v.parallel_argument)
      metrics.add(metric.ValidationDisplay, v.display_content)
      metrics.add(metric.ValidationOutput, v.output_limit)
      metrics.add(metric.ValidationTimeout, v.run_timeout)
      metrics.add(metric.ValidationRepeated, v.repeated)
    }
  }
}
