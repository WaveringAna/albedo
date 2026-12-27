//// First-party source modules (`apps/*/src`, `packages/*/src`, and
//// `extensions/*/src`) do not declare `@external(erlang, "gleam_stdlib",
//// "identity")` unchecked casts outside the reviewed
//// `#(module, function, signature)` allow-list in `reviewed`
//// (robot-docs/gleam-lint.md, "Unchecked cast rule"). Prefer
//// `albedo_bytes/term.to_dynamic` for upcasts, `gleam/dynamic/decode` for
//// decoding, `albedo_process.decode_pid` / `albedo_process.pid_decoder` for
//// Erlang pids, and `albedo_bytes.utf8` / `albedo_bytes.utf8_lossy` for UTF-8
//// text.

import albedo_lint/edge_scan
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import glinter/rule

const name = "albedo_unchecked_cast"

const details =
  "Use albedo_bytes/term.to_dynamic for upcasts, gleam/dynamic/decode for decoding, albedo_process.decode_pid for pids, or albedo_bytes.utf8 / albedo_bytes.utf8_lossy for text. Add genuinely unavoidable FFI coercions to reviewed in tools/lint/src/albedo_lint/rules/safety/unchecked_cast.gleam with their exact type signature and a one-line reason."

/// One reviewed `@external(erlang, "gleam_stdlib", "identity")` binding,
/// scoped to a single `#(module, function, signature)` tuple so an allow-listed
/// module cannot add a second unreviewed cast or silently widen a reviewed
/// cast's type signature.
pub type Allowed {
  Allowed(module: String, function: String, signature: String, why: String)
}

/// A problem found while verifying `reviewed` against indexed source modules.
pub type AllowListProblem {
  /// The allow-list entry matches no `@external(erlang, "gleam_stdlib",
  /// "identity")` declaration with the expected signature.
  StaleEntry(Allowed)
  /// A module named in `reviewed` could not be parsed by Glance.
  ParseError(path: String)
}

/// Reviewed `@external(erlang, "gleam_stdlib", "identity")` bindings across
/// `apps/*/src`, `packages/*/src`, and `extensions/*/src`.
pub const reviewed: List(Allowed) = [
  Allowed(
    "albedo/assembly/composition/extension_cache",
    "coerce",
    "Dynamic -> a",
    "unboxes the sealed-build extension config term decoded by binary_to_term",
  ),
  Allowed(
    "albedo/lifecycle/boot_code",
    "unsafe_charlist",
    "Dynamic -> Charlist",
    "reads Charlist paths from code:where_is_file/1 and the {albedo_code, cache} persistent term",
  ),
  Allowed(
    "albedo/runtime/admission",
    "coerce",
    "a -> b",
    "builds ETS match-spec variables and erases polymorphic worker envelope and cancel callbacks",
  ),
  Allowed(
    "albedo/records/storage/submission",
    "unsafe_coerce",
    "Dynamic -> a",
    "upgrades persisted older-arity submission tuples to the current Gleam record shape",
  ),
  Allowed(
    "albedo/records/storage/active_output_store",
    "unsafe_text",
    "BitArray -> String",
    "passes raw pread slices that may start on a UTF-8 continuation byte to http_api.content_slice",
  ),
  Allowed(
    "albedo_bytes",
    "unchecked_text",
    "BitArray -> String",
    "post-validation zero-copy UTF-8 cast after unicode:characters_to_binary",
  ),
  Allowed(
    "albedo_bytes/term",
    "to_dynamic",
    "a -> Dynamic",
    "canonical upcast boxing Gleam terms as Dynamic for Erlang interop",
  ),
  Allowed(
    "albedo_bytes/text",
    "as_text",
    "BitArray -> String",
    "post-validation zero-copy UTF-8 cast after unicode:characters_to_binary",
  ),
  Allowed(
    "albedo_http",
    "coerce",
    "a -> b",
    "Erlang socket, option, and result term interop with albedo_http/connect and ssl",
  ),
  Allowed(
    "albedo_http/body",
    "coerce",
    "a -> b",
    "embeds deferred, digest, and compressed body records inside StringTree iodata",
  ),
  Allowed(
    "albedo_http/buffered",
    "unchecked_text",
    "BitArray -> String",
    "passes arbitrary binary request bodies through StringTree iodata to albedo_http.open_method",
  ),
  Allowed(
    "albedo_http/connect",
    "coerce",
    "a -> b",
    "Erlang gen_tcp and ssl option proplist, socket tuple, and error term interop",
  ),
  Allowed(
    "albedo_http/pool",
    "coerce",
    "a -> b",
    "casts the fixed albedo_http_pool atom to process.Name(Message) and subject tag",
  ),
  Allowed(
    "albedo_json",
    "as_json",
    "String -> Json",
    "treats already-encoded JSON text as gleam/json.Json iodata",
  ),
  Allowed(
    "albedo_json/fields",
    "coerce",
    "a -> b",
    "zero-copy field extraction from decoded JSON maps after runtime type guards",
  ),
  Allowed(
    "albedo_model",
    "coerce",
    "a -> b",
    "embeds deferred request body parts and raw iodata pieces inside gleam/json.Json",
  ),
  Allowed(
    "albedo_openai/attestation",
    "coerce",
    "a -> b",
    "embeds a streaming request_body.digest placeholder inside gleam/json.Json iodata",
  ),
  Allowed(
    "albedo_ports/subprocess",
    "unchecked_text",
    "BitArray -> String",
    "returns raw child stdout bytes as text without UTF-8 validation",
  ),
  Allowed(
    "albedo_process",
    "static_name",
    "Atom -> Name(a)",
    "casts a fixed registered service atom to process.Name",
  ),
  Allowed(
    "albedo_process",
    "unsafe_pid",
    "Dynamic -> Pid",
    "checked Pid cast guarded by erlang:is_pid inside decode_pid and pid_decoder",
  ),
  Allowed(
    "albedo_process/actor_call",
    "alias_address",
    "Dynamic -> Pid",
    "treats an OTP monitor([alias]) reference as a Pid for unsafely_create_subject",
  ),
  Allowed(
    "albedo_process/actor_call",
    "alias_monitor",
    "Dynamic -> Monitor",
    "treats an OTP monitor([alias]) reference as a process.Monitor for select_specific_monitor",
  ),
  Allowed(
    "albedo_process/pinned",
    "coerce",
    "a -> b",
    "boxes and unboxes typed values stored under a module-private persistent_term key",
  ),
  Allowed(
    "albedo_sdk/image_codec",
    "coerce",
    "a -> b",
    "walks and rewrites persisted Erlang image terms (tuples, lists, maps, closures)",
  ),
  Allowed(
    "albedo_sdk/peers",
    "from_dynamic",
    "Dynamic -> a",
    "unboxes a peer service value stored under its phantom-typed Key(service)",
  ),
  Allowed(
    "aws_event_stream",
    "unchecked_text",
    "BitArray -> String",
    "post-validation zero-copy UTF-8 cast after unicode:characters_to_binary in leaf package",
  ),
]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) { check(index, reviewed, module, source) },
  )
}

/// The rule with a given allow-list, for tests.
pub fn rule_with(index: Index, entries: List(Allowed)) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) { check(index, entries, module, source) },
  )
}

fn inspect_source(
  file: #(String, String),
  needed_modules: List(String),
) -> Result(#(String, Result(List(#(String, String)), String)), Nil) {
  let #(path, source) = file
  use module_name <- result.try(layout.module_of(path))
  case list.contains(needed_modules, module_name) {
    False -> Error(Nil)
    True ->
      case glance.module(source) {
        Ok(parsed) ->
          Ok(#(
            module_name,
            Ok(
              identity_externals(parsed)
              |> list.map(fn(item) { #(item.0, item.1) }),
            ),
          ))
        Error(_) -> Ok(#(module_name, Error(path)))
      }
  }
}

/// Allow-list entries whose module is missing from `index` or no longer
/// declares a matching `@external(erlang, "gleam_stdlib", "identity")` binding
/// with the reviewed signature, plus parse errors on allow-listed files.
pub fn stale_entries(
  index: Index,
  entries: List(Allowed),
) -> List(AllowListProblem) {
  let needed_modules =
    entries
    |> list.map(fn(entry) { entry.module })
    |> list.unique
  let inspected =
    index.sources(index)
    |> list.filter_map(inspect_source(_, needed_modules))
  let scan = edge_scan.collect(inspected, [], list.append)
  let parse_errors =
    list.map(scan.failures, fn(failure) { ParseError(failure.1) })
  let failed_modules = list.map(scan.failures, fn(failure) { failure.0 })
  let stale =
    list.filter_map(entries, fn(entry) {
      let found = dict.get(scan.found, entry.module) |> result.unwrap([])
      case
        list.contains(failed_modules, entry.module)
        || list.contains(found, #(entry.function, entry.signature))
      {
        True -> Error(Nil)
        False -> Ok(StaleEntry(entry))
      }
    })
  list.append(parse_errors, stale)
}

pub fn describe_stale(problem: AllowListProblem) -> String {
  case problem {
    StaleEntry(entry) ->
      entry.module
      <> "."
      <> entry.function
      <> " ("
      <> entry.signature
      <> "): "
      <> name
      <> ": the allow-list entry matches no @external(erlang, \"gleam_stdlib\", \"identity\") binding with that signature. Update or delete it in tools/lint/src/albedo_lint/rules/safety/unchecked_cast.gleam."
    ParseError(path) ->
      path
      <> ": "
      <> name
      <> ": could not parse file while checking unchecked_cast allow-list."
  }
}

fn check(
  index: Index,
  entries: List(Allowed),
  module: glance.Module,
  source: String,
) -> List(rule.RuleError) {
  let modules =
    index.paths_of(index, source)
    |> list.filter(layout.is_source)
    |> list.filter_map(layout.module_of)
    |> list.unique
  case modules {
    [] -> []
    _ ->
      identity_externals(module)
      |> list.filter_map(fn(found) {
        let #(function_name, signature, span) = found
        case
          list.any(modules, fn(path) {
            !is_allowed(entries, path, function_name, signature)
          })
        {
          True ->
            Ok(rule.error(
              message: function_name
                <> " ("
                <> signature
                <> ") declares an unreviewed gleam_stdlib:identity unchecked cast",
              details:,
              location: span,
            ))
          False -> Error(Nil)
        }
      })
  }
}

fn is_allowed(
  entries: List(Allowed),
  module: String,
  function: String,
  signature: String,
) -> Bool {
  list.any(entries, fn(entry) {
    entry.module == module
    && entry.function == function
    && entry.signature == signature
  })
}

fn identity_externals(
  module: glance.Module,
) -> List(#(String, String, glance.Span)) {
  list.flat_map(module.functions, fn(definition) {
    let function = definition.definition
    let function_name = function.name
    let span = function.location
    let signature = signature_of(function)
    list.filter_map(definition.attributes, fn(attribute) {
      case attribute {
        glance.Attribute(
          "external",
          [
            glance.Variable(_, "erlang"),
            glance.String(_, "gleam_stdlib"),
            glance.String(_, "identity"),
          ],
        ) -> Ok(#(function_name, signature, span))
        _ -> Error(Nil)
      }
    })
  })
}

/// Canonical parameter and return signature with module qualifiers stripped
/// from named types and type variables normalized (`a`, `b`, `c`, ...) in
/// order of first appearance.
fn signature_of(function: glance.Function) -> String {
  let #(vars, param_texts) =
    list.map_fold(function.parameters, dict.new(), fn(vars, param) {
      case param.type_ {
        Some(t) -> render_type(t, vars)
        None -> #(vars, "_")
      }
    })
  let #(_, return_text) = case function.return {
    Some(t) -> render_type(t, vars)
    None -> #(vars, "_")
  }
  let left = case param_texts {
    [one] -> one
    many -> "(" <> string.join(many, ", ") <> ")"
  }
  left <> " -> " <> return_text
}

fn render_type(
  t: glance.Type,
  vars: dict.Dict(String, String),
) -> #(dict.Dict(String, String), String) {
  case t {
    glance.NamedType(name:, parameters:, ..) ->
      case parameters {
        [] -> #(vars, name)
        _ -> {
          let #(vars, rendered) = render_types(parameters, vars)
          #(vars, name <> "(" <> string.join(rendered, ", ") <> ")")
        }
      }
    glance.TupleType(elements:, ..) -> {
      let #(vars, rendered) = render_types(elements, vars)
      #(vars, "#(" <> string.join(rendered, ", ") <> ")")
    }
    glance.FunctionType(parameters:, return:, ..) -> {
      let #(vars, rendered) = render_types(parameters, vars)
      let #(vars, ret) = render_type(return, vars)
      #(vars, "fn(" <> string.join(rendered, ", ") <> ") -> " <> ret)
    }
    glance.VariableType(name:, ..) ->
      case dict.get(vars, name) {
        Ok(normalized) -> #(vars, normalized)
        Error(Nil) -> {
          let normalized = var_name(dict.size(vars))
          #(dict.insert(vars, name, normalized), normalized)
        }
      }
    glance.HoleType(..) -> #(vars, "_")
  }
}

fn render_types(
  types: List(glance.Type),
  vars: dict.Dict(String, String),
) -> #(dict.Dict(String, String), List(String)) {
  list.map_fold(types, vars, fn(acc, item) { render_type(item, acc) })
}

fn var_name(index: Int) -> String {
  case index {
    0 -> "a"
    1 -> "b"
    2 -> "c"
    3 -> "d"
    4 -> "e"
    5 -> "f"
    _ -> "t" <> int.to_string(index)
  }
}
