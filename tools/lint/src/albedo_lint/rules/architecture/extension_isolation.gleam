//// Extension isolation rule (`albedo_extension_isolation`):
//// extensions under `extensions/<name>/src/` must not import another
//// extension (`albedo_ext_<other>`) or core daemon modules (`albedo` or
//// `albedo/*`). Zero exceptions.

import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import gleam/string
import glinter/rule

const name = "albedo_extension_isolation"

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) { check(index, module, source) },
  )
}

fn check(
  index: Index,
  module: glance.Module,
  source: String,
) -> List(rule.RuleError) {
  let owners =
    index.paths_of(index, source)
    |> list.filter(layout.is_source)
    |> list.filter_map(layout.extension_of)
    |> list.unique
  case owners {
    [] -> []
    _ ->
      module.imports
      |> list.flat_map(fn(definition) {
        let imported = definition.definition.module
        let location = definition.definition.location
        list.filter_map(owners, fn(own) {
          check_import(own, imported, location)
        })
      })
      |> list.unique
  }
}

fn check_import(
  own: String,
  imported: String,
  location: glance.Span,
) -> Result(rule.RuleError, Nil) {
  case is_core_module(imported), layout.extension_of_module(imported) {
    True, _ ->
      Ok(rule.error(
        message: imported
          <> " is a core daemon module imported from extension "
          <> own,
        details: "Extensions must not import core daemon modules (albedo or albedo/*). Reach host behavior through albedo_sdk or a shared workspace package.",
        location:,
      ))
    False, Ok(other) if other != own ->
      Ok(rule.error(
        message: imported
          <> " belongs to the "
          <> other
          <> " extension, imported from extension "
          <> own,
        details: "Extensions must stay isolated from one another. Move shared code into a shared library package under packages/ or coordinate through an albedo_sdk plugin contract.",
        location:,
      ))
    False, _ -> Error(Nil)
  }
}

fn is_core_module(module_name: String) -> Bool {
  module_name == "albedo" || string.starts_with(module_name, "albedo/")
}
