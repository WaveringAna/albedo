//// `albedo_bytes` owns Erlang `base64:*` bindings across albedo and its
//// workspace packages (robot-docs/gleam-lint.md, "Base64 ownership rule").
//// There are no exceptions outside `albedo_bytes`.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import glinter/rule

const name = "albedo_base64_owner"

const owner = "albedo_bytes"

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
  list.flat_map(module.functions, function_base64_externals)
}

fn function_base64_externals(
  definition: glance.Definition(glance.Function),
) -> List(rule.RuleError) {
  let location = definition.definition.location
  list.filter_map(definition.attributes, fn(attribute) {
    case attribute {
      glance.Attribute(
        "external",
        [
          glance.Variable(_, "erlang"),
          glance.String(_, "base64"),
          glance.String(_, function),
        ],
      ) -> Ok(base64_error(function, location))
      _ -> Error(Nil)
    }
  })
}

fn base64_error(function: String, location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "base64:"
      <> function
      <> " accesses Erlang base64 outside albedo_bytes",
    details: "Use albedo_bytes (base64_decode or base64_url_decode) or gleam/bit_array (base64_encode, base64_decode, base64_url_encode) instead of declaring direct base64 externals.",
    location:,
  )
}
