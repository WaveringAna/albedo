// OpenCode Go names what a call cost in a shape that no other route sends, and
// the E2E fake provider carries no such frame. A plan that covers a call
// reports zero charged beside what it counted and beside the list price, so a
// reader that drops a zero must still keep the other two figures.
import albedo_model as types
import albedo_model/cost
import albedo_opencode as gateway
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}

fn frame(text: String) -> dynamic.Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

/// A plan that includes a call reports zero charged beside the amount that it
/// counted and the list price of the call: the reader keeps all three, and the
/// counted amount is the figure to show.
pub fn opencode_keeps_every_figure_it_was_told_test() -> Nil {
  let counted = 0.00000405
  let listed = 0.00000675
  let covered =
    gateway.cost(frame(
      "{\"usage\":{\"cost\":0,\"opencode\":{\"billing_source\":\"go\",\"allowance\":0.00000405,\"list_cost\":0.00000675}}}",
    ))
  assert covered
    == Some(types.Cost(
      charged_usd: None,
      counted_usd: Some(counted),
      listed_usd: Some(listed),
    ))
  let assert Some(covered_figures) = covered
  assert cost.amount(covered_figures) == Some(#(cost.Counted, counted))
  // Nothing was charged, and nothing was counted either: the list price is
  // what the call would have cost.
  let assert Some(listed_only) =
    gateway.cost(frame(
      "{\"usage\":{\"cost\":0,\"opencode\":{\"list_cost\":0.00000675}}}",
    ))
  assert cost.amount(listed_only) == Some(#(cost.Listed, listed))
  // A gateway that bills the balance directly names only what it charged.
  let assert Some(billed) = gateway.cost(frame("{\"usage\":{\"cost\":0.25}}"))
  assert cost.amount(billed) == Some(#(cost.Charged, 0.25))
  assert gateway.cost(frame("{}")) == None
}
