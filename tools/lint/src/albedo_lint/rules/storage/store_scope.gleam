//// Lexical scope binding and scoped expression traversal for
//// `albedo_store_discipline`.

import glance
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}

pub type Binding {
  Value
  Callback(expression: glance.Expression, scope: Scope)
}

pub type Scope {
  Scope(locals: Dict(String, Binding))
}

pub fn empty() -> Scope {
  Scope(locals: dict.new())
}

pub fn bind_function_parameters(
  scope: Scope,
  parameters: List(glance.FunctionParameter),
) -> Scope {
  list.fold(parameters, scope, fn(acc, parameter) {
    case parameter.name {
      glance.Named(var) -> bind_value(acc, var)
      glance.Discarded(_) -> acc
    }
  })
}

pub fn bind_fn_parameters(
  scope: Scope,
  parameters: List(glance.FnParameter),
) -> Scope {
  list.fold(parameters, scope, fn(acc, parameter) {
    case parameter.name {
      glance.Named(var) -> bind_value(acc, var)
      glance.Discarded(_) -> acc
    }
  })
}

pub fn bind_use_patterns(
  scope: Scope,
  patterns: List(glance.UsePattern),
) -> Scope {
  list.fold(patterns, scope, fn(acc, use_pattern) {
    bind_pattern(acc, use_pattern.pattern)
  })
}

pub fn bind_assignment(
  scope: Scope,
  pattern: glance.Pattern,
  value: glance.Expression,
) -> Scope {
  case pattern {
    glance.PatternVariable(_, var) ->
      case is_callback_value(value) {
        True ->
          Scope(locals: dict.insert(scope.locals, var, Callback(value, scope)))
        False -> bind_value(scope, var)
      }
    _ -> bind_pattern(scope, pattern)
  }
}

pub fn bind_clause_patterns(
  scope: Scope,
  patterns: List(List(glance.Pattern)),
) -> Scope {
  list.fold(patterns, scope, fn(acc, alternative) {
    list.fold(alternative, acc, bind_pattern)
  })
}

fn is_callback_value(expression: glance.Expression) -> Bool {
  case expression {
    glance.Fn(..)
    | glance.FnCapture(..)
    | glance.FieldAccess(..)
    | glance.Variable(..)
    | glance.Block(..) -> True
    _ -> False
  }
}

fn bind_value(scope: Scope, var: String) -> Scope {
  Scope(locals: dict.insert(scope.locals, var, Value))
}

fn bind_pattern(scope: Scope, pattern: glance.Pattern) -> Scope {
  case pattern {
    glance.PatternVariable(_, var) -> bind_value(scope, var)
    glance.PatternAssignment(_, inner, var) ->
      bind_pattern(bind_value(scope, var), inner)
    glance.PatternTuple(_, elements) -> list.fold(elements, scope, bind_pattern)
    glance.PatternList(_, elements, tail) ->
      bind_optional_pattern(list.fold(elements, scope, bind_pattern), tail)
    glance.PatternVariant(arguments:, ..) ->
      bind_variant_arguments(scope, arguments)
    glance.PatternConcatenate(_, _, prefix, rest) ->
      bind_concatenate_pattern(scope, prefix, rest)
    glance.PatternBitString(_, segments) ->
      list.fold(segments, scope, fn(acc, segment) {
        bind_pattern(acc, segment.0)
      })
    glance.PatternInt(..)
    | glance.PatternFloat(..)
    | glance.PatternString(..)
    | glance.PatternDiscard(..) -> scope
  }
}

fn bind_optional_pattern(
  scope: Scope,
  pattern: Option(glance.Pattern),
) -> Scope {
  case pattern {
    Some(rest) -> bind_pattern(scope, rest)
    None -> scope
  }
}

fn bind_variant_arguments(
  scope: Scope,
  arguments: List(glance.Field(glance.Pattern)),
) -> Scope {
  list.fold(arguments, scope, fn(acc, field) {
    case field {
      glance.LabelledField(item:, ..) | glance.UnlabelledField(item) ->
        bind_pattern(acc, item)
      glance.ShorthandField(name, _) -> bind_value(acc, name)
    }
  })
}

fn bind_concatenate_pattern(
  scope: Scope,
  prefix: Option(glance.AssignmentName),
  rest: glance.AssignmentName,
) -> Scope {
  let scope = case prefix {
    Some(glance.Named(var)) -> bind_value(scope, var)
    _ -> scope
  }
  case rest {
    glance.Named(var) -> bind_value(scope, var)
    glance.Discarded(_) -> scope
  }
}

pub fn final_block_expression(
  statements: List(glance.Statement),
  scope: Scope,
) -> Result(#(glance.Expression, Scope), Nil) {
  case statements {
    [] -> Error(Nil)
    [glance.Expression(expr)] -> Ok(#(expr, scope))
    [glance.Assignment(pattern:, value:, ..), ..rest] ->
      final_block_expression(rest, bind_assignment(scope, pattern, value))
    [glance.Use(patterns:, ..), ..rest] ->
      final_block_expression(rest, bind_use_patterns(scope, patterns))
    [_, ..rest] -> final_block_expression(rest, scope)
  }
}

pub fn scoped_in_body(
  body: List(glance.Statement),
  scope: Scope,
) -> List(#(glance.Expression, Scope)) {
  case body {
    [] -> []
    [glance.Use(patterns:, function:, ..), ..rest] -> {
      let from_fn = scoped_within(function, scope)
      let next_scope = bind_use_patterns(scope, patterns)
      list.append(from_fn, scoped_in_body(rest, next_scope))
    }
    [glance.Assignment(kind:, pattern:, value:, ..), ..rest] -> {
      let from_val = scoped_within(value, scope)
      let from_msg = case kind {
        glance.LetAssert(message) -> scoped_optional(message, scope)
        glance.Let -> []
      }
      let next_scope = bind_assignment(scope, pattern, value)
      list.flatten([from_val, from_msg, scoped_in_body(rest, next_scope)])
    }
    [glance.Expression(expression), ..rest] ->
      list.append(scoped_within(expression, scope), scoped_in_body(rest, scope))
    [glance.Assert(_, expression, message), ..rest] ->
      list.flatten([
        scoped_within(expression, scope),
        scoped_optional(message, scope),
        scoped_in_body(rest, scope),
      ])
  }
}

fn scoped_optional(
  expression: Option(glance.Expression),
  scope: Scope,
) -> List(#(glance.Expression, Scope)) {
  case expression {
    Some(expr) -> scoped_within(expr, scope)
    None -> []
  }
}

fn scoped_fields(
  fields: List(glance.Field(glance.Expression)),
  scope: Scope,
) -> List(#(glance.Expression, Scope)) {
  list.flat_map(fields, fn(field) {
    case field {
      glance.LabelledField(item:, ..) | glance.UnlabelledField(item) ->
        scoped_within(item, scope)
      glance.ShorthandField(..) -> []
    }
  })
}

fn scoped_within(
  expression: glance.Expression,
  scope: Scope,
) -> List(#(glance.Expression, Scope)) {
  let inner = case expression {
    glance.Int(..)
    | glance.Float(..)
    | glance.String(..)
    | glance.Variable(..) -> []
    glance.NegateInt(_, value) | glance.NegateBool(_, value) ->
      scoped_within(value, scope)
    glance.Block(_, body) -> scoped_in_body(body, scope)
    glance.Panic(_, message) | glance.Todo(_, message) ->
      scoped_optional(message, scope)
    glance.Tuple(_, elements) ->
      list.flat_map(elements, scoped_within(_, scope))
    glance.List(_, elements, rest) ->
      list.append(
        list.flat_map(elements, scoped_within(_, scope)),
        scoped_optional(rest, scope),
      )
    glance.Fn(arguments:, body:, ..) -> {
      let fn_scope = bind_fn_parameters(scope, arguments)
      scoped_in_body(body, fn_scope)
    }
    glance.RecordUpdate(record:, fields:, ..) ->
      list.append(
        scoped_within(record, scope),
        list.flat_map(fields, fn(field) { scoped_optional(field.item, scope) }),
      )
    glance.FieldAccess(_, container, _) -> scoped_within(container, scope)
    glance.Call(_, function, arguments) ->
      list.append(
        scoped_within(function, scope),
        scoped_fields(arguments, scope),
      )
    glance.TupleIndex(_, tuple, _) -> scoped_within(tuple, scope)
    glance.FnCapture(_, _, function, before, after) ->
      list.append(
        scoped_within(function, scope),
        scoped_fields(list.append(before, after), scope),
      )
    glance.BitString(_, segments) -> scoped_bit_string(segments, scope)
    glance.Case(_, subjects, clauses) ->
      list.append(
        list.flat_map(subjects, scoped_within(_, scope)),
        list.flat_map(clauses, fn(clause) {
          let clause_scope = bind_clause_patterns(scope, clause.patterns)
          list.append(
            scoped_optional(clause.guard, clause_scope),
            scoped_within(clause.body, clause_scope),
          )
        }),
      )
    glance.BinaryOperator(_, _, left, right) ->
      list.append(scoped_within(left, scope), scoped_within(right, scope))
    glance.Echo(_, value, message) ->
      list.append(
        scoped_optional(value, scope),
        scoped_optional(message, scope),
      )
  }
  [#(expression, scope), ..inner]
}

fn scoped_bit_string(
  segments: List(
    #(glance.Expression, List(glance.BitStringSegmentOption(glance.Expression))),
  ),
  scope: Scope,
) -> List(#(glance.Expression, Scope)) {
  list.flat_map(segments, fn(segment) {
    list.append(
      scoped_within(segment.0, scope),
      list.flat_map(segment.1, fn(option) {
        case option {
          glance.SizeValueOption(size) -> scoped_within(size, scope)
          _ -> []
        }
      }),
    )
  })
}

pub fn expression_span(expression: glance.Expression) -> glance.Span {
  case expression {
    glance.Int(span, _)
    | glance.Float(span, _)
    | glance.String(span, _)
    | glance.Variable(span, _)
    | glance.NegateInt(span, _)
    | glance.NegateBool(span, _)
    | glance.Block(span, _)
    | glance.Panic(span, _)
    | glance.Todo(span, _)
    | glance.Tuple(span, _)
    | glance.List(span, _, _)
    | glance.Fn(span, _, _, _)
    | glance.RecordUpdate(span, _, _, _, _)
    | glance.FieldAccess(span, _, _)
    | glance.Call(span, _, _)
    | glance.TupleIndex(span, _, _)
    | glance.FnCapture(span, _, _, _, _)
    | glance.BitString(span, _)
    | glance.Case(span, _, _)
    | glance.BinaryOperator(span, _, _, _)
    | glance.Echo(span, _, _) -> span
  }
}
