//// `albedo/platform/refusal` owns typed daemon HTTP refusals and `albedo/http/http_api`
//// owns wire-level HTTP syntax failures across `apps/albedo/src/`. Core
//// daemon modules outside those two owners must not construct
//// `albedo_sdk/http_api.Failure` directly. Extensions and workspace packages
//// remain free to construct `Failure` through the SDK boundary.

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/bool
import gleam/list
import gleam/option.{None, Some}
import glinter/rule

const target_module = "albedo_sdk/http_api"

const default_qualifier = "http_api"

const constructor_name = "Failure"

const owners = ["albedo/platform/refusal", "albedo/http/http_api"]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_refusal_owner",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let unchecked =
        index.paths_of(index, source)
        |> list.filter(is_core)
        |> list.filter_map(layout.module_of)
        |> list.unique
        |> list.any(fn(path) { !is_owner(path) })
      case unchecked {
        False -> []
        True -> failure_constructions(module)
      }
    },
  )
}

fn failure_constructions(module: glance.Module) -> List(rule.RuleError) {
  let qualifiers =
    list.filter_map(module.imports, fn(definition) {
      let imported = definition.definition
      case imported.module == target_module, imported.alias {
        True, Some(glance.Named(alias)) -> Ok(alias)
        True, None -> Ok(default_qualifier)
        _, _ -> Error(Nil)
      }
    })
  let unqualified_names =
    list.flat_map(module.imports, fn(definition) {
      let imported = definition.definition
      case imported.module == target_module {
        True ->
          list.filter_map(imported.unqualified_values, fn(value) {
            case value.name == constructor_name {
              True -> Ok(option.unwrap(value.alias, value.name))
              False -> Error(Nil)
            }
          })
        False -> []
      }
    })
  case qualifiers, unqualified_names {
    [], [] -> []
    _, _ ->
      list.filter_map(expressions.in_module(module), failure_reference(
        _,
        qualifiers,
        unqualified_names,
      ))
  }
}

fn failure_reference(
  expression: glance.Expression,
  qualifiers: List(String),
  unqualified_names: List(String),
) -> Result(rule.RuleError, Nil) {
  case expression {
    glance.FieldAccess(span, glance.Variable(_, qualifier), label)
      if label == constructor_name
    -> refusal_if(list.contains(qualifiers, qualifier), span)
    glance.Variable(span, name) ->
      refusal_if(list.contains(unqualified_names, name), span)
    glance.RecordUpdate(span, module: Some(qualifier), constructor:, ..)
      if constructor == constructor_name
    -> refusal_if(list.contains(qualifiers, qualifier), span)
    glance.RecordUpdate(span, module: None, constructor:, ..) ->
      refusal_if(list.contains(unqualified_names, constructor), span)
    _ -> Error(Nil)
  }
}

fn refusal_if(
  matches: Bool,
  location: glance.Span,
) -> Result(rule.RuleError, Nil) {
  use <- bool.guard(!matches, Error(Nil))
  Ok(refusal_error(location))
}

fn refusal_error(location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "albedo_sdk/http_api.Failure must only be constructed in albedo/platform/refusal or albedo/http/http_api",
    details: "Return a typed albedo/platform/refusal.Refusal mapped through refusal.failure, or use albedo/http/http_api (or sdk_http_api.invalid) for wire-level syntax validation.",
    location:,
  )
}

/// A source in albedo's own `src/`. Workspace packages (including the SDK and
/// extensions) are outside this rule's scope.
fn is_core(path: String) -> Bool {
  layout.is_source(path)
  && {
    case layout.package_of(path) {
      Error(Nil) | Ok(#("apps/albedo", "albedo")) -> True
      _ -> False
    }
  }
}

fn is_owner(module: String) -> Bool {
  list.contains(owners, module)
}
