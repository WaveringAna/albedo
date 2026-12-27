//// These modules run alone (albedo_test_runner.timed). Check real producer
//// paths against the exported samples, never a parallel in-memory test sink.

import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_process/pinned
import albedo_protect
import albedo_sdk/observation as sdk
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/list
import gleam/string

pub fn record(run: fn(metrics.Registry) -> Nil) -> Nil {
  with_registry(metrics.new(), run)
}

pub fn record_writer(
  owner: process.Pid,
  run: fn(metrics.Registry) -> Nil,
) -> Nil {
  with_registry(metrics.with_writer(metrics.new(), owner), run)
}

fn with_registry(
  registry: metrics.Registry,
  run: fn(metrics.Registry) -> Nil,
) -> Nil {
  let key = pinned.new("albedo/telemetry/metrics")
  let assert Error(Nil) = pinned.get(key, "registry")
  metrics.install(registry)
  albedo_protect.finally(fn() { run(registry) }, fn() {
    sdk.uninstall()
    pinned.erase(key, "registry")
  })
}

pub fn value(registry: metrics.Registry, counter: metric.Counter) -> Int {
  reading(registry, metric.families, counter)
}

pub fn gauge(registry: metrics.Registry, key: metric.Gauge) -> Int {
  reading(registry, metric.gauges, key)
}

fn reading(
  registry: metrics.Registry,
  families: List(metric.Family(a)),
  counter: a,
) -> Int {
  let assert Ok(name) =
    list.find_map(families, fn(family) {
      list.find_map(family.series, fn(series) {
        case series.0 == counter {
          True -> Ok(family.name <> series.1)
          False -> Error(Nil)
        }
      })
    })
  sample(registry, name)
}

pub fn samples(registry: metrics.Registry, phase: metric.Duration) -> Int {
  let assert Ok(timing) = list.find(metric.timings, fn(t) { t.phase == phase })
  sample(registry, timing.name <> "_count")
}

pub fn sample(registry: metrics.Registry, name: String) -> Int {
  let assert Ok(n) = int.parse(read_sample(registry, name))
  n
}

pub fn seconds(registry: metrics.Registry, phase: metric.Duration) -> Float {
  let assert Ok(timing) = list.find(metric.timings, fn(t) { t.phase == phase })
  let assert Ok(n) = float.parse(read_sample(registry, timing.name <> "_sum"))
  n
}

fn read_sample(registry: metrics.Registry, name: String) -> String {
  let assert Ok(text) = metrics.collect(registry)
  let assert Ok(line) =
    list.find(string.split(text, "\n"), string.starts_with(_, name <> " "))
  let assert Ok(#(_, number)) = string.split_once(line, " ")
  number
}
