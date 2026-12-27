import albedo/http/http_metrics
import albedo/telemetry/metrics
import albedo_model as model
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/list
import gleam/option.{None, Some}
import gleam/set
import gleam/string
import gleeunit/should

pub fn first_text_is_independent_of_the_terminal_result_test() -> Nil {
  let registry = metrics.new()
  let first = metrics.begin(registry, model.Responses)
  metrics.observe(first, model.Responded(401))
  metrics.observe(first, model.Responded(200))
  metrics.observe(first, model.TextDelta(0, 0, "secret"))
  metrics.observe(first, model.TextDelta(0, 0, "more"))
  metrics.finish(first, Error(model.UnexpectedEnd))
  let retry = metrics.begin(registry, model.Responses)
  metrics.observe(retry, model.ThinkingDelta("hidden"))
  metrics.observe(retry, model.TextDelta(0, 0, ""))
  metrics.observe(retry, model.ArgumentsDelta(0, "id", "{}"))
  metrics.finish(retry, Ok(Nil))
  metrics.finish(retry, Error(model.UnexpectedEnd))
  metrics.observe(retry, model.Responded(200))
  metrics.observe(retry, model.TextDelta(0, 0, "late"))
  let cancelled = metrics.begin(registry, model.ChatCompletions)
  metrics.finish(cancelled, Error(model.Cancelled))
  let assert Ok(text) = metrics.collect(registry)
  string.contains(text, "secret") |> should.be_false
  list.each(
    [
      "first_head_duration_seconds_count{api_protocol=\"responses\"} 1\n",
      "attempt_duration_seconds_count{api_protocol=\"responses\"} 2\n",
      "attempt_duration_seconds_count{api_protocol=\"chat_completions\"} 1\n",
      "attempt_starts_total{api_protocol=\"responses\"} 2\n",
      "first_text_duration_seconds_count{api_protocol=\"responses\"} 1\n",
      "attempt_outcomes_total{api_protocol=\"responses\",outcome=\"error\",text=\"true\"} 1\n",
      "attempt_outcomes_total{api_protocol=\"responses\",outcome=\"success\",text=\"false\"} 1\n",
      "attempt_outcomes_total{api_protocol=\"chat_completions\",outcome=\"cancelled\",text=\"false\"} 1\n",
    ],
    fn(line) { string.contains(text, line) |> should.be_true },
  )
}

pub fn dead_owners_and_saturation_do_not_fabricate_results_test() -> Nil {
  let registry = metrics.new()
  let worker =
    process.spawn_unlinked(fn() {
      let _call = metrics.begin(registry, model.Responses)
      Nil
    })
  process.new_selector()
  |> process.select_specific_monitor(process.monitor(worker), fn(_) { Nil })
  |> process.selector_receive_forever
  let assert Ok(text) = metrics.collect(registry)
  string.contains(text, "attempts_in_flight{api_protocol=\"responses\"} 0\n")
  |> should.be_true
  string.contains(text, "attempt_starts_total{api_protocol=\"responses\"} 1\n")
  |> should.be_true
  string.contains(
    text,
    "attempt_duration_seconds_count{api_protocol=\"responses\"} 0\n",
  )
  |> should.be_true
  let reclaim =
    "albedo_metrics_reclaimed_attempts_total{api_protocol=\"responses\"} 1\n"
  string.contains(text, reclaim) |> should.be_true
  let calls =
    list.repeat(Nil, 256)
    |> list.map(fn(_) { metrics.begin(registry, model.Responses) })
  metrics.begin(registry, model.Responses) |> should.equal(None)
  let assert Ok(full) = metrics.collect(registry)
  string.contains(full, reclaim) |> should.be_true
  string.contains(full, "albedo_metrics_dropped_attempts_total 1\n")
  |> should.be_true
  list.each(calls, fn(call) { metrics.finish(call, Ok(Nil)) })
  let assert Some(_) = metrics.begin(registry, model.Responses)
  Nil
}

pub fn only_the_scrape_bearer_can_read_the_loopback_route_test() -> Nil {
  let token = string.repeat("m", 32)
  let daemon = string.repeat("d", 32)
  let assert Error(_) = http_metrics.configuration("9876", daemon, daemon)
  let assert Ok(Some(config)) =
    http_metrics.configuration("9876", token, daemon)
  let registry = metrics.new()
  let status = fn(req) { http_metrics.route(config, registry, req).status }
  let req =
    request.new()
    |> request.set_path("/metrics")
    |> request.set_header("host", "127.0.0.1:9876")
  status(req) |> should.equal(401)
  status(request.set_header(req, "authorization", "Bearer " <> daemon))
  |> should.equal(401)
  let authorized = request.set_header(req, "authorization", "Bearer " <> token)
  status(authorized) |> should.equal(200)
  status(request.set_header(authorized, "host", "other")) |> should.equal(403)
  status(request.set_header(authorized, "origin", "null")) |> should.equal(403)
  status(request.set_method(authorized, http.Post)) |> should.equal(405)
  status(request.set_path(authorized, "/")) |> should.equal(404)
}

/// Price the actual encoded names, labels and HELP text with room for a
/// full-width number on *every* sample. A cold registry alone hides overflow.
pub fn full_width_samples_fit_the_scrape_budget_test() -> Nil {
  let assert Ok(text) = metrics.collect(metrics.new())
  let lines = string.split(text, "\n")
  let names =
    list.filter_map(lines, fn(line) {
      case line {
        "" | "#" <> _ -> Error(Nil)
        _ -> {
          let assert Ok(#(name, _)) = string.split_once(line, " ")
          Ok(name)
        }
      }
    })
  let count = list.length(names)
  assert count == set.size(set.from_list(names))
  assert count <= 960
  assert list.count(lines, string.starts_with(_, "# TYPE ")) <= 136
  // 20 decimal digits for a u64, or a signed double with exponent.
  assert string.code_unit_size(text) + count * 25 <= metrics.max_bytes
}
