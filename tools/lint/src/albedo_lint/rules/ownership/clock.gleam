//// `albedo_clock` owns Gleam clock access in albedo and its workspace
//// packages (robot-docs/runtime.md, "Clocks").

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import gleam/option.{None, Some}
import glinter/rule

const owner = "albedo_clock"

const process_module = "gleam/erlang/process"

const unscaled_process_functions = ["sleep", "send_after"]

/// Edge modules outside `albedo_clock` whose waits govern real OS, socket, or
/// daemon boundaries rather than simulated domain delays, or schedule delays
/// already scaled against `albedo_clock.system_ms()`.
const unscaled_edges = [
  #("albedo/session/actor/coordinator", "send_after"),
  #("albedo/observation/inspection", "sleep"),
  #("albedo/observation/stalls", "send_after"),
  #("albedo/http/transport/listener", "sleep"),
  #("albedo/kernel/driver", "send_after"),
  #("albedo/kernel/driver", "sleep"),
  #("albedo/http/iroh/iroh", "send_after"),
  #("albedo_process/memo", "send_after"),
  #("albedo_http/pool", "send_after"),
  #("albedo_ext_warm/extension", "send_after"),
]

const time_modules = ["erlang", "os", "calendar"]

const time_functions = [
  "system_time", "monotonic_time", "timestamp", "universaltime", "local_time",
  "now", "time", "localtime_to_universaltime", "universaltime_to_localtime",
]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_clock",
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
        _ -> {
          let prohibited = prohibited_process_functions(modules)
          let checked =
            rule.new(name: "albedo_clock")
            |> rule.with_simple_import_visitor(visitor: on_import)
            |> rule.with_simple_function_visitor(visitor: on_function)
          list.append(
            rule.visit_module(module:, schema: checked, source:).0,
            unscaled_calls(module, prohibited),
          )
        }
      }
    },
  )
}

fn prohibited_process_functions(modules: List(String)) -> List(String) {
  list.filter(unscaled_process_functions, fn(function) {
    list.any(modules, fn(path) {
      !list.contains(unscaled_edges, #(path, function))
    })
  })
}

fn unqualified_unscaled(
  imported: glance.Import,
  prohibited: List(String),
) -> List(rule.RuleError) {
  case imported.module == owner, imported.module == process_module {
    True, _ ->
      list.filter_map(imported.unqualified_values, fn(value) {
        case value.name == "os_system_ms" {
          True -> Ok(os_clock_error(imported.location))
          False -> Error(Nil)
        }
      })
    False, True ->
      list.filter_map(imported.unqualified_values, fn(value) {
        case list.contains(prohibited, value.name) {
          True -> Ok(process_error(value.name, imported.location))
          False -> Error(Nil)
        }
      })
    False, False -> []
  }
}

fn unscaled_calls(
  module: glance.Module,
  prohibited: List(String),
) -> List(rule.RuleError) {
  let process_qualifiers = import_qualifiers(module, process_module, "process")
  let clock_qualifiers = import_qualifiers(module, owner, owner)
  let unqualified =
    list.flat_map(module.imports, fn(definition) {
      unqualified_unscaled(definition.definition, prohibited)
    })
  // Every `qualifier.member` naming an import counts, even when a local shares
  // the qualifier: Gleam falls back to the module when the local's type has no
  // such field, and the lint has no types to tell the two apart.
  let qualified =
    list.flat_map(expressions.in_module(module), fn(expression) {
      case expression {
        glance.FieldAccess(span, glance.Variable(_, qualifier), function) ->
          case
            function == "os_system_ms"
            && list.contains(clock_qualifiers, qualifier)
          {
            True -> [os_clock_error(span)]
            False ->
              case
                list.contains(prohibited, function)
                && list.contains(process_qualifiers, qualifier)
              {
                True -> [process_error(function, span)]
                False -> []
              }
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

fn process_error(function: String, location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "process." <> function <> " uses unscaled VM time",
    details: "Use albedo_clock."
      <> function
      <> " so simulated time applies outside raw boundary modules.",
    location:,
  )
}

fn os_clock_error(location: glance.Span) -> rule.RuleError {
  rule.error(
    message: "albedo_clock.os_system_ms bypasses the scaled clock",
    details: "Use albedo_clock.system_ms or system_seconds outside raw clock internals.",
    location:,
  )
}

fn on_import(
  definition: glance.Definition(glance.Import),
) -> List(rule.RuleError) {
  case definition.definition.module {
    "gleam/time/timestamp" -> [
      rule.error(
        message: "gleam/time/timestamp reads a clock",
        details: "Use albedo_clock: system_ms or system_seconds for stored times, monotonic_ms for elapsed time and deadlines.",
        location: definition.definition.location,
      ),
    ]
    _ -> []
  }
}

fn on_function(
  definition: glance.Definition(glance.Function),
  span: glance.Span,
) -> List(rule.RuleError) {
  list.filter_map(definition.attributes, fn(attribute) {
    case attribute {
      glance.Attribute(
        "external",
        [_, glance.String(_, module), glance.String(_, function)],
      ) ->
        case
          list.contains(time_modules, module)
          && list.contains(time_functions, function)
        {
          True ->
            Ok(rule.error(
              message: module <> ":" <> function <> " is a clock external",
              details: "Use albedo_clock instead of declaring another clock external; native time units depend on the VM.",
              location: span,
            ))
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}
