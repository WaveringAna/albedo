//// A fact is decided on as the type its producer made, never recovered from
//// text (robot-docs/contributing.md, "decide on facts, not text"). This flags
//// `string.contains`, `starts_with` and `ends_with` on, `case` arms of string
//// literals over, and `==`/`!=` against a literal of, any value named like an
//// error or a message. Modules that decode external input once into types
//// are listed in `edges` with why.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import gleam/option.{type Option, None, Some}
import glinter/rule

/// What a value is called when it holds rendered words rather than a fact.
const fact_names = [
  "reason", "error", "message", "body", "detail", "summary", "notice",
  "explanation", "failure", "why",
]

const matchers = ["contains", "starts_with", "ends_with"]

/// Modules that read text from outside albedo, once, into types, by module
/// path. Each entry names the wire value it decodes.
const edges = [
  // Provider wires: each decodes its own error bodies and stream events.
  #("albedo_model/refusal", "OpenAI-compatible refusal bodies"),
  #("albedo_openai/chat", "OpenAI-compatible chat finish reasons"),
  #("albedo_anthropic/refusal", "Anthropic refusal bodies"),
  #("albedo_gemini/refusal", "Google generateContent refusal bodies"),
  #("albedo_gemini/stream", "Google generateContent finish reasons"),
  // Provider extensions that read their own refusal bodies and finish reasons.
  #("albedo_ext_bedrock/converse_stream", "Bedrock Converse stop reasons"),
  #("albedo_sdk/anthropic_files", "Anthropic Files API refusal bodies"),
  #("albedo_ext_opencode_zen/wire", "OpenCode Zen refusal bodies"),
  #("albedo_ext_perplexity/wire", "Perplexity refusal bodies"),
  // gleam_erlang reports a failed process.call only as panic text.
  #("albedo/http/transport/request_guard", "gleam_erlang call panics"),
]

pub fn rule(index: Index) -> rule.Rule {
  let checked =
    rule.new_with_context(name: "albedo_text_decisions", initial: None)
    |> rule.with_import_visitor(visitor: on_import)
    |> rule.with_expression_enter_visitor(visitor: on_expression)
  rule.module_rule_from_fn(
    name: "albedo_text_decisions",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let unchecked =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.filter_map(layout.module_of)
        |> list.unique
        |> list.any(fn(path) { !at_edge(path) })
      case unchecked {
        True -> rule.visit_module(module:, schema: checked, source:).0
        False -> []
      }
    },
  )
}

fn at_edge(path: String) -> Bool {
  list.any(edges, fn(edge) { path == edge.0 })
}

fn on_import(
  definition: glance.Definition(glance.Import),
  alias: Option(String),
) -> #(List(rule.RuleError), Option(String)) {
  let glance.Definition(definition: import_, ..) = definition
  case import_.module, import_.alias {
    "gleam/string", Some(glance.Named(name)) -> #([], Some(name))
    "gleam/string", _ -> #([], Some("string"))
    _, _ -> #([], alias)
  }
}

fn on_expression(
  expression: glance.Expression,
  span: glance.Span,
  alias: Option(String),
) -> #(List(rule.RuleError), Option(String)) {
  let found = case expression {
    glance.Call(_, function, [glance.UnlabelledField(subject), ..]) ->
      matched(alias, function, subject)
    glance.BinaryOperator(_, glance.Pipe, subject, glance.Call(_, function, _))
    | glance.BinaryOperator(_, glance.Pipe, subject, function) ->
      matched(alias, function, subject)
    glance.Case(_, subjects, clauses) -> literal_arms(subjects, clauses)
    glance.BinaryOperator(_, glance.Eq, left, right)
    | glance.BinaryOperator(_, glance.NotEq, left, right) ->
      compared(left, right)
    _ -> None
  }
  case found {
    Some(#(name, how)) -> #(
      [
        rule.error(
          message: how <> " on `" <> name <> "`",
          details: "Decide on the fact its producer had, carried as a type; a module that decodes outside text once belongs in text_decisions.edges, with why.",
          location: span,
        ),
      ],
      alias,
    )
    None -> #([], alias)
  }
}

/// `string.contains(subject, _)` and its siblings on a fact-named subject.
fn matched(
  alias: Option(String),
  function: glance.Expression,
  subject: glance.Expression,
) -> Option(#(String, String)) {
  case function, alias {
    glance.FieldAccess(_, glance.Variable(_, module), name), Some(string)
      if module == string
    ->
      case list.contains(matchers, name) {
        True ->
          fact_name(subject)
          |> option.map(fn(fact) { #(fact, "string." <> name) })
        False -> None
      }
    _, _ -> None
  }
}

/// A `case` whose arms match a fact-named subject against string literals.
fn literal_arms(
  subjects: List(glance.Expression),
  clauses: List(glance.Clause),
) -> Option(#(String, String)) {
  subjects
  |> list.index_map(fn(subject, position) { #(position, subject) })
  |> list.find_map(fn(entry) {
    let #(position, subject) = entry
    case fact_name(subject) {
      Some(name) ->
        case list.any(clauses, arm_matches_text(_, position)) {
          True -> Ok(#(name, "a case arm of string literals"))
          False -> Error(Nil)
        }
      None -> Error(Nil)
    }
  })
  |> option.from_result
}

fn arm_matches_text(clause: glance.Clause, position: Int) -> Bool {
  list.any(clause.patterns, fn(patterns) {
    case list.drop(patterns, position) {
      [pattern, ..] -> textual(pattern)
      [] -> False
    }
  })
}

fn textual(pattern: glance.Pattern) -> Bool {
  case pattern {
    glance.PatternString(_, value) -> value != ""
    glance.PatternConcatenate(..) -> True
    glance.PatternAssignment(_, pattern, _) -> textual(pattern)
    _ -> False
  }
}

fn compared(
  left: glance.Expression,
  right: glance.Expression,
) -> Option(#(String, String)) {
  case left, right {
    subject, glance.String(_, value)
    | glance.String(_, value), subject
      if value != ""
    -> fact_name(subject) |> option.map(fn(name) { #(name, "== on a literal") })
    _, _ -> None
  }
}

fn fact_name(subject: glance.Expression) -> Option(String) {
  let name = case subject {
    glance.Variable(_, name) -> Some(name)
    glance.FieldAccess(_, _, label) -> Some(label)
    _ -> None
  }
  case name {
    Some(name) ->
      case list.contains(fact_names, name) {
        True -> Some(name)
        False -> None
      }
    None -> None
  }
}
