//// Outbound routing in `albedo_sdk/network_context` is process-local and not
//// inherited by raw `gleam/erlang/process.{spawn, spawn_unlinked}`. Extension
//// modules and shared libraries spawn through `network_context.spawn` or
//// `network_context.spawn_unlinked` so workers carry the caller's route.

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import glinter/rule

const process_module = "gleam/erlang/process"

const spawn_functions = ["spawn", "spawn_unlinked"]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_extension_spawn",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let in_scope =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.any(fn(path) {
          result.is_ok(layout.extension_of(path))
          || result.is_ok(layout.library_of(path))
        })
      case in_scope {
        True -> raw_spawns(module)
        False -> []
      }
    },
  )
}

fn raw_spawns(module: glance.Module) -> List(rule.RuleError) {
  let process_qualifiers = import_qualifiers(module, process_module, "process")
  let unqualified =
    list.flat_map(module.imports, fn(definition) {
      let imported = definition.definition
      case imported.module == process_module {
        True ->
          list.filter_map(imported.unqualified_values, fn(value) {
            case list.contains(spawn_functions, value.name) {
              True -> Ok(spawn_error(value.name, imported.location))
              False -> Error(Nil)
            }
          })
        False -> []
      }
    })
  // Every `qualifier.member` naming an import counts, even when a local shares
  // the qualifier: Gleam falls back to the module when the local's type has no
  // such field, and the lint has no types to tell the two apart.
  let qualified =
    list.flat_map(expressions.in_module(module), fn(expression) {
      case expression {
        glance.FieldAccess(span, glance.Variable(_, qualifier), function) ->
          case
            list.contains(spawn_functions, function)
            && list.contains(process_qualifiers, qualifier)
          {
            True -> [spawn_error(function, span)]
            False -> []
          }
        _ -> []
      }
    })
  list.append(unqualified, qualified)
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

fn spawn_error(function: String, location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "process."
      <> function
      <> " drops the caller's outbound network route",
    details: "Use albedo_sdk/network_context."
      <> function
      <> " so spawned workers inherit the caller's outbound route.",
    location:,
  )
}
