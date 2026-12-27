//// Every nolint directive comment must explain why the suppression is needed
//// after `--` (for example, `nolint: albedo_text_scalars -- Page offsets count
//// graphemes.`). Applies to every linted Gleam file, including tests and
//// tooling under `tools/`.

import glance
import gleam/bit_array
import gleam/list
import gleam/result
import gleam/string
import glinter/rule

pub fn rule() -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_nolint_reason",
    default_severity: rule.Warning,
    run: fn(_module, source) { check_source(source) },
  )
}

/// Scan `source` for `// nolint...` comments missing a `-- <reason>` suffix.
/// Tracks string literals across lines so multi-line strings containing
/// `// nolint` text are not treated as comments.
fn check_source(source: String) -> List(rule.RuleError) {
  let bytes = <<source:utf8>>
  scan_code(bytes, bytes, 0, [])
  |> list.reverse
}

fn scan_code(
  all: BitArray,
  remaining: BitArray,
  offset: Int,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  case remaining {
    <<>> -> acc
    <<"\"", rest:bits>> -> scan_string(all, rest, offset + 1, acc)
    <<"//", rest:bits>> -> {
      let #(comment_end, next_offset, after) =
        scan_comment_end(rest, offset + 2)
      let next_acc = case slice_comment(all, offset, comment_end) {
        Ok(comment) ->
          case missing_reason(comment) {
            True -> [
              rule.error(
                message: "nolint directive is missing a reason",
                details: "Add `-- <reason>` after the rule name, e.g. `// nolint: rule_name -- Why this exception is required.`.",
                location: glance.Span(start: offset, end: comment_end),
              ),
              ..acc
            ]
            False -> acc
          }
        Error(Nil) -> acc
      }
      scan_code(all, after, next_offset, next_acc)
    }
    <<_, rest:bits>> -> scan_code(all, rest, offset + 1, acc)
    _ -> acc
  }
}

fn scan_string(
  all: BitArray,
  remaining: BitArray,
  offset: Int,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  case remaining {
    <<>> -> acc
    <<"\\", _, rest:bits>> -> scan_string(all, rest, offset + 2, acc)
    <<"\"", rest:bits>> -> scan_code(all, rest, offset + 1, acc)
    <<_, rest:bits>> -> scan_string(all, rest, offset + 1, acc)
    _ -> acc
  }
}

fn scan_comment_end(remaining: BitArray, offset: Int) -> #(Int, Int, BitArray) {
  case remaining {
    <<>> -> #(offset, offset, <<>>)
    <<"\n", rest:bits>> -> #(offset, offset + 1, rest)
    <<_, rest:bits>> -> scan_comment_end(rest, offset + 1)
    _ -> #(offset, offset, <<>>)
  }
}

fn slice_comment(all: BitArray, start: Int, end: Int) -> Result(String, Nil) {
  let length = end - start
  case bit_array.slice(all, start, length) {
    Ok(slice) ->
      case bit_array.to_string(slice) {
        Ok(text) -> Ok(text)
        Error(Nil) -> Error(Nil)
      }
    Error(Nil) -> Error(Nil)
  }
}

/// Whether `comment` (starting at `//`) is a glinter `// nolint:` or
/// `/// nolint:` directive without a non-empty `-- <reason>` explanation.
/// Module comments (`//// ...`) and ordinary prose starting with `nolint`
/// (without `:`) are not glinter directives.
fn missing_reason(comment: String) -> Bool {
  case directive_rest(comment) {
    Ok(rest) ->
      case string.split_once(rest, "--") {
        Ok(#(_, reason)) -> string.trim(reason) == ""
        Error(Nil) -> True
      }
    Error(Nil) -> False
  }
}

fn directive_rest(comment: String) -> Result(String, Nil) {
  let body = case comment {
    "////" <> _ -> Error(Nil)
    "///" <> rest -> Ok(string.trim(rest))
    "//" <> rest -> Ok(string.trim(rest))
    _ -> Error(Nil)
  }
  use trimmed <- result.try(body)
  case string.starts_with(trimmed, "nolint:") {
    True -> Ok(string.drop_start(trimmed, 7))
    False -> Error(Nil)
  }
}
