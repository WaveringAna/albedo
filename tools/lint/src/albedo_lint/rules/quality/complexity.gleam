//// Cyclomatic complexity rules for Gleam functions and modules.
////
//// Function complexity is McCabe cyclomatic complexity (`1 + decision points`),
//// with a cap of `max_function_complexity` (10). Module complexity is the sum
//// of decision points across all functions in the module (so extracting a
//// zero-branch helper does not increase module complexity), with a cap of
//// `max_module_complexity` (100).
////
//// Decision points:
//// - Boolean short-circuit operators `&&` and `||`: +1 each.
//// - `case` expressions:
////   - 0 or 1 clauses: 0 arm cost.
////   - 3+ clauses where every clause is a flat leaf (no guard and 0 internal
////     decision points in its body): +1 arm cost so exhaustive flat sum-type
////     lookups and pure dispatch tables are not penalized for type size.
////   - Otherwise: `clauses - 1` arm cost.
////   - Every clause guard adds +1 plus any decision points inside the guard.
////   - All nested decision points in subjects, guards, clause bodies, closures,
////     blocks, `assert` / `let assert` messages, bit-string sizes, and record
////     updates are included.

import albedo_lint/expressions
import glance
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import glinter/rule

pub const function_rule_name = "albedo_function_complexity"

pub const module_rule_name = "albedo_module_complexity"

const max_function_complexity = 10

const max_module_complexity = 100

pub fn function_rule(severity: rule.Severity) -> rule.Rule {
  rule.module_rule_from_fn(
    name: function_rule_name,
    default_severity: severity,
    run: fn(module, _source) { check_functions(module) },
  )
}

pub fn module_rule(severity: rule.Severity) -> rule.Rule {
  rule.module_rule_from_fn(
    name: module_rule_name,
    default_severity: severity,
    run: fn(module, _source) { check_module(module) },
  )
}

/// Cyclomatic complexity (`1 + decision_points`) of a function body.
pub fn function_complexity(body: List(glance.Statement)) -> Int {
  1 + statements_decisions(body)
}

/// Total decision points across every function in `module`.
pub fn module_complexity(module: glance.Module) -> Int {
  list.fold(module.functions, 0, fn(total, definition) {
    total + statements_decisions(definition.definition.body)
  })
}

fn check_functions(module: glance.Module) -> List(rule.RuleError) {
  list.filter_map(module.functions, fn(definition) {
    let function = definition.definition
    let score = function_complexity(function.body)
    case score > max_function_complexity {
      True ->
        Ok(rule.error(
          message: "Function '"
            <> function.name
            <> "' has cyclomatic complexity "
            <> int.to_string(score)
            <> " (limit "
            <> int.to_string(max_function_complexity)
            <> ")",
          details: "Extract focused helpers or flatten dispatch arms so each function stays at or below complexity "
            <> int.to_string(max_function_complexity)
            <> ".",
          location: function.location,
        ))
      False -> Error(Nil)
    }
  })
}

fn check_module(module: glance.Module) -> List(rule.RuleError) {
  let score = module_complexity(module)
  case score > max_module_complexity {
    True -> [
      rule.error(
        message: "Module has "
          <> int.to_string(score)
          <> " decision points (limit "
          <> int.to_string(max_module_complexity)
          <> ")",
        details: "Split cohesive responsibilities into sibling modules so each module stays at or below "
          <> int.to_string(max_module_complexity)
          <> " decision points.",
        location: glance.Span(0, 0),
      ),
    ]
    False -> []
  }
}

fn statements_decisions(statements: List(glance.Statement)) -> Int {
  expressions.fold_body(statements, 0, add_decisions)
}

fn add_decisions(expression: glance.Expression, total: Int) -> Int {
  case expression {
    glance.Case(_, subjects, clauses) -> {
      let total = expressions.fold_elements(subjects, total, add_decisions)
      total + clause_decisions(clauses)
    }
    glance.BinaryOperator(_, glance.And, ..)
    | glance.BinaryOperator(_, glance.Or, ..) ->
      expressions.fold_children(expression, total + 1, add_decisions)
    _ -> expressions.fold_children(expression, total, add_decisions)
  }
}

fn clause_decisions(clauses: List(glance.Clause)) -> Int {
  let nested =
    list.fold(clauses, 0, fn(total, clause) {
      let guard = case clause.guard {
        Some(_) -> 1
        None -> 0
      }
      expressions.fold_clause(clause, total + guard, add_decisions)
    })
  let arm_cost = case list.length(clauses) {
    count if count <= 1 -> 0
    count if count > 2 && nested == 0 -> 1
    count -> count - 1
  }
  arm_cost + nested
}
