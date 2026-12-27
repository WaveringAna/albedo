//// Every expression in a module, for rules that match an expression wherever
//// it appears. glinter's expression visitors skip some positions (`assert`
//// and `let assert` messages, bit array size options, and constant values),
//// so a rule built on them misses a call or reference written there.

import glance
import gleam/list
import gleam/option.{type Option, None, Some}

/// Every expression in the module: function bodies and constant values,
/// including positions glinter's expression visitors skip, such as `assert`
/// and `let assert` messages and bit array size options.
pub fn in_module(module: glance.Module) -> List(glance.Expression) {
  list.append(
    list.flat_map(module.functions, fn(definition) {
      in_body(definition.definition.body)
    }),
    list.flat_map(module.constants, fn(definition) {
      within(definition.definition.value)
    }),
  )
}

/// Every unqualified import and qualified reference (`qualifier.member`) to
/// `target_module.member` in `module`, resolving import aliases and the
/// `default_qualifier`.
///
/// Every `qualifier.member` naming an import counts, even when a local shares
/// the qualifier: Gleam falls back to the module when the local's type has no
/// such field, and the lint has no types to tell the two apart.
pub fn member_references(
  module: glance.Module,
  target_module: String,
  default_qualifier: String,
  member: String,
) -> List(glance.Span) {
  let unqualified =
    list.flat_map(module.imports, fn(definition) {
      let imported = definition.definition
      case imported.module == target_module {
        True ->
          list.filter_map(imported.unqualified_values, fn(value) {
            case value.name == member {
              True -> Ok(imported.location)
              False -> Error(Nil)
            }
          })
        False -> []
      }
    })
  let qualifiers =
    list.filter_map(module.imports, fn(definition) {
      let imported = definition.definition
      case imported.module == target_module, imported.alias {
        True, Some(glance.Named(alias)) -> Ok(alias)
        True, None -> Ok(default_qualifier)
        _, _ -> Error(Nil)
      }
    })
  let qualified = case qualifiers {
    [] -> []
    _ ->
      list.filter_map(in_module(module), fn(expression) {
        case expression {
          glance.FieldAccess(span, glance.Variable(_, qualifier), function)
            if function == member
          ->
            case list.contains(qualifiers, qualifier) {
              True -> Ok(span)
              False -> Error(Nil)
            }
          _ -> Error(Nil)
        }
      })
  }
  list.append(unqualified, qualified)
}

/// Every expression in a list of statements.
pub fn in_body(body: List(glance.Statement)) -> List(glance.Expression) {
  fold_body(body, [], collect) |> list.reverse
}

/// `expression` and every expression inside it.
pub fn within(expression: glance.Expression) -> List(glance.Expression) {
  collect(expression, []) |> list.reverse
}

fn collect(
  expression: glance.Expression,
  acc: List(glance.Expression),
) -> List(glance.Expression) {
  fold_children(expression, [expression, ..acc], collect)
}

pub fn fold_body(
  body: List(glance.Statement),
  acc: a,
  visit: fn(glance.Expression, a) -> a,
) -> a {
  list.fold(body, acc, fn(acc, statement) {
    fold_statement(statement, acc, visit)
  })
}

/// Visit the value and any failure message before binding the statement's names.
pub fn fold_statement(
  statement: glance.Statement,
  acc: a,
  visit: fn(glance.Expression, a) -> a,
) -> a {
  case statement {
    glance.Expression(expression) -> visit(expression, acc)
    glance.Assert(_, value, message)
    | glance.Assignment(kind: glance.LetAssert(message), value:, ..) ->
      fold_optional(message, visit(value, acc), visit)
    glance.Assignment(kind: glance.Let, value:, ..) -> visit(value, acc)
    glance.Use(function:, ..) -> visit(function, acc)
  }
}

fn fold_optional(
  expression: Option(glance.Expression),
  acc: a,
  visit: fn(glance.Expression, a) -> a,
) -> a {
  case expression {
    Some(expression) -> visit(expression, acc)
    None -> acc
  }
}

pub fn fold_elements(
  elements: List(glance.Expression),
  acc: a,
  visit: fn(glance.Expression, a) -> a,
) -> a {
  list.fold(elements, acc, fn(acc, item) { visit(item, acc) })
}

pub fn fold_fields(
  fields: List(glance.Field(glance.Expression)),
  acc: a,
  visit: fn(glance.Expression, a) -> a,
) -> a {
  list.fold(fields, acc, fn(acc, field) {
    case field {
      glance.LabelledField(item:, ..) | glance.UnlabelledField(item) ->
        visit(item, acc)
      glance.ShorthandField(..) -> acc
    }
  })
}

pub fn fold_clause(
  clause: glance.Clause,
  acc: a,
  visit: fn(glance.Expression, a) -> a,
) -> a {
  visit(clause.body, fold_optional(clause.guard, acc, visit))
}

/// Clause bindings apply to both the guard and the body, never to a sibling.
pub fn fold_scoped_case(
  subjects: List(glance.Expression),
  clauses: List(glance.Clause),
  scope: scope,
  acc: a,
  bind: fn(scope, List(List(glance.Pattern))) -> scope,
  visit: fn(glance.Expression, scope, a) -> a,
) -> a {
  let acc =
    fold_elements(subjects, acc, fn(item, acc) { visit(item, scope, acc) })
  list.fold(clauses, acc, fn(acc, clause) {
    let inner = bind(scope, clause.patterns)
    fold_clause(clause, acc, fn(item, acc) { visit(item, inner, acc) })
  })
}

/// Visit immediate children in source order. Rules that track bindings handle
/// blocks, functions and case clauses in their own scope before falling back here.
pub fn fold_children(
  expression: glance.Expression,
  acc: a,
  visit: fn(glance.Expression, a) -> a,
) -> a {
  case expression {
    glance.Int(..)
    | glance.Float(..)
    | glance.String(..)
    | glance.Variable(..) -> acc
    glance.NegateInt(_, value)
    | glance.NegateBool(_, value)
    | glance.FieldAccess(_, value, _)
    | glance.TupleIndex(_, value, _) -> visit(value, acc)
    glance.Block(_, body) | glance.Fn(body:, ..) -> fold_body(body, acc, visit)
    glance.Panic(_, message) | glance.Todo(_, message) ->
      fold_optional(message, acc, visit)
    glance.Tuple(_, elements) -> fold_elements(elements, acc, visit)
    glance.List(_, elements, rest) ->
      fold_optional(rest, fold_elements(elements, acc, visit), visit)
    glance.RecordUpdate(record:, fields:, ..) ->
      list.fold(fields, visit(record, acc), fn(acc, field) {
        fold_optional(field.item, acc, visit)
      })
    glance.Call(_, function, arguments) ->
      fold_fields(arguments, visit(function, acc), visit)
    glance.FnCapture(_, _, function, before, after) -> {
      let acc = fold_fields(before, visit(function, acc), visit)
      fold_fields(after, acc, visit)
    }
    glance.BitString(_, segments) -> fold_bit_string(segments, acc, visit)
    glance.Case(_, subjects, clauses) -> {
      let acc = fold_elements(subjects, acc, visit)
      list.fold(clauses, acc, fn(acc, clause) {
        fold_clause(clause, acc, visit)
      })
    }
    glance.BinaryOperator(_, _, left, right) -> visit(right, visit(left, acc))
    glance.Echo(_, value, message) ->
      fold_optional(message, fold_optional(value, acc, visit), visit)
  }
}

/// Visit each bit-string value before its size expressions, in source order.
fn fold_bit_string(
  segments: List(
    #(glance.Expression, List(glance.BitStringSegmentOption(glance.Expression))),
  ),
  acc: a,
  visit: fn(glance.Expression, a) -> a,
) -> a {
  list.fold(segments, acc, fn(acc, segment) {
    let acc = visit(segment.0, acc)
    list.fold(segment.1, acc, fn(acc, option) {
      case option {
        glance.SizeValueOption(size) -> visit(size, acc)
        _ -> acc
      }
    })
  })
}
