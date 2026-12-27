//// Which host capabilities a module reads from the contexts the host hands
//// extensions (robot-docs/extensions.md, "Extension capabilities"). A read
//// is a field access on a variable whose type is a known context, or a
//// record pattern of a context that binds a capability field.
////
//// Gleam's types are not available to a lint, so a variable's context type
//// comes from what the source says: a parameter or `let` annotation, an
//// alias of a known variable, or the callback position of an anonymous
//// function the SDK calls with a context, such as a `StartupPlugin`'s
//// callback or a host route's handler. A context passed to a helper reaches
//// the helper's annotated parameter, so the helper's reads count as well.
////
//// A call of an SDK function that grants a capability's authority to a
//// caller holding only a store counts as a read too. A call of an SDK
//// function that reads a session's history (`session_functions`) needs the
//// capability only for a session its handle is not bound to, which the
//// lint cannot tell from a variable, so it counts as an optional read: it
//// uses a declaration, but its absence is a finding only when the handle
//// passed is the `storage` of a context that carries no session.
////
//// `session_functions` also names fields of SDK records the host builds,
//// such as `input.Inbox`'s `waiting`. A variable annotated with such a
//// record, bound to a context field that holds one, or the field read
//// through a context, as `daemon.inbox.waiting`, reads that field the same
//// way. A `command.StateOp` constructor `session_functions` lists needs its
//// capability outright in a module that reaches `Daemon.session_state`, or
//// the `session_state` of any context with no session, in any way: that
//// context serves a session the service's handle is not bound to. The lint
//// does not follow values to the call, so every listed constructor the
//// module names, in a function or a constant, counts.
////
//// The capability names, the field mapping, the function mapping, the
//// context types, and the SDK's callback and route positions are read from
//// the SDK's source (`albedo_lint/capability_table`), so the lint and the
//// host gate share one table.

import albedo_lint/capability_table.{type Table}
import albedo_lint/expressions
import glance
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A capability field read, with the context type it was read from.
pub type Read {
  Read(
    capability: String,
    field: String,
    context: String,
    location: glance.Span,
    /// A history read through a handle that may be bound to the session it
    /// reads: it counts as a use of a declaration, but a missing one is not
    /// a finding.
    optional: Bool,
  )
}

type Scope {
  Scope(table: Table, names: capability_table.Names)
}

/// Variables known to hold a context, to the context's message name.
type Env =
  Dict(String, String)

/// Every capability read in `module`.
pub fn reads(module: glance.Module, table: Table) -> List(Read) {
  function_reads_in(module, table) |> list.flat_map(fn(entry) { entry.1 })
}

/// The capability reads in each of `module`'s functions and constants, by
/// name.
pub fn function_reads_in(
  module: glance.Module,
  table: Table,
) -> List(#(String, List(Read))) {
  let scope = Scope(table, capability_table.names(module))
  let found =
    list.map(module.functions, fn(definition) {
      let function = definition.definition
      let env =
        list.fold(function.parameters, dict.new(), fn(env, parameter) {
          bind_name(env, parameter.name, annotated(scope, parameter.type_))
        })
      let env = case returns_routes(scope, function.return) {
        Some(context) -> dict.insert(env, route_marker, context)
        None -> env
      }
      #(function.name, statements(scope, env, function.body))
    })
    |> list.append(
      list.map(module.constants, fn(definition) {
        let constant = definition.definition
        #(constant.name, expression_reads(scope, dict.new(), constant.value))
      }),
    )
  // A module that reaches the `session_state` of a context with no session,
  // in any way, may run any operation it names on a session its handle is
  // not bound to: built in place, bound with `let`, piped, kept in a
  // constant, or passed through a helper, to a `state` called in place or
  // bound first. Each listed `command.StateOp` the module names, in a
  // function or a constant, is then required, not optional.
  let serves =
    list.any(found, fn(entry) {
      list.any(entry.1, fn(read) {
        read.field == "session_state"
        && list.contains(table.sessionless, read.context)
      })
    })
  list.map(found, fn(entry) {
    #(
      entry.0,
      required_when(entry.1, serves, fn(read) { read.context == "sdk/command" }),
    )
  })
}

/// An `Env` key, never a variable name, bound to the context a route's
/// handler receives while the walk is in a position that holds host
/// routes.
const route_marker = "$routes"

/// The context a route's handler receives, when a function is annotated to
/// return an SDK route alias such as `host.Route`, or a list of one.
fn returns_routes(
  scope: Scope,
  annotation: Option(glance.Type),
) -> Option(String) {
  case annotation {
    Some(glance.NamedType(name: "List", module: None, parameters: [inner], ..)) ->
      returns_routes(scope, Some(inner))
    Some(glance.NamedType(name:, module:, ..)) ->
      case resolve(scope, module, name) {
        Ok(#(path, name)) ->
          list.find_map(scope.table.routes, fn(entry) {
            case entry.0 == path && entry.1 == name {
              True -> Ok(entry.2)
              False -> Error(Nil)
            }
          })
          |> option.from_result
        Error(Nil) -> None
      }
    _ -> None
  }
}

/// The capabilities a context's field carries, none when it is not gated. A
/// field listed more than once needs every capability listed for it.
fn capabilities_of(
  table: Table,
  context: String,
  field: String,
) -> List(String) {
  list.filter_map(table.fields, fn(entry) {
    case entry.0 == context && entry.1 == field {
      True -> Ok(entry.2)
      False -> Error(Nil)
    }
  })
}

fn resolve(
  scope: Scope,
  qualifier: Option(String),
  name: String,
) -> Result(#(String, String), Nil) {
  capability_table.lookup(scope.names, qualifier, name)
}

/// The context a type or constructor names.
fn context_named(
  scope: Scope,
  qualifier: Option(String),
  name: String,
) -> Option(String) {
  case resolve(scope, qualifier, name) {
    Ok(#(path, name)) ->
      list.find_map(scope.table.contexts, fn(entry) {
        case entry.0 == path && entry.1 == name {
          True -> Ok(entry.2)
          False -> Error(Nil)
        }
      })
      |> option.from_result
    Error(Nil) -> None
  }
}

fn annotated(scope: Scope, annotation: Option(glance.Type)) -> Option(String) {
  case annotation {
    Some(glance.NamedType(name:, module:, ..)) ->
      option.lazy_or(context_named(scope, module, name), fn() {
        holder_named(scope, module, name)
      })
    _ -> None
  }
}

/// The holder a type names: an SDK record with a field `session_functions`
/// lists.
fn holder_named(
  scope: Scope,
  qualifier: Option(String),
  name: String,
) -> Option(String) {
  case resolve(scope, qualifier, name) {
    Ok(#(path, name)) ->
      list.find_map(scope.table.holders, fn(entry) {
        case entry.0 == path && entry.1 == name {
          True -> Ok(entry.2)
          False -> Error(Nil)
        }
      })
      |> option.from_result
    Error(Nil) -> None
  }
}

/// The holder a context's field holds.
fn held_by(scope: Scope, context: String, field: String) -> Option(String) {
  list.find_map(scope.table.context_holders, fn(entry) {
    case entry.0 == context && entry.1 == field {
      True -> Ok(entry.2)
      False -> Error(Nil)
    }
  })
  |> option.from_result
}

/// The optional read of a holder's field that `session_functions` lists.
fn holder_reads(
  scope: Scope,
  holder: String,
  field: String,
  location: glance.Span,
) -> List(Read) {
  list.filter_map(scope.table.held, fn(entry) {
    case entry.0 == holder && entry.1 == field {
      True -> Ok(Read(entry.2, field, holder, location, True))
      False -> Error(Nil)
    }
  })
}

/// `env` with `name` bound to `context`, or shadowed when it holds none.
fn bind_name(
  env: Env,
  name: glance.AssignmentName,
  context: Option(String),
) -> Env {
  case name, context {
    glance.Named(name), Some(context) -> dict.insert(env, name, context)
    glance.Named(name), None -> dict.delete(env, name)
    glance.Discarded(_), _ -> env
  }
}

fn statements(
  scope: Scope,
  env: Env,
  body: List(glance.Statement),
) -> List(Read) {
  list.fold(body, #(env, []), fn(state, statement) {
    let #(env, found) = state
    let #(env, more) = statement_reads(scope, env, statement)
    #(env, list.append(found, more))
  }).1
}

fn statement_reads(
  scope: Scope,
  env: Env,
  statement: glance.Statement,
) -> #(Env, List(Read)) {
  case statement {
    glance.Expression(expression) -> #(
      env,
      expression_reads(scope, env, expression),
    )
    glance.Assert(_, expression, message) -> #(
      env,
      list.append(
        expression_reads(scope, env, expression),
        optional_reads(scope, env, message),
      ),
    )
    glance.Assignment(kind:, pattern:, annotation:, value:, ..) -> {
      let found =
        list.flatten([
          expression_reads(scope, env, value),
          pattern_reads(scope, pattern),
          case kind {
            glance.Let -> []
            glance.LetAssert(message) -> optional_reads(scope, env, message)
          },
        ])
      let context = case annotated(scope, annotation) {
        Some(context) -> Some(context)
        None ->
          case value {
            glance.Variable(_, name) ->
              dict.get(env, name) |> option.from_result
            glance.FieldAccess(_, glance.Variable(_, name), field) ->
              dict.get(env, name)
              |> option.from_result
              |> option.then(held_by(scope, _, field))
            _ -> None
          }
      }
      let env = case pattern {
        glance.PatternVariable(_, name) ->
          bind_name(env, glance.Named(name), context)
        _ -> shadow(env, pattern)
      }
      #(env, found)
    }
    glance.Use(patterns:, function:, ..) -> {
      let found =
        list.append(
          expression_reads(scope, env, function),
          list.flat_map(patterns, fn(item) {
            pattern_reads(scope, item.pattern)
          }),
        )
      let env =
        list.fold(patterns, env, fn(env, item) {
          case item.pattern {
            glance.PatternVariable(_, name) ->
              bind_name(
                env,
                glance.Named(name),
                annotated(scope, item.annotation),
              )
            pattern -> shadow(env, pattern)
          }
        })
      #(env, found)
    }
  }
}

fn optional_reads(
  scope: Scope,
  env: Env,
  expression: Option(glance.Expression),
) -> List(Read) {
  case expression {
    Some(expression) -> expression_reads(scope, env, expression)
    None -> []
  }
}

/// `env` without the variables `pattern` binds.
fn shadow(env: Env, pattern: glance.Pattern) -> Env {
  list.fold(bound(pattern), env, dict.delete)
}

/// The variables a pattern binds.
pub fn bound(pattern: glance.Pattern) -> List(String) {
  case pattern {
    glance.PatternVariable(_, name) -> [name]
    glance.PatternTuple(_, elements) -> list.flat_map(elements, bound)
    glance.PatternList(_, elements, tail) ->
      list.append(
        list.flat_map(elements, bound),
        option.map(tail, bound) |> option.unwrap([]),
      )
    glance.PatternAssignment(_, inner, name) -> [name, ..bound(inner)]
    glance.PatternConcatenate(_, _, prefix, rest) ->
      list.filter_map(
        [option.unwrap(prefix, glance.Discarded("")), rest],
        fn(name) {
          case name {
            glance.Named(name) -> Ok(name)
            glance.Discarded(_) -> Error(Nil)
          }
        },
      )
    glance.PatternBitString(_, segments) ->
      list.flat_map(segments, fn(segment) { bound(segment.0) })
    glance.PatternVariant(arguments:, ..) ->
      list.flat_map(arguments, fn(argument) {
        case argument {
          glance.LabelledField(item:, ..) -> bound(item)
          glance.UnlabelledField(item) -> bound(item)
          glance.ShorthandField(label:, ..) -> [label]
        }
      })
    _ -> []
  }
}

fn variant_argument_reads(
  table: Table,
  context: String,
  arguments: List(glance.Field(glance.Pattern)),
  location: glance.Span,
) -> List(Read) {
  list.flat_map(arguments, fn(argument) {
    let label = case argument {
      glance.LabelledField(label:, ..) -> Ok(label)
      glance.ShorthandField(label:, ..) -> Ok(label)
      glance.UnlabelledField(_) -> Error(Nil)
    }
    case label {
      Ok(label) ->
        capabilities_of(table, context, label)
        |> list.map(Read(_, label, context, location, False))
      Error(Nil) -> []
    }
  })
}

/// The capability fields a record pattern of a context binds.
fn pattern_reads(scope: Scope, pattern: glance.Pattern) -> List(Read) {
  case pattern {
    glance.PatternVariant(location:, module:, constructor:, arguments:, ..) -> {
      let own = case context_named(scope, module, constructor) {
        Some(context) ->
          variant_argument_reads(scope.table, context, arguments, location)
        None -> []
      }
      list.append(
        own,
        list.flat_map(arguments, fn(argument) {
          case argument {
            glance.LabelledField(item:, ..) -> pattern_reads(scope, item)
            glance.UnlabelledField(item) -> pattern_reads(scope, item)
            glance.ShorthandField(..) -> []
          }
        }),
      )
    }
    glance.PatternTuple(_, elements) ->
      list.flat_map(elements, pattern_reads(scope, _))
    glance.PatternList(_, elements, tail) ->
      list.append(
        list.flat_map(elements, pattern_reads(scope, _)),
        option.map(tail, pattern_reads(scope, _)) |> option.unwrap([]),
      )
    glance.PatternAssignment(_, inner, _) -> pattern_reads(scope, inner)
    _ -> []
  }
}

fn expression_reads(
  scope: Scope,
  env: Env,
  expression: glance.Expression,
) -> List(Read) {
  let walk = expression_reads(scope, env, _)
  case expression {
    glance.FieldAccess(location, glance.Variable(_, name), label) ->
      field_reads(scope, env, name, label, location)
    glance.FieldAccess(
      location,
      glance.FieldAccess(_, glance.Variable(_, name), field) as container,
      label,
    ) -> nested_field_reads(scope, env, container, name, field, label, location)
    glance.Variable(location, name) ->
      variable_reads(scope, env, name, location)
    glance.FieldAccess(_, container, _) -> walk(container)
    glance.NegateInt(_, value) -> walk(value)
    glance.NegateBool(_, value) -> walk(value)
    glance.Block(_, body) -> statements(scope, env, body)
    glance.Panic(_, message) -> optional_reads(scope, env, message)
    glance.Todo(_, message) -> optional_reads(scope, env, message)
    glance.Echo(_, value, message) ->
      list.append(
        optional_reads(scope, env, value),
        optional_reads(scope, env, message),
      )
    glance.Tuple(_, [glance.String(..), glance.Fn(..) as handler]) ->
      // A host route, `#(namespace, fn(context, method, arguments))`, where
      // a route list belongs.
      function_reads(
        scope,
        env,
        handler,
        dict.get(env, route_marker) |> option.from_result,
      )
    glance.Tuple(_, elements) -> list.flat_map(elements, walk)
    glance.List(_, elements, rest) ->
      list.append(
        list.flat_map(elements, walk),
        optional_reads(scope, env, rest),
      )
    glance.Fn(..) -> function_reads(scope, env, expression, None)
    glance.RecordUpdate(module:, constructor:, record:, fields: updates, ..) ->
      record_update_reads(scope, env, module, constructor, record, updates)
    glance.Call(_, function, arguments) ->
      call_reads(scope, env, function, arguments)
    glance.TupleIndex(_, tuple, _) -> walk(tuple)
    glance.FnCapture(_, _, function, before, after) ->
      capture_reads(scope, env, function, before, after)
    glance.BitString(_, segments) ->
      expressions.fold_bit_string(segments, [], fn(expr, reads) {
        [walk(expr), ..reads]
      })
      |> list.reverse
      |> list.flatten
    glance.Case(_, subjects, clauses) ->
      case_reads(scope, env, subjects, clauses)
    glance.BinaryOperator(_, _, left, right) ->
      list.append(walk(left), walk(right))
    _ -> []
  }
}

fn nested_field_reads(
  scope: Scope,
  env: Env,
  container: glance.Expression,
  name: String,
  field: String,
  label: String,
  location: glance.Span,
) -> List(Read) {
  let held = case dict.get(env, name) {
    Ok(context) ->
      case held_by(scope, context, field) {
        Some(holder) -> holder_reads(scope, holder, label, location)
        None -> []
      }
    Error(Nil) -> []
  }
  list.append(expression_reads(scope, env, container), held)
}

fn variable_reads(
  scope: Scope,
  env: Env,
  name: String,
  location: glance.Span,
) -> List(Read) {
  case dict.has_key(env, name) {
    True -> []
    False -> granting(scope, None, name, location)
  }
}

fn capture_reads(
  scope: Scope,
  env: Env,
  function: glance.Expression,
  before: List(glance.Field(glance.Expression)),
  after: List(glance.Field(glance.Expression)),
) -> List(Read) {
  let walk = expression_reads(scope, env, _)
  list.flatten([
    walk(function),
    list.flat_map(list.append(before, after), fn(argument) {
      case argument {
        glance.LabelledField(item:, ..) -> walk(item)
        glance.UnlabelledField(item) -> walk(item)
        glance.ShorthandField(..) -> []
      }
    }),
  ])
}

fn case_reads(
  scope: Scope,
  env: Env,
  subjects: List(glance.Expression),
  clauses: List(glance.Clause),
) -> List(Read) {
  list.append(
    list.flat_map(subjects, expression_reads(scope, env, _)),
    list.flat_map(clauses, fn(clause) {
      let patterns = list.flatten(clause.patterns)
      let env = list.fold(patterns, env, shadow)
      list.flatten([
        list.flat_map(patterns, pattern_reads(scope, _)),
        optional_reads(scope, env, clause.guard),
        expression_reads(scope, env, clause.body),
      ])
    }),
  )
}

fn field_reads(
  scope: Scope,
  env: Env,
  name: String,
  label: String,
  location: glance.Span,
) -> List(Read) {
  case dict.get(env, name) {
    Ok(context) ->
      case capabilities_of(scope.table, context, label) {
        [] -> holder_reads(scope, context, label, location)
        capabilities ->
          list.map(capabilities, Read(_, label, context, location, False))
      }
    Error(Nil) -> granting(scope, Some(name), label, location)
  }
}

fn call_reads(
  scope: Scope,
  env: Env,
  function: glance.Expression,
  arguments: List(glance.Field(glance.Expression)),
) -> List(Read) {
  let walk = expression_reads(scope, env, _)
  let target = case function {
    glance.Variable(_, name) -> Some(#(None, name))
    glance.FieldAccess(_, glance.Variable(_, qualifier), name) ->
      Some(#(Some(qualifier), name))
    _ -> None
  }
  list.append(
    walk(function) |> unbound(scope, env, function, arguments),
    list.index_map(arguments, fn(argument, position) {
      let #(label, item) = case argument {
        glance.LabelledField(label:, item:, ..) -> #(Some(label), Some(item))
        glance.UnlabelledField(item) -> #(None, Some(item))
        glance.ShorthandField(..) -> #(None, None)
      }
      case item, target {
        Some(item), Some(#(qualifier, name)) ->
          argument_reads(scope, env, qualifier, name, position, label, item)
        Some(item), None -> walk(item)
        None, _ -> []
      }
    })
      |> list.flatten,
  )
}

fn record_update_reads(
  scope: Scope,
  env: Env,
  module: Option(String),
  constructor: String,
  record: glance.Expression,
  updates: List(glance.RecordUpdateField(glance.Expression)),
) -> List(Read) {
  let walk = expression_reads(scope, env, _)
  list.append(
    walk(record),
    list.flat_map(updates, fn(update) {
      case update.item {
        Some(item) ->
          argument_reads(
            scope,
            env,
            module,
            constructor,
            -1,
            Some(update.label),
            item,
          )
        None -> []
      }
    }),
  )
}

/// A call of an SDK function that grants a capability, named qualified or
/// imported unqualified, as a call, a capture, or a value.
fn granting(
  scope: Scope,
  qualifier: Option(String),
  name: String,
  location: glance.Span,
) -> List(Read) {
  case resolve(scope, qualifier, name) {
    Ok(#(path, name)) -> {
      let module = string.split(path, "/") |> list.last |> result.unwrap(path)
      list.append(
        granting_in(scope.table.functions, path, name, module, location, False),
        granting_in(
          scope.table.session_functions,
          path,
          name,
          module,
          location,
          True,
        ),
      )
    }
    Error(Nil) -> []
  }
}

fn granting_in(
  table: List(#(String, String, String)),
  path: String,
  name: String,
  module: String,
  location: glance.Span,
  optional: Bool,
) -> List(Read) {
  list.filter_map(table, fn(entry: #(String, String, String)) {
    case entry.0 == path && entry.1 == name {
      True -> Ok(Read(entry.2, name, "sdk/" <> module, location, optional))
      False -> Error(Nil)
    }
  })
}

/// `reads` of a call of `function` with `arguments`, where a session read
/// of the function itself, an SDK function or a holder's field that
/// `session_functions` lists, is no longer optional when its handle, the
/// first argument, is the `storage` of a context that carries no session:
/// such a handle is bound to none, so every such read through it needs the
/// capability.
fn unbound(
  reads: List(Read),
  scope: Scope,
  env: Env,
  function: glance.Expression,
  arguments: List(glance.Field(glance.Expression)),
) -> List(Read) {
  let sessionless = case arguments {
    [
      glance.UnlabelledField(glance.FieldAccess(
        _,
        glance.Variable(_, variable),
        "storage",
      )),
      ..
    ] ->
      case dict.get(env, variable) {
        Ok(context) -> list.contains(scope.table.sessionless, context)
        Error(Nil) -> False
      }
    _ -> False
  }
  let named = case function {
    glance.Variable(..) | glance.FieldAccess(..) -> True
    _ -> False
  }
  required_when(reads, sessionless && named, fn(_) { True })
}

/// `reads` with the optional ones `which` picks made required when `when`.
fn required_when(
  reads: List(Read),
  when: Bool,
  which: fn(Read) -> Bool,
) -> List(Read) {
  use <- bool.guard(!when, reads)
  list.map(reads, fn(read) {
    case read.optional && which(read) {
      True -> Read(..read, optional: False)
      False -> read
    }
  })
}

/// The context an SDK argument entry of `entries` gives the argument at
/// `position` or with `label` of a call to `resolved`. A labelled argument
/// matches by label only, and an unlabelled one by position.
fn argument_context(
  entries: List(#(String, String, Int, String, String)),
  resolved: Result(#(String, String), Nil),
  position: Int,
  label: Option(String),
) -> Option(String) {
  list.find_map(entries, fn(entry) {
    let at = case label {
      Some(label) -> entry.3 == label
      None -> position >= 0 && entry.2 == position
    }
    case Ok(#(entry.0, entry.1)) == resolved && at {
      True -> Ok(entry.4)
      False -> Error(Nil)
    }
  })
  |> option.from_result
}

/// Reads in an argument at `position` or with `label` of a call to the
/// constructor or function `name`. An anonymous function there that the SDK
/// calls with a context binds its first parameter to it.
fn argument_reads(
  scope: Scope,
  env: Env,
  qualifier: Option(String),
  name: String,
  position: Int,
  label: Option(String),
  item: glance.Expression,
) -> List(Read) {
  let resolved = resolve(scope, qualifier, name)
  let routes =
    argument_context(scope.table.route_lists, resolved, position, label)
  case item, routes {
    glance.List(..), Some(context) ->
      expression_reads(scope, dict.insert(env, route_marker, context), item)
    glance.Fn(..), _ ->
      function_reads(
        scope,
        env,
        item,
        argument_context(scope.table.callbacks, resolved, position, label),
      )
    // An optional callback, `Some(fn(context, ..) { .. })`.
    glance.Call(_, wrapper, [glance.UnlabelledField(glance.Fn(..) as inner)]), _
    ->
      case is_some(scope, wrapper) {
        True ->
          function_reads(
            scope,
            env,
            inner,
            argument_context(scope.table.callbacks, resolved, position, label),
          )
        False -> expression_reads(scope, env, item)
      }
    _, _ -> expression_reads(scope, env, item)
  }
}

/// Whether `function` names `gleam/option`'s `Some`.
fn is_some(scope: Scope, function: glance.Expression) -> Bool {
  let named = case function {
    glance.Variable(_, name) -> resolve(scope, None, name)
    glance.FieldAccess(_, glance.Variable(_, qualifier), name) ->
      resolve(scope, Some(qualifier), name)
    _ -> Error(Nil)
  }
  named == Ok(#("gleam/option", "Some"))
}

/// Reads in an anonymous function's body. Its annotated parameters bind
/// their context, and an unannotated first parameter binds `first`.
fn function_reads(
  scope: Scope,
  env: Env,
  function: glance.Expression,
  first: Option(String),
) -> List(Read) {
  case function {
    glance.Fn(arguments:, body:, ..) -> {
      let env =
        list.index_fold(
          arguments,
          dict.delete(env, route_marker),
          fn(env, parameter, index) {
            let context = case annotated(scope, parameter.type_), index {
              Some(context), _ -> Some(context)
              None, 0 if parameter.type_ == None -> first
              None, _ -> None
            }
            bind_name(env, parameter.name, context)
          },
        )
      statements(scope, env, body)
    }
    _ -> []
  }
}
