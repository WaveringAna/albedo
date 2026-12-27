//// Extensions bind only Erlang modules owned by the same extension.

import albedo_lint/index.{type Index}
import glance
import gleam/list
import glinter/rule

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_extension_external",
    default_severity: rule.Warning,
    run: fn(module, source) {
      index.extensions_of(index, source)
      |> list.flat_map(fn(extension) {
        let checked =
          rule.new(name: "albedo_extension_external")
          |> rule.with_simple_function_visitor(visitor: fn(definition, span) {
            list.filter_map(definition.attributes, fn(attribute) {
              check_external_attribute(index, extension, attribute, span)
            })
          })
        rule.visit_module(module:, schema: checked, source:).0
      })
      |> list.unique
    },
  )
}

fn check_external_attribute(
  index: Index,
  extension: String,
  attribute: glance.Attribute,
  span: glance.Span,
) -> Result(rule.RuleError, Nil) {
  case attribute {
    glance.Attribute(
      "external",
      [glance.Variable(_, "erlang"), glance.String(_, native), _],
    ) ->
      case index.native_owner(index, native) == Ok(extension) {
        True -> Error(Nil)
        False ->
          Ok(rule.error(
            message: native
              <> " is not an Erlang module owned by this extension",
            details: "Use a Gleam SDK helper or a workspace package such as albedo_clock instead of binding shared or OTP natives; keep extension-specific natives in the owning extension directory.",
            location: span,
          ))
      }
    _ -> Error(Nil)
  }
}
