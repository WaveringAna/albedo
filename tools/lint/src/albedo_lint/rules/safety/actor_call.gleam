//// `albedo_process/actor_call` owns monitored actor calls across first-party
//// source modules. `gleam/otp/actor.{call, call_forever}` and
//// `gleam/erlang/process.{call, call_forever}` panic on a timeout or callee
//// exit instead of returning `Result(_, CallError)`.

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import gleam/option.{None, Some}
import glinter/rule

const owner = "albedo_process/actor_call"

const actor_module = "gleam/otp/actor"

const process_module = "gleam/erlang/process"

const panicking_functions = ["call", "call_forever"]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_actor_call",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let unchecked =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.filter_map(layout.module_of)
        |> list.unique
        |> list.any(fn(path) { path != owner })
      case unchecked {
        True -> panicking_calls(module)
        False -> []
      }
    },
  )
}

fn panicking_calls(module: glance.Module) -> List(rule.RuleError) {
  let actor_qualifiers = import_qualifiers(module, actor_module, "actor")
  let process_qualifiers = import_qualifiers(module, process_module, "process")
  let unqualified =
    list.flat_map(module.imports, fn(definition) {
      let imported = definition.definition
      case imported.module == actor_module, imported.module == process_module {
        True, _ ->
          unqualified_errors(
            "actor",
            imported.unqualified_values,
            imported.location,
          )
        _, True ->
          unqualified_errors(
            "process",
            imported.unqualified_values,
            imported.location,
          )
        False, False -> []
      }
    })
  // Every `qualifier.member` naming an import counts, even when a local shares
  // the qualifier: Gleam falls back to the module when the local's type has no
  // such field, and the lint has no types to tell the two apart.
  let qualified =
    list.flat_map(expressions.in_module(module), fn(expression) {
      case expression {
        glance.FieldAccess(span, glance.Variable(_, qualifier), function) ->
          case list.contains(panicking_functions, function) {
            False -> []
            True ->
              case
                list.contains(actor_qualifiers, qualifier),
                list.contains(process_qualifiers, qualifier)
              {
                True, _ -> [call_error("actor", function, span)]
                _, True -> [call_error("process", function, span)]
                False, False -> []
              }
          }
        _ -> []
      }
    })
  list.append(unqualified, qualified)
}

fn unqualified_errors(
  module_name: String,
  values: List(glance.UnqualifiedImport),
  location: glance.Span,
) -> List(rule.RuleError) {
  list.filter_map(values, fn(value) {
    case list.contains(panicking_functions, value.name) {
      True -> Ok(call_error(module_name, value.name, location))
      False -> Error(Nil)
    }
  })
}

fn import_qualifiers(
  module: glance.Module,
  target: String,
  default_qualifier: String,
) -> List(String) {
  list.filter_map(module.imports, fn(definition) {
    let imported = definition.definition
    case imported.module == target, imported.alias {
      True, Some(glance.Named(alias)) -> Ok(alias)
      True, None -> Ok(default_qualifier)
      _, _ -> Error(Nil)
    }
  })
}

fn call_error(
  module_name: String,
  function: String,
  location: glance.Span,
) -> rule.RuleError {
  rule.error(
    message: module_name
      <> "."
      <> function
      <> " panics on timeout or callee exit",
    details: "Use albedo_process/actor_call.try_call or await_reply so timeouts and dead callees return Result(_, CallError) instead of panicking.",
    location:,
  )
}
