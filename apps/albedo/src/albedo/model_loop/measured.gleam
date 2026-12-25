//// What a provider's reported usage measures of the requests after it. A
//// reply reports the total of the request it answered; a later request is
//// sized from that total only while its history starts with exactly the
//// inputs that request carried, as the strategy projected them, with an
//// estimate of what arrived since. Anything else (a new projection, a
//// rewritten prefix, a reply without usage) is estimated whole. A route
//// with a count endpoint is counted instead, whatever was reported.
////
//// The loop keeps the value between its steps and rebuilds it after a
//// restart from the request ledger; see compaction.md#request-preparation.

import albedo/storage/requests
import albedo_model as types
import albedo_model/size
import gleam/list
import gleam/option.{type Option, None, Some}

/// The provider's reported total for the last request, the transcript rows it
/// covered, and how many history inputs it carried (as the strategy projected
/// them, its reply included) with their chain: a later request whose first
/// `sent` inputs have the same chain continues it. `changed` sizes what later
/// requests carry in place of something the measured one did.
pub type ReportedUsage {
  ReportedUsage(
    tokens: Int,
    history_items: Int,
    sent: Int,
    chain: String,
    changed: Option(size.Size),
  )
}

/// How many inputs a request carried, and their chain.
fn carried(inputs: List(types.Input)) -> #(Int, String) {
  #(list.length(inputs), requests.input_chain("", [], inputs))
}

/// What a reply measured: its usage's total over `sent`, the history the
/// request carried followed by the reply's own items. A reply that reported
/// no usage measures nothing, so the next request is estimated.
pub fn of_reply(
  usage: Option(types.Usage),
  sent: List(types.Input),
  history_items: Int,
) -> Option(ReportedUsage) {
  case usage {
    None -> None
    Some(usage) -> {
      let #(count, chain) = carried(sent)
      Some(ReportedUsage(
        usage.input_tokens + usage.output_tokens,
        history_items,
        count,
        chain,
        None,
      ))
    }
  }
}

/// Whether a request with `inputs` as its history starts with what the
/// measured request carried.
fn continues(reported: ReportedUsage, inputs: List(types.Input)) -> Bool {
  carried(list.take(inputs, reported.sent)) == #(reported.sent, reported.chain)
}

/// The size of a request with `inputs` as its history: the provider's count
/// when it gave one, else the reported total plus an estimate of the inputs
/// after what it measured, while the request continues the measured one,
/// else the estimate of the whole request.
pub fn request_size(
  counted: Option(Int),
  reported: Option(ReportedUsage),
  inputs: List(types.Input),
  estimate: fn(List(types.Input)) -> size.Size,
  estimate_request: fn() -> size.Size,
) -> size.Total {
  case counted, reported {
    Some(tokens), _ -> size.total([size.Measured(tokens, size.CountEndpoint)])
    None, Some(usage) ->
      case continues(usage, inputs) {
        True ->
          size.total([
            size.Measured(usage.tokens, size.ReportedUsage),
            estimate(list.drop(inputs, usage.sent)),
            ..option.values([usage.changed])
          ])
        False -> size.total([estimate_request()])
      }
    None, None -> size.total([estimate_request()])
  }
}
