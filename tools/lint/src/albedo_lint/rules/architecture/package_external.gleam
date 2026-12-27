//// A workspace package binds only Erlang it owns or OTP
//// (robot-docs/workspace-packages.md, "Dependency direction"). A package's
//// `@external(erlang, ...)` may name a module of an OTP application, an `.erl`
//// file in its own `src/` (its tests may also bind its `test/` ones), or a
//// Hex dependency's Erlang module listed in `hex_natives` when the package
//// names that dependency itself. It never names a compiled Gleam module such
//// as `albedo_process@registry`: import the Gleam module instead.
////
//// Extension packages get `albedo_extension_external` on top, which refuses
//// OTP too. This rule does not replace or weaken that one.

import albedo_lint/index.{type Index, type Package}
import albedo_lint/layout
import glance
import gleam/list
import gleam/result
import gleam/string
import glinter/rule

const name = "albedo_package_external"

/// Hex packages' Erlang modules a workspace package may bind, when its
/// `gleam.toml` names the Hex package (its `[dev-dependencies]` count for its
/// tests): the module, the Hex package, and why a binding is needed.
const hex_natives = [
  #(
    "gleam_stdlib",
    "gleam_stdlib",
    "gleam_stdlib's own FFI, for operations its Gleam API does not expose",
  ),
  #(
    "esqlite3",
    "esqlite",
    "the SQLite driver under sqlight, for what sqlight does not expose",
  ),
  #(
    "yamerl_constr",
    "yamerl",
    "the YAML parser the SDK reads frontmatter with; yamerl has no Gleam API",
  ),
  #(
    "yamerl_parser",
    "yamerl",
    "yamerl's tokenizer, used by the SDK to reject YAML anchors and aliases before construction",
  ),
]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) {
      index.paths_of(index, source)
      |> list.filter_map(fn(path) {
        use #(directory, package_name) <- result.try(layout.package_of(path))
        use _ <- result.try(case package_name {
          "albedo" -> Error(Nil)
          _ -> Ok(Nil)
        })
        use package <- result.map(index.package(index, directory))
        #(package, !layout.is_source(path))
      })
      |> list.flat_map(fn(entry) {
        let #(package, testing) = entry
        let checked =
          rule.new(name:)
          |> rule.with_simple_function_visitor(visitor: fn(definition, span) {
            list.filter_map(definition.attributes, fn(attribute) {
              check_external_attribute(index, package, testing, attribute, span)
            })
          })
        rule.visit_module(module:, schema: checked, source:).0
      })
      |> list.unique
    },
  )
}

fn check_external_attribute(
  index: Index,
  package: Package,
  testing: Bool,
  attribute: glance.Attribute,
  span: glance.Span,
) -> Result(rule.RuleError, Nil) {
  case attribute {
    glance.Attribute(
      "external",
      [glance.Variable(_, "erlang"), glance.String(_, native), _],
    ) ->
      case refusal(index, package, testing, native) {
        Ok(Nil) -> Error(Nil)
        Error(#(message, details)) ->
          Ok(rule.error(message:, details:, location: span))
      }
    _ -> Error(Nil)
  }
}

/// `Ok(Nil)` when the package may bind `native`, or the finding's message and
/// details.
fn refusal(
  index: Index,
  package: Package,
  testing: Bool,
  native: String,
) -> Result(Nil, #(String, String)) {
  let owned =
    list.contains(package.natives, native)
    || testing
    && list.contains(package.test_natives, native)
  let declared = fn(hex) {
    list.contains(package.dependencies, hex)
    || testing
    && list.contains(package.dev_dependencies, hex)
  }
  case string.contains(native, "@") {
    True ->
      Error(#(
        native <> " is a compiled Gleam module name",
        "Import the Gleam module instead of binding its compiled name, which changes when the module moves and bypasses the dependency the compiler checks.",
      ))
    False ->
      case owned || index.is_otp(index, native) {
        True -> Ok(Nil)
        False ->
          case list.find(hex_natives, fn(entry) { entry.0 == native }) {
            Ok(#(_, hex, _)) ->
              case declared(hex) {
                True -> Ok(Nil)
                False ->
                  Error(#(
                    native
                      <> " belongs to the Hex package "
                      <> hex
                      <> ", which this package does not depend on itself",
                    "Name "
                      <> hex
                      <> " in this package's gleam.toml, so the binding does not rely on another package bringing it in.",
                  ))
              }
            Error(Nil) ->
              Error(#(
                native <> " is not an Erlang module of this package or of OTP",
                "Bind only OTP or an .erl file in this package's src/. Call another package through its Gleam API. A Hex dependency's Erlang module needs an entry in albedo_package_external's hex_natives with its reason.",
              ))
          }
      }
  }
}
