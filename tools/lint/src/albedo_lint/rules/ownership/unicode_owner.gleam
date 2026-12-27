//// `albedo_bytes` and `albedo_bytes/text` own native UTF-8 conversion through
//// `unicode:characters_to_binary` in albedo and its workspace packages. Direct
//// bindings silently return Erlang error tuples disguised as Gleam strings
//// when given invalid or incomplete Unicode.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import glinter/rule

const owners = ["albedo_bytes", "albedo_bytes/text"]

/// Leaf workspace packages that sit below `albedo_bytes`:
/// - `albedo_env`: tier 0 environment package below `albedo_bytes`.
/// - `albedo_protect`: tier 0 crash-boundary package that `albedo_bytes` depends on.
/// - `aws_event_stream`: tier 0 standalone wire-framing package below `albedo_bytes`.
const edges = ["albedo_env", "albedo_protect", "aws_event_stream"]

pub fn rule(index: Index) -> rule.Rule {
  let checked =
    rule.new(name: "albedo_unicode_owner")
    |> rule.with_simple_function_visitor(visitor: on_function)
  rule.module_rule_from_fn(
    name: "albedo_unicode_owner",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let unchecked =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.filter_map(layout.module_of)
        |> list.unique
        |> list.any(fn(path) {
          !list.contains(owners, path) && !list.contains(edges, path)
        })
      case unchecked {
        True -> rule.visit_module(module:, schema: checked, source:).0
        False -> []
      }
    },
  )
}

fn on_function(
  definition: glance.Definition(glance.Function),
  span: glance.Span,
) -> List(rule.RuleError) {
  list.filter_map(definition.attributes, fn(attribute) {
    case attribute {
      glance.Attribute(
        "external",
        [
          glance.Variable(_, "erlang"),
          glance.String(_, "unicode"),
          glance.String(_, "characters_to_binary"),
        ],
      ) ->
        Ok(rule.error(
          message: "unicode:characters_to_binary converts native text directly",
          details: "Use albedo_bytes/text (from_characters or to_string), albedo_bytes.utf8, or gleam/erlang/charlist.to_string instead.",
          location: span,
        ))
      _ -> Error(Nil)
    }
  })
}
