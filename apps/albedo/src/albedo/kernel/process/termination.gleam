/// Interpretation of native process-group observations. Signal delivery and
/// transport exit are insufficient acknowledgments of resource termination.
/// The signal helper's answers are untrusted JSON: a malformed one cannot
/// turn a failed confirmation into a crashing cleanup owner.
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/float
import gleam/int
import gleam/list
import gleam/result
import gleam/string

pub type Outcome {
  ConfirmedTermination
  UnconfirmedCleanup(String)
}

/// Every requested identity must have exactly one verdict. An incomplete helper
/// response leaves cleanup owned, including when all reported groups are gone.
fn assess(
  expected: List(String),
  observed: List(#(String, Bool, String)),
) -> Outcome {
  let missing =
    list.filter(expected, fn(label) {
      list.count(observed, fn(item) { item.0 == label }) != 1
    })
  let failures =
    list.filter_map(observed, fn(item) {
      case item {
        #(_, True, _) -> Error(Nil)
        #(_, False, detail) -> Ok(detail)
      }
    })
  let failures = case missing {
    [] -> failures
    _ -> [
      "Albedo could not confirm these stops: " <> string.join(missing, ", "),
      ..failures
    ]
  }
  case failures {
    [] -> ConfirmedTermination
    _ -> UnconfirmedCleanup(string.join(failures, "; "))
  }
}

/// The helper's decoded answer: the verdicts or discovered kernels it lists,
/// or the error it reports.
pub fn answer(answer: Dynamic) -> Result(List(Dynamic), String) {
  let listed = fn(key) {
    use ok <- decode.field("ok", decode.bool)
    use items <- decode.field(key, decode.list(decode.dynamic))
    case ok {
      True -> decode.success(Ok(items))
      False -> decode.failure(Ok([]), "ok")
    }
  }
  let failed = {
    use ok <- decode.field("ok", decode.bool)
    use error <- decode.field("error", decode.string)
    case ok {
      False -> decode.success(Error(error))
      True -> decode.failure(Ok([]), "ok")
    }
  }
  decode.run(
    answer,
    decode.one_of(listed("kernels"), [listed("targets"), failed]),
  )
  |> result.unwrap(Error("termination helper returned no verdict"))
}

/// Whether the helper's verdicts confirm that every `expected` label ended.
/// Each verdict is a JSON object with a `label` and whether it is `gone`.
pub fn judge(expected: List(String), verdicts: List(Dynamic)) -> Outcome {
  assess(expected, list.map(verdicts, observe))
}

fn observe(verdict: Dynamic) -> #(String, Bool, String) {
  let shape = {
    use label <- decode.field("label", decode.string)
    use gone <- decode.field("gone", decode.bool)
    decode.success(#(label, gone))
  }
  case decode.run(verdict, shape) {
    Ok(#(label, True)) -> #(label, True, "")
    Ok(#(label, False)) -> #(label, False, describe(label, verdict))
    Error(_) -> #(
      "",
      False,
      "termination helper returned an invalid target verdict",
    )
  }
}

/// `label: process group PGID survived SIGNALS (failures) (note)`.
fn describe(label: String, verdict: Dynamic) -> String {
  // A list of parts, or one text, where an empty text says nothing.
  let text =
    decode.one_of(decode.list(decode.string), [
      decode.map(decode.string, fn(text) {
        case text {
          "" -> []
          _ -> [text]
        }
      }),
    ])
  let shape = {
    use pgid <- decode.optional_field(
      "pgid",
      "nil",
      decode.dynamic |> decode.map(term_text),
    )
    use signals <- decode.optional_field(
      "signals",
      [],
      decode.list(decode.string),
    )
    use failures <- decode.optional_field("failures", [], text)
    use note <- decode.optional_field("note", [], text)
    decode.success(
      label
      <> ": process group "
      <> pgid
      <> " survived "
      <> string.join(signals, "+")
      <> detail(failures)
      <> detail(note),
    )
  }
  decode.run(verdict, shape)
  |> result.unwrap("termination helper returned invalid target diagnostics")
}

fn detail(parts: List(String)) -> String {
  case parts {
    [] -> ""
    _ -> " (" <> string.join(parts, "; ") <> ")"
  }
}

/// A JSON scalar as Erlang's `~p` prints it.
fn term_text(value: Dynamic) -> String {
  let printed =
    decode.one_of(decode.map(decode.int, int.to_string), [
      decode.map(decode.float, float.to_string),
      decode.map(atom.decoder(), atom.to_string),
      decode.map(decode.string, fn(text) { "<<\"" <> text <> "\">>" }),
    ])
  decode.run(value, printed) |> result.unwrap("?")
}
