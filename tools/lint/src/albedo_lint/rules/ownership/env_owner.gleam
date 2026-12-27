//// `albedo_env` owns OS environment access in albedo and its workspace
//// packages. Declaring another `@external(erlang, "os", ...)` binding for
//// `getenv`, `putenv`, `unsetenv`, or `env` outside `albedo_env` splits
//// unset-vs-empty handling and UTF-8 conversion across call sites.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import glinter/rule

const owner = "albedo_env"

const env_functions = ["getenv", "putenv", "unsetenv", "env"]

const edges: List(#(String, String)) = []

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_env_owner",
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
            rule.new(name: "albedo_env_owner")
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
          glance.String(_, "os"),
          glance.String(_, function),
        ],
      ) ->
        case
          list.contains(env_functions, function)
          && list.any(modules, fn(path) {
            !list.contains(edges, #(path, function))
          })
        {
          True ->
            Ok(rule.error(
              message: "os:" <> function <> " is an environment external",
              details: "Use albedo_env (lookup, get, set, unset, or all) instead of declaring another os environment external.",
              location: span,
            ))
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}
