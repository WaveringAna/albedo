//// `albedo_bytes/term_codec` owns Erlang external term encoding and decoding
//// in albedo and its workspace packages. Keeping `term_to_binary` and
//// `binary_to_term` in one owner ensures persisted reads use `[safe]` decoding
//// and consistent error handling.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import glinter/rule

const owner = "albedo_bytes/term_codec"

const term_functions = ["term_to_binary", "binary_to_term"]

/// Edge modules outside `albedo_bytes/term_codec` allowed specific external
/// term bindings:
/// - `albedo/assembly/composition/extension_cache` (`binary_to_term`): decodes the
///   sealed-build extension cache containing closures of beam modules not yet
///   loaded, which `binary_to_term([safe])` refuses.
const edges = [
  #("albedo/assembly/composition/extension_cache", "binary_to_term"),
]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_term_codec",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let modules =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.filter_map(layout.module_of)
        |> list.unique
        |> list.filter(fn(path) { path != owner })
      case modules {
        [] -> []
        _ -> {
          let checked =
            rule.new(name: "albedo_term_codec")
            |> rule.with_simple_function_visitor(visitor: fn(definition, span) {
              on_function(definition, span, modules)
            })
          rule.visit_module(module:, schema: checked, source:).0
        }
      }
    },
  )
}

fn on_function(
  definition: glance.Definition(glance.Function),
  span: glance.Span,
  modules: List(String),
) -> List(rule.RuleError) {
  list.filter_map(definition.attributes, fn(attribute) {
    case attribute {
      glance.Attribute(
        "external",
        [
          glance.Variable(_, "erlang"),
          glance.String(_, "erlang"),
          glance.String(_, function),
        ],
      ) ->
        case
          list.contains(term_functions, function)
          && list.any(modules, fn(path) {
            !list.contains(edges, #(path, function))
          })
        {
          True ->
            Ok(rule.error(
              message: "erlang:" <> function <> " is an external term binding",
              details: "Use albedo_bytes/term_codec instead of declaring another erlang external term binding.",
              location: span,
            ))
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}
