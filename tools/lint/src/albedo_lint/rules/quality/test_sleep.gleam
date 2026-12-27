//// Forbids unreasoned `gleam/erlang/process.sleep` calls across Gleam test
//// directories (`apps/*/test/`, `packages/*/test/`, `extensions/*/test/`, and
//// top-level `test/`). Production source modules remain covered by
//// `albedo_clock`. Legitimate polling helpers and timer/deadline fixtures
//// document why the sleep is required with a reasoned
//// `nolint: albedo_test_sleep -- <reason>` directive (verified by
//// `albedo_nolint_reason`).

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import gleam/list
import gleam/string
import glinter/rule

const name = "albedo_test_sleep"

const target_module = "gleam/erlang/process"

const default_qualifier = "process"

const target_member = "sleep"

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) {
      let in_test =
        index.paths_of(index, source)
        |> list.any(is_test)
      case in_test {
        False -> []
        True ->
          expressions.member_references(
            module,
            target_module,
            default_qualifier,
            target_member,
          )
          |> list.map(fn(location) {
            rule.error(
              message: "process.sleep in test introduces fixed wall-clock delay",
              details: "Wait on a subject, monitor, or condition instead of process.sleep, or document why a polling interval or timer test requires it with // nolint: albedo_test_sleep -- <reason>.",
              location:,
            )
          })
      }
    },
  )
}

fn is_test(path: String) -> Bool {
  case string.split(path, "/") {
    ["test", ..] -> True
    [workspace, _, "test", ..] -> list.contains(layout.workspaces, workspace)
    _ -> False
  }
}
