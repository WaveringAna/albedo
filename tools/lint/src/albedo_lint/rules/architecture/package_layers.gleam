//// Workspace package DAG layering (`albedo_package_layers`):
//// enforces a strict downward dependency hierarchy across `packages/*/src/`
//// (tiers 0..8) with zero cycles, zero same-tier peer imports, zero upward
//// edges, and zero exceptions.
////
//// Hard boundaries:
//// - No workspace package may import core daemon modules (`albedo` or
////   `albedo/*`).
//// - No workspace package may import extension modules (`albedo_ext_*`).
//// - Any new unclassified workspace package participating in workspace
////   imports is flagged until assigned a tier in `tier_of`.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/bool
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import glinter/rule

const name = "albedo_package_layers"

type ImportVerdict {
  Allowed
  HardForbidden(message: String, details: String)
  UnclassifiedPackage(package: String)
  LayerViolation(
    source_package: String,
    source_tier: Int,
    target_package: String,
    target_tier: Int,
  )
}

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) { check(index, module, source) },
  )
}

/// Strict DAG tier (0..8) for every workspace package under `packages/`.
/// Same-package imports are always allowed; cross-package imports must satisfy
/// `target_tier < source_tier`.
fn tier_of(package: String) -> Result(Int, Nil) {
  case package {
    // Tier 0: zero internal workspace dependencies
    "albedo_env"
    | "albedo_image"
    | "albedo_protect"
    | "aws_event_stream"
    | "aws_sigv4" -> Ok(0)
    // Tier 1: low-level primitives (Tier 0 only)
    "albedo_bytes" | "albedo_clock" | "albedo_jwt" -> Ok(1)
    // Tier 2: runtime, transport, encoding, and property primitives (Tiers 0..1)
    "albedo_http"
    | "albedo_json"
    | "albedo_oauth"
    | "albedo_ports"
    | "albedo_process"
    | "albedo_property"
    | "albedo_sse"
    | "albedo_web" -> Ok(2)
    // Tier 3: file, SQLite, HTTP API wire, and provider-neutral model
    // contracts (Tiers 0..2)
    "albedo_file" | "albedo_model" | "albedo_sqlite" | "albedo_wire" -> Ok(3)
    // Tier 4: streaming model pump and local model files (Tiers 0..3)
    "albedo_local_models" | "albedo_model_stream" -> Ok(4)
    // Tier 5: provider wire protocols (Tiers 0..4)
    "albedo_anthropic" | "albedo_gemini" | "albedo_openai" -> Ok(5)
    // Tier 6: OpenCode shared provider wire over OpenAI (Tiers 0..5)
    "albedo_opencode" -> Ok(6)
    // Tier 7: extension SDK (Tiers 0..6)
    "albedo_sdk" -> Ok(7)
    // Tier 8: shared extension libraries (Tiers 0..7)
    "albedo_lcm"
    | "albedo_models_dev"
    | "albedo_questions"
    | "albedo_rolling" -> Ok(8)
    _ -> Error(Nil)
  }
}

fn check(
  index: Index,
  module: glance.Module,
  source: String,
) -> List(rule.RuleError) {
  let source_packages =
    index.paths_of(index, source)
    |> list.filter_map(source_package_of)
    |> list.unique
  case source_packages {
    [] -> []
    _ ->
      module.imports
      |> list.flat_map(fn(definition) {
        let imported = definition.definition.module
        let location = definition.definition.location
        list.filter_map(source_packages, fn(source_package) {
          check_import(index, source_package, imported, location)
        })
      })
      |> list.unique
  }
}

fn check_import(
  index: Index,
  source_package: String,
  imported: String,
  location: glance.Span,
) -> Result(rule.RuleError, Nil) {
  case classify_import(index, source_package, imported) {
    Allowed -> Error(Nil)
    HardForbidden(message:, details:) ->
      Ok(rule.error(message:, details:, location:))
    UnclassifiedPackage(package:) ->
      Ok(rule.error(
        message: package
          <> " is an unclassified workspace package in import "
          <> source_package
          <> " -> "
          <> imported,
        details: "Assign this workspace package a tier in tier_of inside tools/lint/src/albedo_lint/rules/architecture/package_layers.gleam and document it in robot-docs/gleam-lint.md.",
        location:,
      ))
    LayerViolation(source_package:, source_tier:, target_package:, target_tier:) ->
      Ok(rule.error(
        message: source_package
          <> " (tier "
          <> int.to_string(source_tier)
          <> ") imports "
          <> imported
          <> " ("
          <> target_package
          <> ", tier "
          <> int.to_string(target_tier)
          <> ")",
        details: "Keep cross-package imports strictly downward across package tiers (0..8), with no same-tier peer imports and no upward edges. Move shared types to a lower package or invert the dependency with a callback.",
        location:,
      ))
  }
}

fn classify_import(
  index: Index,
  source_package: String,
  imported: String,
) -> ImportVerdict {
  let target_package = top_module(imported)
  case target_package == "albedo", layout.extension_of_module(imported) {
    True, _ ->
      HardForbidden(
        message: imported
          <> " is a core daemon module imported from workspace package "
          <> source_package,
        details: "Workspace packages under packages/ must not import core daemon modules (albedo or albedo/*). Pass behavior as parameters or move shared contracts into a lower workspace package.",
      )
    False, Ok(extension) ->
      HardForbidden(
        message: imported
          <> " belongs to the "
          <> extension
          <> " extension, imported from workspace package "
          <> source_package,
        details: "Workspace packages under packages/ must not import extension modules (albedo_ext_*). Coordinate through an albedo_sdk plugin contract instead.",
      )
    False, Error(Nil) -> {
      let owner =
        index.defining_package(index, imported)
        |> result.unwrap(target_package)
      classify_workspace_import(index, source_package, owner)
    }
  }
}

fn classify_workspace_import(
  index: Index,
  source_package: String,
  target_package: String,
) -> ImportVerdict {
  use <- bool.guard(!is_workspace_target(index, target_package), Allowed)
  case tier_of(source_package), tier_of(target_package) {
    Error(Nil), _ -> UnclassifiedPackage(source_package)
    _, Error(Nil) -> UnclassifiedPackage(target_package)
    Ok(source_tier), Ok(target_tier) ->
      case source_package == target_package || target_tier < source_tier {
        True -> Allowed
        False ->
          LayerViolation(
            source_package:,
            source_tier:,
            target_package:,
            target_tier:,
          )
      }
  }
}

fn is_workspace_target(index: Index, target_package: String) -> Bool {
  result.is_ok(tier_of(target_package))
  || string.starts_with(target_package, "albedo_")
  || result.is_ok(index.package(index, "packages/" <> target_package))
}

fn source_package_of(path: String) -> Result(String, Nil) {
  use <- bool.guard(!layout.is_source(path), Error(Nil))
  case layout.package_of(path) {
    Ok(#(directory, package)) -> {
      use <- bool.guard(!string.starts_with(directory, "packages/"), Error(Nil))
      Ok(package)
    }
    Error(Nil) -> Error(Nil)
  }
}

fn top_module(module_name: String) -> String {
  string.split(module_name, "/")
  |> list.first
  |> result.unwrap("")
}
