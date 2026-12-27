//// Core reaches extensions through plugin contracts, not extension modules.
////
//// Every extension is a workspace package, `albedo_ext_<dir>`, and albedo's
//// own `src/` is core. Albedo depends on every extension package, so the
//// compiler accepts any import of their modules from core. This rule keeps
//// the one the design needs: the extension registry imports each extension's
//// top module only to call its constructors. Nothing else in core imports an
//// extension module or binds an Erlang module an extension owns. A package
//// cannot import an extension at all: it would have to declare the
//// extension package, which `test/packages.sh check` refuses.

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import glinter/rule

fn check_external_attribute(
  index: Index,
  attribute: glance.Attribute,
  span: glance.Span,
) -> Result(rule.RuleError, Nil) {
  case attribute {
    glance.Attribute(
      "external",
      [glance.Variable(_, "erlang"), glance.String(_, native), _],
    ) -> {
      // Native files are indexed. Generated BEAM modules instead carry
      // their Gleam module path with @ in place of each slash.
      let owner =
        index.native_owner(index, native)
        |> result.lazy_or(fn() {
          layout.extension_of_module(string.replace(native, "@", "/"))
        })
      case owner {
        Ok(owner) ->
          Ok(rule.error(
            message: native
              <> " is an Erlang module owned by the "
              <> owner
              <> " extension, bound from core",
            details: "Reach extension behavior through a plugin contract in the active composition, or move the native into a core module.",
            location: span,
          ))
        Error(_) -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_core_extension_import",
    default_severity: rule.Warning,
    run: fn(module, source) {
      index.paths_of(index, source)
      |> list.filter(is_core)
      |> list.flat_map(fn(path) {
        let registry = layout.is_registry(path)
        let checked =
          rule.new(name: "albedo_core_extension_import")
          |> rule.with_simple_function_visitor(visitor: fn(definition, span) {
            list.filter_map(definition.attributes, fn(attribute) {
              check_external_attribute(index, attribute, span)
            })
          })
          |> rule.with_simple_import_visitor(visitor: fn(definition) {
            check_import(definition.definition, registry)
          })
        let errors = rule.visit_module(module:, schema: checked, source:).0
        case registry {
          True -> list.append(errors, registry_references(module))
          False -> errors
        }
      })
      |> list.unique
    },
  )
}

fn check_import(entry: glance.Import, registry: Bool) -> List(rule.RuleError) {
  let imported = entry.module
  case
    layout.extension_of_module(imported),
    registry && layout.is_extension_top(imported),
    entry
  {
    Error(_), _, _ | _, True, glance.Import(_, _, None, [], []) -> []
    _, True, _ -> [
      rule.error(
        message: imported <> " must be imported as a whole under its own name",
        details: "The package builder selects constructors by their module name. Use a plain import and a qualified constructor call.",
        location: entry.location,
      ),
    ]
    _, False, _ -> [
      rule.error(
        message: imported <> " is an extension module imported from core",
        details: "Reach extension behavior through a plugin contract in the active composition, or move shared code into a core module or a shared library. Only the extension registry imports extensions, and only their top modules, albedo_ext_<dir>.",
        location: entry.location,
      ),
    ]
  }
}

/// The compiler checks the result type. Only direct constructor calls
/// in the declaration list can be removed when packaging a subset.
fn registry_references(module: glance.Module) -> List(rule.RuleError) {
  let constructors =
    module.functions
    |> list.filter(fn(item) { item.definition.name == "declared" })
    |> list.flat_map(fn(item) {
      list.flat_map(item.definition.body, constructor_spans)
    })
  expressions.in_module(module)
  |> list.filter_map(fn(expression) {
    case expression {
      glance.FieldAccess(span, glance.Variable(_, qualifier), member) ->
        case
          layout.is_extension_top(qualifier)
          && !list.contains(constructors, span)
        {
          True ->
            Ok(rule.error(
              message: qualifier
                <> "."
                <> member
                <> " is used outside extension registration",
              details: "Call zero-argument constructors directly in the List(extension.Extension) literal in declared(). Reach other behavior through a plugin contract.",
              location: span,
            ))
          False -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

fn constructor_spans(statement: glance.Statement) -> List(glance.Span) {
  case statement {
    glance.Assignment(
      annotation: Some(glance.NamedType(
        _,
        "List",
        None,
        [glance.NamedType(_, "Extension", Some("extension"), [])],
      )),
      value: glance.List(_, elements, None),
      ..,
    ) ->
      list.filter_map(elements, fn(element) {
        case element {
          glance.Call(_, glance.FieldAccess(span, ..), []) -> Ok(span)
          _ -> Error(Nil)
        }
      })
    _ -> []
  }
}

/// A source in albedo's own `src/`, the registry included. A workspace
/// package is never core: the SDK, the libraries and the extensions are
/// packages, which declare what they import.
fn is_core(path: String) -> Bool {
  layout.is_source(path)
  && {
    case layout.package_of(path) {
      Error(Nil) | Ok(#("apps/albedo", "albedo")) -> True
      _ -> False
    }
  }
}
