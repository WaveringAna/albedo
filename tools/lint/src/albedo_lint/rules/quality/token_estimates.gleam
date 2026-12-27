//// Token counts come from `albedo_model/size`, which owns the bytes-per-token
//// estimate (robot-docs/contributing.md, "decide on facts, not text"). Dividing
//// the length of a text by 3 or 4, the bytes a token is taken to hold, or
//// defining an `estimate_*` function, anywhere else grows a second estimator
//// that drifts from it.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import gleam/string
import glinter/rule

/// The module that owns the estimate, wherever its source lives.
const owner = "albedo_model/size"

const length_functions = ["byte_size", "code_unit_size", "length"]

pub fn rule(index: Index) -> rule.Rule {
  let checked =
    rule.new(name: "albedo_token_estimates")
    |> rule.with_function_visitor(visitor: on_function)
    |> rule.with_expression_enter_visitor(visitor: on_expression)
  rule.module_rule_from_fn(
    name: "albedo_token_estimates",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let unchecked =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.filter_map(layout.module_of)
        |> list.unique
        |> list.any(fn(path) { path != owner })
      case unchecked {
        True -> rule.visit_module(module:, schema: checked, source:).0
        False -> []
      }
    },
  )
}

fn on_function(
  definition: glance.Definition(glance.Function),
  _span: glance.Span,
  context: Nil,
) -> #(List(rule.RuleError), Nil) {
  let glance.Definition(definition: function, ..) = definition
  case string.starts_with(function.name, "estimate_") {
    True -> #(
      [
        rule.error(
          message: "`" <> function.name <> "` estimates tokens outside size",
          details: "Ask albedo_model/size for the estimate; it owns the bytes-per-token figure.",
          location: function.location,
        ),
      ],
      context,
    )
    False -> #([], context)
  }
}

fn on_expression(
  expression: glance.Expression,
  span: glance.Span,
  context: Nil,
) -> #(List(rule.RuleError), Nil) {
  case expression {
    glance.BinaryOperator(_, glance.DivInt, measured, divisor)
    | glance.BinaryOperator(_, glance.DivFloat, measured, divisor) ->
      case bytes_per_token(divisor) && measures(measured) {
        True -> #(
          [
            rule.error(
              message: "a length divided by a bytes-per-token figure",
              details: "Ask albedo_model/size for a token estimate; it owns the bytes-per-token figure.",
              location: span,
            ),
          ],
          context,
        )
        False -> #([], context)
      }
    _ -> #([], context)
  }
}

/// The 3 or 4 bytes a token is estimated to hold, as an integer or a float.
fn bytes_per_token(divisor: glance.Expression) -> Bool {
  case divisor {
    glance.Int(_, value) -> value == "3" || value == "4"
    glance.Float(_, value) ->
      string.starts_with(value, "3.") || string.starts_with(value, "4.")
    _ -> False
  }
}

/// Whether the arithmetic in `expression` is built on the length of something.
fn measures(expression: glance.Expression) -> Bool {
  case expression {
    glance.Call(_, function, arguments) ->
      length_call(function)
      || list.any(arguments, fn(argument) {
        case argument {
          glance.LabelledField(_, _, value) | glance.UnlabelledField(value) ->
            measures(value)
          glance.ShorthandField(..) -> False
        }
      })
    glance.BinaryOperator(_, _, left, right) ->
      measures(left) || measures(right)
    glance.Block(_, statements) ->
      list.any(statements, fn(statement) {
        case statement {
          glance.Expression(inner) -> measures(inner)
          _ -> False
        }
      })
    glance.NegateInt(_, inner) -> measures(inner)
    _ -> False
  }
}

fn length_call(function: glance.Expression) -> Bool {
  case function {
    glance.FieldAccess(_, _, name) | glance.Variable(_, name) ->
      list.contains(length_functions, name)
    _ -> False
  }
}
