//// Extensions reach the daemon's store through their own `sdk/storage`
//// handle, not the shared `sdk/store` (robot-docs/extensions.md). Only the
//// host builds a handle, grants it feature owners, declares its
//// capabilities, binds it to a session, or calls host-only SDK entry points,
//// so those modules and functions are refused in extension code and shared
//// libraries. Only a shared library (`layout.libraries`) declares the owner
//// of its tables with `storage.owned_by`.
////
//// The SDK readers in `host_readers` take a raw connection and access a
//// session's stored data without capability checks, so only core calls them.

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import glinter/rule

const store = "albedo_sdk/store"

const storage = "albedo_sdk/storage"

/// SDK modules reserved for the daemon host.
const blocked_modules = [
  store,
  "albedo_sdk/core_tables",
  "albedo_sdk/oauth_flows",
  "albedo_sdk/helper_trace",
  "albedo_sdk/observation",
  "albedo_sdk/published_defaults",
  "albedo_sdk/settings_documents",
]

/// Every module under these paths is reserved for the host. The modules under
/// `albedo_sdk/extension/` install, scope, and dispatch extensions; what an
/// extension itself uses stays in `albedo_sdk/extension`.
const blocked_prefixes = ["albedo_sdk/extension/", "albedo_sdk/generated/sql/"]

/// Host-only functions in SDK modules: module path and function names.
const host_only_modules = [
  #(storage, [
    "new", "host", "grant", "declare", "bind", "ledger", "core", "is_host",
    "require_host", "reads_any_session_or_bound",
  ]),
  #("albedo_sdk/peers", ["start", "empty", "denied", "scope", "retain"]),
  #("albedo_sdk/credential_store", [
    "migrate", "migrated", "config", "profile", "mcp", "mcp_editor",
  ]),
  #("albedo_sdk/settings_store", [
    "recover", "read_capabilities", "guarded", "read", "read_dynamic", "object",
    "commit_group", "check", "load", "commit", "with_lock",
  ]),
  #("albedo_sdk/migration", [
    "apply", "record", "recorded", "unknown", "back_up", "read_waiting",
    "refusal",
  ]),
  #("albedo_sdk/host_resources", [
    "install", "installed", "assets", "trusted_roots", "open_python",
    "open_kernel_script",
  ]),
  #("albedo_sdk/extension", [
    "install", "install_for_platform", "migrate", "migration_names",
    "breaking_migration_names", "settings_sections", "conflict", "module_clash",
    "duplicate_capabilities", "storage_of", "session_storage_of", "unscoped",
    "scoped", "scoped_tool", "scoped_commands", "hook_context", "gate_host",
    "gate_daemon", "gate_preparation", "gate_setup", "gate_bindings",
    "gate_activation", "gate_invocation", "gate_startup", "transfers",
    "compaction", "cleaners", "quota_sources", "profile_model", "agent_launch",
    "key_environment", "followers", "schedules", "notes", "folds",
    "reload_catalogs", "model_info", "provider_model_names",
    "provider_model_names_ready", "service", "searches", "finders",
    "worktree_providers", "imagegens", "logins", "resolve_login", "mcp_servers",
    "editor_mcp_probe", "editor_sign_in", "fast_mode", "cyber_catalog",
    "cyber_access", "upstream", "declare", "declared", "contribution_routes",
    "invoke", "recover", "owned_value", "bind_model", "route_upstream",
    "preparation_owner", "rename_session_choices", "session_searches",
  ]),
]

/// SDK and core functions that read or write a session's stored data through
/// a raw connection, which no capability check covers. Extensions use the
/// handle-taking APIs instead (`capability.session_functions`,
/// `capability.functions`).
const host_readers = [
  #("albedo_sdk/images", "read_in"),
  #("albedo_sdk/images", "store_images"),
  #("albedo_sdk/images", "insert"),
  #("albedo_sdk/follow", "apply"),
]

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_extension_raw_store",
    default_severity: rule.Warning,
    run: fn(module, source) {
      let paths =
        index.paths_of(index, source)
        |> list.filter(layout.is_source)
        |> list.filter(fn(path) {
          is_ok(layout.extension_of(path)) || is_ok(layout.library_of(path))
        })
      case paths {
        [] -> []
        _ -> {
          let library =
            list.all(paths, fn(path) { is_ok(layout.library_of(path)) })
          list.append(blocked_imports(module), restricted_uses(module, library))
        }
      }
    },
  )
}

fn is_ok(value: Result(a, b)) -> Bool {
  case value {
    Ok(_) -> True
    Error(_) -> False
  }
}

fn blocked_imports(module: glance.Module) -> List(rule.RuleError) {
  list.filter_map(module.imports, fn(definition) {
    let imported = definition.definition
    let path = imported.module
    let location = imported.location
    case path == store {
      True ->
        Ok(rule.error(
          message: store <> " gives an extension the shared store",
          details: "Use the storage.Storage handle in your context and the albedo_sdk/storage operations.",
          location:,
        ))
      False ->
        case
          list.contains(blocked_modules, path)
          || list.any(blocked_prefixes, string.starts_with(path, _))
        {
          True ->
            Ok(rule.error(
              message: path <> " is internal to the daemon host",
              details: "Use the public albedo_sdk APIs and handles passed in your extension context.",
              location:,
            ))
          False -> Error(Nil)
        }
    }
  })
}

type Restriction {
  HostOnly
  RawReader
}

/// Every call or reference to a host-only SDK function or raw connection
/// reader, qualified under any alias or imported unqualified.
fn restricted_uses(
  module: glance.Module,
  library: Bool,
) -> List(rule.RuleError) {
  let restricted = restricted_members(library)
  let qualifiers = restricted_qualifiers(module, restricted)
  let unqualified =
    list.flat_map(module.imports, fn(definition) {
      let imported = definition.definition
      list.filter_map(imported.unqualified_values, fn(value) {
        find_restriction(restricted, imported.module, value.name)
        |> result.map(fn(kind) {
          restriction_error(
            kind,
            imported.module,
            value.name,
            imported.location,
          )
        })
      })
    })
  // Every `qualifier.member` naming an import counts, even when a local shares
  // the qualifier: Gleam falls back to the module when the local's type has no
  // such field, and the lint has no types to tell the two apart.
  let qualified =
    list.flat_map(expressions.in_module(module), fn(expression) {
      case expression {
        glance.FieldAccess(span, glance.Variable(_, qualifier), function) ->
          case list.key_find(qualifiers, qualifier) {
            Ok(path) ->
              case find_restriction(restricted, path, function) {
                Ok(kind) -> [restriction_error(kind, path, function, span)]
                Error(Nil) -> []
              }
            Error(Nil) -> []
          }
        _ -> []
      }
    })
  list.append(unqualified, qualified)
}

fn restricted_members(library: Bool) -> List(#(String, String, Restriction)) {
  let host_pairs =
    list.flat_map(host_only_modules, fn(entry) {
      let #(path, names) = entry
      let names = case path == storage && !library {
        True -> ["owned_by", ..names]
        False -> names
      }
      list.map(names, fn(name) { #(path, name, HostOnly) })
    })
  let reader_pairs =
    list.map(host_readers, fn(entry) { #(entry.0, entry.1, RawReader) })
  list.append(host_pairs, reader_pairs)
}

fn restricted_qualifiers(
  module: glance.Module,
  restricted: List(#(String, String, Restriction)),
) -> List(#(String, String)) {
  list.filter_map(module.imports, fn(definition) {
    let imported = definition.definition
    case list.any(restricted, fn(entry) { entry.0 == imported.module }) {
      False -> Error(Nil)
      True ->
        case imported.alias {
          Some(glance.Named(alias)) -> Ok(#(alias, imported.module))
          Some(glance.Discarded(_)) -> Error(Nil)
          None ->
            string.split(imported.module, "/")
            |> list.last
            |> result.map(fn(last) { #(last, imported.module) })
        }
    }
  })
}

fn find_restriction(
  restricted: List(#(String, String, Restriction)),
  module_path: String,
  function: String,
) -> Result(Restriction, Nil) {
  list.find_map(restricted, fn(entry) {
    case entry.0 == module_path && entry.1 == function {
      True -> Ok(entry.2)
      False -> Error(Nil)
    }
  })
}

fn restriction_error(
  kind: Restriction,
  path: String,
  function: String,
  location: glance.Span,
) -> rule.RuleError {
  case kind {
    HostOnly ->
      case path == storage {
        True -> forged(function, location)
        False ->
          rule.error(
            message: path <> "." <> function <> " is reserved for the host",
            details: "Use the scoped handles, context fields, and extension callbacks passed by the host.",
            location:,
          )
      }
    RawReader ->
      rule.error(
        message: path
          <> "."
          <> function
          <> " reads a session's stored data through a raw connection",
        details: "Only core calls it: no capability check covers a connection. Read through the handle-taking SDK function instead, such as history.get, history.snapshot, or request_history.last_turn, which check the session against the handle (robot-docs/extensions.md, \"Extension capabilities\").",
        location:,
      )
  }
}

fn forged(function: String, location: glance.Span) -> rule.RuleError {
  case function {
    "owned_by" ->
      rule.error(
        message: "storage.owned_by declares a table owner outside a shared library",
        details: "Only a shared library (robot-docs/extensions.md, \"Shared library tables\") declares the owner of its tables. Declare the library's owner you call with extension.FeaturePlugin(library.owner()).",
        location:,
      )
    "ledger" ->
      rule.error(
        message: "storage.ledger gives an extension the shared store",
        details: "Pass the storage.Storage handle itself: SDK and core operations take it, and the ones capability.functions lists check its declared capabilities.",
        location:,
      )
    "declare" ->
      rule.error(
        message: "storage.declare sets a handle's capabilities outside the host",
        details: "Declare capabilities in the extension's `uses`; the host records them in the handle it passes.",
        location:,
      )
    "bind" ->
      rule.error(
        message: "storage.bind binds a handle to a session outside the host",
        details: "Use the handle the host passes in your context: one that carries a session is already bound to it.",
        location:,
      )
    _ ->
      rule.error(
        message: "storage."
          <> function
          <> " builds a storage handle outside the host",
        details: "Use the storage.Storage handle the host passes in your context; it is scoped to your extension's declared tables.",
        location:,
      )
  }
}
