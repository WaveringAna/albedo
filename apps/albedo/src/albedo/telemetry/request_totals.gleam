//// One fixed counter vector per durable request kind. Only the five known
//// kinds allocate cells. A request never supplies an exposition label.

import albedo_model as model
import albedo_process/atomic.{type Atomic}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}

pub const kinds = ["turn", "summarizer", "background", "title", "side"]

pub type Field {
  RecordFailure
  Present
  Missing
  Invalid
  Hit
  Miss
  Unreported
  InvalidRead
  Input
  Output
  Reasoning
  CacheRead
  Eligible
  CacheWrite
  ReasoningReported
  CreationReported
}

pub type Family {
  Family(name: String, help: String, fields: List(#(Field, String)))
}

pub const families = [
  Family(
    "albedo_request_record_failures_total",
    "Request ledger writes returning an error. Excluded from usage.",
    [#(RecordFailure, "")],
  ),
  Family(
    "albedo_request_usage_total",
    "Recorded requests by availability of normalized input and output, including failed attempts.",
    [
      #(Present, ",report=\"present\""),
      #(Missing, ",report=\"missing\""),
      #(Invalid, ",report=\"invalid\""),
    ],
  ),
  Family(
    "albedo_request_cache_total",
    "Requests with valid usage by reported cached input. A miss requires explicit zero.",
    [
      #(Hit, ",result=\"hit\""),
      #(Miss, ",result=\"miss\""),
      #(Unreported, ",result=\"unreported\""),
      #(InvalidRead, ",result=\"invalid\""),
    ],
  ),
  Family(
    "albedo_request_input_tokens_total",
    "Reported input including cache reads and creation.",
    [#(Input, "")],
  ),
  Family(
    "albedo_request_output_tokens_total",
    "Reported output, which may include reasoning.",
    [#(Output, "")],
  ),
  Family(
    "albedo_request_reasoning_tokens_total",
    "Reported reasoning, which may overlap output.",
    [#(Reasoning, "")],
  ),
  Family(
    "albedo_request_cache_read_tokens_total",
    "Reported cached input tokens, a subset of eligible input.",
    [#(CacheRead, "")],
  ),
  Family(
    "albedo_request_cache_read_eligible_tokens_total",
    "Whole input for requests reporting a valid cache read count, including zero hits.",
    [#(Eligible, "")],
  ),
  Family(
    "albedo_request_cache_write_tokens_total",
    "Reported aggregate cache creation tokens, without adding TTL breakdowns.",
    [#(CacheWrite, "")],
  ),
  Family(
    "albedo_request_optional_reports_total",
    "Valid optional token fields reported, including explicit zeros. One request can report both.",
    [
      #(ReasoningReported, ",field=\"reasoning\""),
      #(CreationReported, ",field=\"cache_write\""),
    ],
  ),
]

pub type Totals =
  Dict(String, Dict(Field, Atomic))

pub fn new() -> Totals {
  list.map(kinds, fn(kind) {
    let cells =
      list.flat_map(families, fn(family) {
        list.map(family.fields, fn(field) { #(field.0, atomic.new_unsigned(1)) })
      })
    #(kind, dict.from_list(cells))
  })
  |> dict.from_list
}

fn add(cells: Dict(Field, Atomic), key: Field, amount: Int) -> Nil {
  case dict.get(cells, key) {
    Ok(counter) -> atomic.add(counter, 1, amount)
    Error(Nil) -> Nil
  }
}

// A malformed report must not decrement a counter or exceed the signed
// increment range of atomics:add, even when the ledger rejected the row.
const max_count = 9_223_372_036_854_775_807

pub fn record(
  totals: Totals,
  kind: String,
  saved: Bool,
  usage: Option(model.Usage),
) -> Nil {
  case dict.get(totals, kind), saved, usage {
    Error(Nil), _, _ -> Nil
    Ok(cells), False, _ -> add(cells, RecordFailure, 1)
    Ok(cells), True, None -> add(cells, Missing, 1)
    Ok(cells), True, Some(usage) -> report(cells, usage)
  }
}

fn report(cells: Dict(Field, Atomic), usage: model.Usage) -> Nil {
  let input = usage.input_tokens
  let output = usage.output_tokens
  case input < 0 || output < 0 || input > max_count || output > max_count {
    True -> add(cells, Invalid, 1)
    False -> {
      add(cells, Present, 1)
      add(cells, Input, input)
      add(cells, Output, output)
      optional(
        cells,
        ReasoningReported,
        Reasoning,
        usage.reasoning_tokens,
        max_count,
      )
      optional(
        cells,
        CreationReported,
        CacheWrite,
        usage.cache_creation_tokens,
        input,
      )
      case usage.cached_input_tokens {
        None -> add(cells, Unreported, 1)
        Some(n) if n < 0 || n > input -> add(cells, InvalidRead, 1)
        Some(n) -> {
          add(cells, read_result(n), 1)
          add(cells, CacheRead, n)
          add(cells, Eligible, input)
        }
      }
    }
  }
}

fn read_result(n: Int) -> Field {
  case n {
    0 -> Miss
    _ -> Hit
  }
}

fn optional(
  cells: Dict(Field, Atomic),
  reports: Field,
  tokens: Field,
  value: Option(Int),
  limit: Int,
) -> Nil {
  case value {
    Some(n) if n >= 0 && n <= limit -> {
      add(cells, reports, 1)
      add(cells, tokens, n)
    }
    _ -> Nil
  }
}
