//// glinter with albedo's own rules. `test/checks/gleam-lint.sh` runs it against the
//// checkout; the rules are configured in `apps/albedo/gleam.toml` next to the
//// built-in ones. `--erlang-registrations` runs the Erlang source check from
//// `albedo_lint/erlang_registrations`, and `--check-allowlists` verifies that
//// the Gleam allow-lists in `tools/lint` have no stale entries or parse errors
//// against the checkout.

import albedo_lint/erlang_registrations
import albedo_lint/index
import albedo_lint/registrations
import albedo_lint/rules/architecture/core_extension_import
import albedo_lint/rules/architecture/core_layers
import albedo_lint/rules/architecture/extension_external
import albedo_lint/rules/architecture/extension_isolation
import albedo_lint/rules/architecture/package_external
import albedo_lint/rules/architecture/package_layers
import albedo_lint/rules/architecture/unused_exports
import albedo_lint/rules/ownership/atomics_owner
import albedo_lint/rules/ownership/base64_owner
import albedo_lint/rules/ownership/clock
import albedo_lint/rules/ownership/env_owner
import albedo_lint/rules/ownership/file_owner
import albedo_lint/rules/ownership/logging_owner
import albedo_lint/rules/ownership/os_owner
import albedo_lint/rules/ownership/process_kill
import albedo_lint/rules/ownership/process_local_owner
import albedo_lint/rules/ownership/process_registration
import albedo_lint/rules/ownership/unicode_owner
import albedo_lint/rules/ownership/unique_integer_owner
import albedo_lint/rules/quality/complexity
import albedo_lint/rules/quality/http_json_object
import albedo_lint/rules/quality/http_manual_decoder
import albedo_lint/rules/quality/http_options
import albedo_lint/rules/quality/nolint_reason
import albedo_lint/rules/quality/refusal_owner
import albedo_lint/rules/quality/test_sleep
import albedo_lint/rules/quality/text_decisions
import albedo_lint/rules/quality/text_scalars
import albedo_lint/rules/quality/token_estimates
import albedo_lint/rules/safety/actor_call
import albedo_lint/rules/safety/banned_stdlib
import albedo_lint/rules/safety/dynamic_atom
import albedo_lint/rules/safety/extension_capability
import albedo_lint/rules/safety/extension_spawn
import albedo_lint/rules/safety/resolve_within
import albedo_lint/rules/safety/unchecked_cast
import albedo_lint/rules/storage/extension_raw_store
import albedo_lint/rules/storage/sqlite_close
import albedo_lint/rules/storage/store_discipline
import albedo_lint/rules/storage/table_ownership
import albedo_lint/rules/storage/term_codec
import argv
import gleam/dict
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import gleam/string
import glinter
import glinter/config
import glinter/ignore
import glinter/rule
import glinter/source
import simplifile

pub fn main() -> Nil {
  let arguments = argv.load().arguments
  let #(project_dir, cli_paths) = parse_cli_args(arguments)
  let root = option.unwrap(project_dir, ".")
  case
    list.contains(arguments, "--erlang-registrations"),
    list.contains(arguments, "--check-allowlists")
  {
    True, _ -> erlang_registrations_main(root)
    _, True -> check_allowlists_main(root)
    False, False -> {
      let project_prefix = case project_dir {
        Some(dir) ->
          case string.ends_with(dir, "/") {
            True -> dir
            False -> dir <> "/"
          }
        None -> ""
      }
      let cfg = load_config(project_prefix <> "gleam.toml")
      let unused_exports_severity = configured_unused_exports_severity(cfg)
      use index <- scoped_for_run(root, unused_exports_severity)
      check_sql_sources(index)
      let extra_rules = base_rules(index)
      let extra_rules = case unused_exports_severity {
        Some(severity) -> {
          let targets = target_file_set(project_prefix, cli_paths, cfg)
          list.append(extra_rules, [
            unused_exports.rule_for_files(index, severity, Some(targets)),
          ])
        }
        None -> extra_rules
      }
      glinter.run(extra_rules: complexity_rules(cfg, extra_rules))
    }
  }
}

/// Every project rule name `albedo_lint` can register for a run.
pub fn registered_rule_names(indexed: index.Index) -> List(String) {
  [
    complexity.function_rule_name,
    complexity.module_rule_name,
    rule.name(unused_exports.rule(indexed)),
    ..list.map(base_rules(indexed), rule.name)
  ]
}

fn base_rules(indexed: index.Index) -> List(rule.Rule) {
  [
    text_scalars.rule(indexed),
    text_decisions.rule(indexed),
    token_estimates.rule(indexed),
    actor_call.rule(indexed),
    atomics_owner.rule(indexed),
    base64_owner.rule(indexed),
    clock.rule(indexed),
    dynamic_atom.rule(indexed),
    env_owner.rule(indexed),
    file_owner.rule(indexed),
    logging_owner.rule(indexed),
    os_owner.rule(indexed),
    process_kill.rule(indexed),
    process_local_owner.rule(indexed),
    store_discipline.rule(indexed),
    term_codec.rule(indexed),
    test_sleep.rule(indexed),
    unchecked_cast.rule(indexed),
    unicode_owner.rule(indexed),
    unique_integer_owner.rule(indexed),
    extension_external.rule(indexed),
    extension_isolation.rule(indexed),
    extension_spawn.rule(indexed),
    core_extension_import.rule(indexed),
    core_layers.rule(indexed),
    process_registration.rule(indexed),
    package_external.rule(indexed),
    package_layers.rule(indexed),
    banned_stdlib.rule(indexed),
    extension_raw_store.rule(indexed),
    table_ownership.rule(indexed),
    table_ownership.runtime_sql_rule(indexed),
    extension_capability.rule(indexed),
    nolint_reason.rule(),
    sqlite_close.rule(indexed),
    resolve_within.rule(indexed),
    http_json_object.rule(indexed),
    http_manual_decoder.rule(indexed),
    http_options.rule(indexed),
    refusal_owner.rule(indexed),
  ]
}

fn complexity_rules(
  cfg: config.Config,
  rules: List(rule.Rule),
) -> List(rule.Rule) {
  let rules = case
    config.resolve_severity(cfg, complexity.module_rule_name, fn() {
      Error(Nil)
    })
  {
    Error(Nil) -> rules
    Ok(severity) -> [complexity.module_rule(severity), ..rules]
  }
  case
    config.resolve_severity(cfg, complexity.function_rule_name, fn() {
      Error(Nil)
    })
  {
    Error(Nil) -> rules
    Ok(severity) -> [complexity.function_rule(severity), ..rules]
  }
}

fn scoped_for_run(
  root: String,
  unused_exports_severity: Option(rule.Severity),
  body: fn(index.Index) -> a,
) -> a {
  case unused_exports_severity {
    Some(_) -> index.scoped(root, body)
    None -> index.scoped_for_allowlists(root, body)
  }
}

fn load_config(path: String) -> config.Config {
  case simplifile.read(path) {
    Error(_) -> config.default()
    Ok(text) ->
      case config.parse(text) {
        Error(_) -> config.default()
        Ok(cfg) -> cfg
      }
  }
}

fn configured_unused_exports_severity(
  cfg: config.Config,
) -> Option(rule.Severity) {
  case dict.get(cfg.rules, "albedo_unused_exports") {
    Ok(Some(config.SeverityError)) -> Some(rule.Error)
    Ok(Some(config.SeverityWarning)) -> Some(rule.Warning)
    _ -> None
  }
}

fn target_file_set(
  project_prefix: String,
  cli_paths: List(String),
  cfg: config.Config,
) -> Set(String) {
  let effective_paths = case cli_paths {
    [] ->
      case cfg.include {
        [] -> [project_prefix <> "src/"]
        dirs -> list.map(dirs, fn(dir) { project_prefix <> dir })
      }
    _ ->
      list.map(cli_paths, fn(path) {
        case string.starts_with(path, "/") || project_prefix == "" {
          True -> path
          False -> project_prefix <> path
        }
      })
  }
  discover_gleam_files(effective_paths)
  |> list.map(source.strip_prefix(_, project_prefix))
  |> list.filter(fn(file) { !ignore.is_file_excluded(file, cfg.exclude) })
  |> set.from_list
}

fn discover_gleam_files(paths: List(String)) -> List(String) {
  list.flat_map(paths, fn(path) {
    case simplifile.is_directory(path) {
      Ok(True) ->
        case simplifile.get_files(path) {
          Ok(files) -> list.filter(files, string.ends_with(_, ".gleam"))
          Error(_) -> []
        }
      _ ->
        case string.ends_with(path, ".gleam") {
          True -> [path]
          False -> []
        }
    }
  })
}

fn check_sql_sources(indexed: index.Index) -> Nil {
  case table_ownership.sql_source_errors(indexed) {
    [] -> Nil
    findings -> {
      list.each(findings, fn(finding) {
        let #(path, error) = finding
        io.println_error(
          path <> ": albedo_table_ownership: " <> rule.error_message(error),
        )
      })
      halt(1)
    }
  }
}

fn check_allowlists_main(root: String) -> Nil {
  use index <- index.scoped_for_allowlists(root)
  case index.discovery_errors(index) {
    [] -> Nil
    errors -> {
      list.each(errors, fn(entry) {
        let #(path, reason) = entry
        io.println_error(
          path
          <> ": could not inspect workspace while checking allowlists ("
          <> simplifile.describe_error(reason)
          <> ").",
        )
      })
      halt(1)
    }
  }
  let messages =
    list.flatten([
      process_registration.stale_entries(root, registrations.entries())
        |> list.map(process_registration.describe_stale),
      dynamic_atom.stale_edges(index, dynamic_atom.edges)
        |> list.map(dynamic_atom.describe_stale),
      file_owner.stale_edges(index, file_owner.edges)
        |> list.map(file_owner.describe_stale),
      http_json_object.stale_edges(index, http_json_object.edges)
        |> list.map(http_json_object.describe_stale),
      http_manual_decoder.stale_edges(index, http_manual_decoder.edges)
        |> list.map(http_manual_decoder.describe_stale),
      logging_owner.stale_edges(index, logging_owner.edges)
        |> list.map(logging_owner.describe_stale),
      os_owner.stale_edges(index, os_owner.edges)
        |> list.map(os_owner.describe_stale),
      process_kill.stale_edges(index, process_kill.edges)
        |> list.map(process_kill.describe_stale),
      process_local_owner.stale_edges(index, process_local_owner.edges)
        |> list.map(process_local_owner.describe_stale),
      unique_integer_owner.stale_edges(index, unique_integer_owner.edges)
        |> list.map(unique_integer_owner.describe_stale),
      unchecked_cast.stale_entries(index, unchecked_cast.reviewed)
        |> list.map(unchecked_cast.describe_stale),
      core_layers.stale_edges(root, core_layers.edges)
        |> list.map(core_layers.describe_stale),
    ])
  case messages {
    [] -> Nil
    _ -> {
      list.each(messages, io.println_error)
      halt(1)
    }
  }
}

fn erlang_registrations_main(root: String) -> Nil {
  case erlang_registrations.check(root, registrations.entries()) {
    [] -> Nil
    findings -> {
      list.each(findings, fn(finding) {
        io.println_error(erlang_registrations.describe(finding))
      })
      halt(1)
    }
  }
}

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil

/// Resolves `--project <dir>` from CLI arguments, matching glinter's
/// last-flag-wins semantics.
pub fn project_root(arguments: List(String)) -> String {
  let #(project_dir, _) = parse_cli_args(arguments)
  option.unwrap(project_dir, ".")
}

fn parse_cli_args(arguments: List(String)) -> #(Option(String), List(String)) {
  let #(project_dir, reversed_paths) = parse_cli_args_loop(arguments, None, [])
  #(project_dir, list.reverse(reversed_paths))
}

fn parse_cli_args_loop(
  arguments: List(String),
  project_dir: Option(String),
  paths: List(String),
) -> #(Option(String), List(String)) {
  case arguments {
    [] -> #(project_dir, paths)
    ["--project", directory, ..rest] ->
      parse_cli_args_loop(rest, Some(directory), paths)
    ["--format", _, ..rest] -> parse_cli_args_loop(rest, project_dir, paths)
    ["--stats", ..rest]
    | ["--erlang-registrations", ..rest]
    | ["--check-allowlists", ..rest] ->
      parse_cli_args_loop(rest, project_dir, paths)
    [path, ..rest] -> parse_cli_args_loop(rest, project_dir, [path, ..paths])
  }
}
