//// `albedo_process/atomic` owns BEAM `atomics:*` access across albedo and its
//// workspace packages (robot-docs/gleam-lint.md, "Atomics ownership rule").
//// There are no exceptions outside `albedo_process/atomic`.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import glinter/rule

const name = "albedo_atomics_owner"

const owner = "albedo_process/atomic"

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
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
        _ -> check_module(module)
      }
    },
  )
}

fn check_module(module: glance.Module) -> List(rule.RuleError) {
  list.flat_map(module.functions, function_atomics_externals)
}

fn function_atomics_externals(
  definition: glance.Definition(glance.Function),
) -> List(rule.RuleError) {
  let location = definition.definition.location
  list.filter_map(definition.attributes, fn(attribute) {
    case attribute {
      glance.Attribute(
        "external",
        [
          glance.Variable(_, "erlang"),
          glance.String(_, "atomics"),
          glance.String(_, function),
        ],
      ) -> Ok(atomics_error(function, location))
      _ -> Error(Nil)
    }
  })
}

fn atomics_error(function: String, location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "atomics:"
      <> function
      <> " accesses BEAM atomics outside albedo_process/atomic",
    details: "Use albedo_process/atomic (new, new_unsigned, get, put, add, sub_get, compare_exchange) instead of declaring direct atomics externals.",
    location:,
  )
}
