//// Fast, index-backed dead-export check for `pub fn` and `pub const` across
//// first-party `src/` modules (`apps/*/src/`, `packages/*/src/`,
//// `extensions/*/src/`, and `tools/*/src/`).
////
//// Cross-module references and each file's public declarations are precomputed
//// once in `albedo_lint/index` and stored in `persistent_term`. Because this
//// rule runs as a glinter `ProjectRule`, it inspects each exact project file
//// path independently (eliminating ambiguity across byte-identical twin files)
//// while capturing only the opaque `Index` handle.

import albedo_lint/capability_table
import albedo_lint/export_refs.{type Export, PubConstant, PubFunction}
import albedo_lint/index.{type Index}
import albedo_lint/layout
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import glinter/rule

const name = "albedo_unused_exports"

/// Constants in `albedo_sdk/capability` parsed directly from source by
/// `albedo_lint/capability_table`.
const capability_metadata_constants = [
  "fields", "functions", "session_functions",
]

/// Public functions invoked only from external CLI, Nix build, or shell
/// entrypoints outside Gleam/Erlang sources.
const external_entrypoints = [
  #("albedo/lifecycle/build_identity", "seal_build"),
]

pub fn rule(index: Index) -> rule.Rule {
  rule_for_files(index, rule.Warning, None)
}

pub fn rule_for_files(
  index: Index,
  default_severity: rule.Severity,
  target_files: Option(Set(String)),
) -> rule.Rule {
  rule.new_project(name:, initial: index)
  |> rule.with_project_default_severity(severity: default_severity)
  |> rule.with_final_project_evaluation(evaluator: fn(indexed) {
    check_project(indexed, target_files)
  })
  |> rule.to_project_rule
}

fn check_project(
  indexed: Index,
  target_files: Option(Set(String)),
) -> List(#(String, rule.RuleError)) {
  index.source_exports(indexed)
  |> list.flat_map(fn(entry) {
    let #(file_path, exports) = entry
    let in_scope = case target_files {
      None -> True
      Some(allowed) -> set.contains(allowed, file_path)
    }
    use <- bool.guard(!in_scope, [])
    case layout.any_source_module_of(file_path) {
      Error(Nil) -> []
      Ok(module_path) ->
        case is_exempt_module(module_path) {
          True -> []
          False ->
            unused_in_module(indexed, module_path, exports)
            |> list.map(fn(err) { #(file_path, err) })
        }
    }
  })
}

fn unused_in_module(
  indexed: Index,
  module_path: String,
  exports: List(Export),
) -> List(rule.RuleError) {
  list.filter_map(exports, fn(export) {
    case export.kind {
      PubFunction -> check_function(indexed, module_path, export)
      PubConstant -> check_constant(indexed, module_path, export)
    }
  })
}

fn check_function(
  indexed: Index,
  module_path: String,
  export: Export,
) -> Result(rule.RuleError, Nil) {
  use <- bool.guard(export.name == "main", Error(Nil))
  use <- bool.guard(
    list.contains(external_entrypoints, #(module_path, export.name)),
    Error(Nil),
  )
  use <- bool.guard(
    index.is_export_referenced(indexed, module_path, export.name),
    Error(Nil),
  )
  Ok(rule.error(
    message: "Public function '"
      <> export.name
      <> "' is never used by another module",
    details: "Make it private (`fn "
      <> export.name
      <> "`) if it is only used within this module, or remove it if it is dead code.",
    location: export.location,
  ))
}

fn check_constant(
  indexed: Index,
  module_path: String,
  export: Export,
) -> Result(rule.RuleError, Nil) {
  use <- bool.guard(is_exempt_constant(module_path, export.name), Error(Nil))
  use <- bool.guard(
    index.is_export_referenced(indexed, module_path, export.name),
    Error(Nil),
  )
  Ok(rule.error(
    message: "Public constant '"
      <> export.name
      <> "' is never used by another module",
    details: "Make it private (`const "
      <> export.name
      <> "`) if it is only used within this module, or remove it if it is dead code.",
    location: export.location,
  ))
}

fn is_exempt_module(module_path: String) -> Bool {
  string.contains(module_path, "/generated/")
}

fn is_exempt_constant(module_path: String, constant_name: String) -> Bool {
  let is_extension_tables =
    constant_name == "tables"
    && {
      result.is_ok(layout.extension_of_module(module_path))
      || result.is_ok(layout.library_of_module(module_path))
    }
  let is_capability_metadata =
    module_path == capability_table.capability_module
    && list.contains(capability_metadata_constants, constant_name)
  is_extension_tables || is_capability_metadata
}
