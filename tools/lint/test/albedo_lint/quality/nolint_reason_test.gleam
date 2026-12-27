//// Parser-based tests for `albedo_nolint_reason`.

import albedo_lint/rules/quality/nolint_reason
import argv
import glance
import gleam/bit_array
import gleam/io
import gleam/list
import gleam/string
import glinter/rule

pub fn main() -> Nil {
  let _ = argv.load().arguments
  run()
}

pub fn run() -> Nil {
  // Valid nolint comments with a non-empty reason after `--`.
  check(
    "// nolint: albedo_text_scalars -- Page offsets count graphemes.\npub fn a() -> Nil { Nil }\n",
    [],
  )
  check(
    "// nolint: rule_a, rule_b -- Explain why both suppressions apply.\npub fn a() -> Nil { Nil }\n",
    [],
  )
  check(
    "/// nolint: avoid_panic -- Doc comment directive with reason.\npub fn a() -> Nil { Nil }\n",
    [],
  )
  check(
    "pub fn a() -> Nil {\n  // nolint: avoid_panic -- Inline comment still has a reason.\n  Nil\n}\n",
    [],
  )

  // Missing reason or empty reason after `--`.
  check("// nolint: albedo_text_scalars\npub fn a() -> Nil { Nil }\n", [
    "// nolint: albedo_text_scalars",
  ])
  check("// nolint: rule_a, rule_b\npub fn a() -> Nil { Nil }\n", [
    "// nolint: rule_a, rule_b",
  ])
  check("// nolint: albedo_text_scalars --\npub fn a() -> Nil { Nil }\n", [
    "// nolint: albedo_text_scalars --",
  ])
  check(
    "// nolint: albedo_text_scalars --   \t  \npub fn a() -> Nil { Nil }\n",
    ["// nolint: albedo_text_scalars --   \t  "],
  )
  check("//nolint: avoid_panic\npub fn a() -> Nil { Nil }\n", [
    "//nolint: avoid_panic",
  ])
  check("/// nolint: avoid_panic\npub fn a() -> Nil { Nil }\n", [
    "/// nolint: avoid_panic",
  ])
  check("pub fn a() -> Int {\n  1 // nolint: avoid_panic\n}\n", [
    "// nolint: avoid_panic",
  ])

  // Strings (single-line, escaped quotes, and multi-line) are not comments.
  check("pub const a = \"// nolint: avoid_panic\"\n", [])
  check("pub const a = \"escaped \\\" // nolint: avoid_panic\"\n", [])
  check("pub const a = \"line one\n// nolint: avoid_panic\nline three\"\n", [])
  check(
    "pub const a = \"escaped backslash \\\\\"\n// nolint: avoid_panic\npub fn b() -> Nil { Nil }\n",
    ["// nolint: avoid_panic"],
  )

  // Ordinary comments that discuss nolint in prose and module doc comments
  // (`//// ...`) are not glinter directives.
  check(
    "// Explain nolint directives in prose.\npub fn a() -> Nil { Nil }\n",
    [],
  )
  check(
    "// nolint is the directive used here.\npub fn a() -> Nil { Nil }\n",
    [],
  )
  check("//// nolint: avoid_panic\npub fn a() -> Nil { Nil }\n", [])

  // Quotes inside a comment do not confuse subsequent comment scanning.
  check(
    "// Don't open a \"string\" inside a comment.\n// nolint: avoid_panic\npub fn a() -> Nil { Nil }\n",
    ["// nolint: avoid_panic"],
  )

  // Multi-byte UTF-8 characters before the comment keep byte offsets exact.
  check(
    "pub const greeting = \"héllo — world\"\n// nolint: avoid_panic\npub fn a() -> Nil { Nil }\n",
    ["// nolint: avoid_panic"],
  )

  // Multiple missing-reason directives in one file are all reported in order.
  check(
    "// nolint: first\npub fn a() -> Nil {\n  // nolint: second --\n  // nolint: ok_one -- Valid reason.\n  Nil\n}\n",
    ["// nolint: first", "// nolint: second --"],
  )
}

fn check(source: String, expected_spans: List(String)) -> Nil {
  let assert Ok(module) = glance.module(source)
  let errors = rule.run_on_module(nolint_reason.rule(), module, source)
  let actual =
    list.map(errors, fn(err) { slice_span(source, rule.error_location(err)) })
  case actual == expected_spans {
    True -> Nil
    False -> {
      io.println_error(
        "expected "
        <> string.inspect(expected_spans)
        <> ", found "
        <> string.inspect(actual)
        <> " for source:\n"
        <> source,
      )
      panic as "unexpected nolint_reason findings"
    }
  }
}

fn slice_span(source: String, span: glance.Span) -> String {
  let bytes = bit_array.from_string(source)
  case bit_array.slice(bytes, span.start, span.end - span.start) {
    Ok(sliced) ->
      case bit_array.to_string(sliced) {
        Ok(text) -> text
        Error(_) -> ""
      }
    Error(_) -> ""
  }
}
