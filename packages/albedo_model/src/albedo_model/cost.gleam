//// How a route reports the cost of a call, in US dollars, and what the figures
//// mean.
////
//// The shared transport reads no field of a specific provider. A dialect gives
//// its reducer the reader for the route that it speaks (`wire.cost` from
//// `github_copilot` and `opencode_go`), and a route that names no price gives
//// `none`. Only the convention of OpenAI-compatible endpoints is here, because
//// every compatible endpoint uses it: a per-token gateway names the amount that
//// it charged as `usage.cost`, and the Responses route keeps its usage under
//// `response`.
////
//// A provider can name more than one figure for the same call, and the figures
//// are not interchangeable. A charge is money spent, a counted amount is a plan
//// allowance drawn down, and a list price is what a covered call would have
//// cost.
//// `amount` selects the figure to show. The ledger keeps all the figures, and
//// `add_cost` adds a total per statement.

import albedo_model as types
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}

/// Reads the cost that one frame reports, with only the figures that the route
/// was told to read. It gives `None` when the frame names no figure.
pub type Reader =
  fn(Dynamic) -> Option(types.Cost)

/// A route that names no price.
pub fn none(_frame: Dynamic) -> Option(types.Cost) {
  None
}

/// The event that a reducer emits for `frame` when `reader` finds a price. It
/// is empty when the route names no price.
pub fn event(reader: Reader, frame: Dynamic) -> List(types.Event) {
  case reader(frame) {
    Some(cost) -> [types.Billed(cost)]
    None -> []
  }
}

/// The convention of OpenAI-compatible endpoints. A per-token gateway names the
/// amount that it charged in the usage object of the route: `usage`, or
/// `response.usage` on the Responses route.
pub fn gateway(frame: Dynamic) -> Option(types.Cost) {
  in_usage(frame, ["cost"])
  |> option.map(fn(usd) {
    types.Cost(charged_usd: Some(usd), counted_usd: None, listed_usd: None)
  })
}

/// The figure that a route keeps in its usage object, at `path` below that
/// object.
pub fn in_usage(frame: Dynamic, path: List(String)) -> Option(Float) {
  list.find_map([["usage"], ["response", "usage"]], fn(usage_path) {
    price_at(frame, list.append(usage_path, path))
    |> option.to_result(Nil)
  })
  |> option.from_result
}

/// The number at `path` in a frame, when the frame carries one. JSON has one
/// number type, and a price is a whole number of nano units as often as it is a
/// fraction of a dollar.
pub fn number_at(frame: Dynamic, path: List(String)) -> Option(Float) {
  decode.run(frame, decode.at(path, float_or_int()))
  |> option.from_result
}

/// A cost as the ledger stores it: only the figures that the provider named. A
/// row then carries a few bytes, and a new figure needs no migration.
pub fn to_json(cost: types.Cost) -> json.Json {
  let field = fn(name, usd) {
    case usd {
      Some(usd) -> [#(name, json.float(usd))]
      None -> []
    }
  }
  json.object(
    list.flatten([
      field("charged_usd", cost.charged_usd),
      field("counted_usd", cost.counted_usd),
      field("listed_usd", cost.listed_usd),
    ]),
  )
}

/// Reads a stored cost. A value that does not parse, or that names no figure,
/// gives `None` and does not fail the row that carries it.
pub fn from_json(stored: String) -> Option(types.Cost) {
  case json.parse(stored, decoder()) {
    Ok(cost) ->
      case priced(cost) {
        True -> Some(cost)
        False -> None
      }
    Error(_) -> None
  }
}

/// The statement that an amount belongs to.
pub type Basis {
  Charged
  Counted
  Listed
}

/// The figure to show for a call, with the statement that it belongs to: the
/// charged amount first, then the counted amount, then the list price.
pub fn amount(cost: types.Cost) -> Option(#(Basis, Float)) {
  case cost {
    types.Cost(Some(usd), _, _) -> Some(#(Charged, usd))
    types.Cost(_, Some(usd), _) -> Some(#(Counted, usd))
    types.Cost(_, _, Some(usd)) -> Some(#(Listed, usd))
    types.Cost(None, None, None) -> None
  }
}

/// A cost with no figure, which is where a total starts.
pub const no_cost =
  types.Cost(charged_usd: None, counted_usd: None, listed_usd: None)

/// Two costs added. Each statement adds only to its own total, so a session
/// never mixes a charge, a plan allowance and a list price. A figure that one
/// side does not name stays absent.
pub fn add_cost(first: types.Cost, second: types.Cost) -> types.Cost {
  types.Cost(
    charged_usd: add_usd(first.charged_usd, second.charged_usd),
    counted_usd: add_usd(first.counted_usd, second.counted_usd),
    listed_usd: add_usd(first.listed_usd, second.listed_usd),
  )
}

fn add_usd(first: Option(Float), second: Option(Float)) -> Option(Float) {
  case first, second {
    Some(first), Some(second) -> Some(first +. second)
    Some(first), None -> Some(first)
    None, Some(second) -> Some(second)
    None, None -> None
  }
}

/// Whether the provider named a figure for the call.
pub fn priced(cost: types.Cost) -> Bool {
  case cost {
    types.Cost(None, None, None) -> False
    types.Cost(..) -> True
  }
}

fn decoder() -> decode.Decoder(types.Cost) {
  let usd = decode.optional(decode.float)
  use charged <- decode.optional_field("charged_usd", None, usd)
  use counted <- decode.optional_field("counted_usd", None, usd)
  use listed <- decode.optional_field("listed_usd", None, usd)
  decode.success(types.Cost(charged, counted, listed))
}

/// The figure at `path`, when the frame names one. A zero is not a figure: it
/// means that the frame names no charge.
pub fn price_at(frame: Dynamic, path: List(String)) -> Option(Float) {
  case number_at(frame, path) {
    Some(usd) if usd >. 0.0 -> Some(usd)
    _ -> None
  }
}

fn float_or_int() -> decode.Decoder(Float) {
  decode.one_of(decode.float, [
    decode.then(decode.int, fn(value) { decode.success(int.to_float(value)) }),
  ])
}
