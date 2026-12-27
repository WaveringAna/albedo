//// Profile parity checks across the default and manual glinter profiles.
////
//// Verifies that every rule `albedo_lint` registers is configured in
//// `apps/albedo/gleam.toml`, no profile lists an unknown `albedo_*` rule,
//// and workspace `build/` exclusions stay synchronized across all three
//// profiles without forcing manual profiles to share rule severities.

import albedo_lint
import albedo_lint/index
import argv
import gleam/dict
import gleam/io
import gleam/list
import gleam/set.{type Set}
import gleam/string
import glinter/config
import glinter/ignore
import simplifile

const default_profile = "../../apps/albedo/gleam.toml"

const review_profile = "../../test/manual/glinter-review.toml"

const all_profile = "../../test/manual/glinter-all.toml"

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)
  let default_cfg = load_profile(default_profile)
  let review_cfg = load_profile(review_profile)
  let all_cfg = load_profile(all_profile)

  let registered = {
    use indexed <- index.scoped_for_allowlists(root)
    albedo_lint.registered_rule_names(indexed)
  }
  let registered_set = set.from_list(registered)
  assert_unique_names(registered, registered_set)
  assert_default_configures_all_rules(registered_set, default_cfg)
  assert_known_albedo_rules(registered_set, default_profile, default_cfg)
  assert_known_albedo_rules(registered_set, review_profile, review_cfg)
  assert_known_albedo_rules(registered_set, all_profile, all_cfg)

  assert_workspace_build_exclusions(default_cfg, review_cfg, all_cfg)
}

fn load_profile(path: String) -> config.Config {
  let assert Ok(text) = simplifile.read(path)
  let assert Ok(cfg) = config.parse(text)
  cfg
}

fn assert_unique_names(names: List(String), unique: Set(String)) -> Nil {
  case list.length(names) == set.size(unique) {
    True -> Nil
    False -> {
      io.println_error(
        "duplicate rule names in albedo_lint.registered_rule_names",
      )
      panic as "duplicate registered lint rule names"
    }
  }
}

fn assert_default_configures_all_rules(
  registered: Set(String),
  cfg: config.Config,
) -> Nil {
  let configured = set.from_list(dict.keys(cfg.rules))
  let missing =
    set.difference(registered, configured)
    |> set.to_list
    |> list.sort(string.compare)
  case missing {
    [] -> Nil
    _ -> {
      io.println_error(
        "apps/albedo/gleam.toml is missing registered rules: "
        <> string.join(missing, ", "),
      )
      panic as "missing registered rules in apps/albedo/gleam.toml"
    }
  }
}

fn assert_known_albedo_rules(
  registered: Set(String),
  path: String,
  cfg: config.Config,
) -> Nil {
  let unknown =
    dict.keys(cfg.rules)
    |> list.filter(string.starts_with(_, "albedo_"))
    |> list.filter(fn(name) { !set.contains(registered, name) })
    |> list.sort(string.compare)
  case unknown {
    [] -> Nil
    _ -> {
      io.println_error(
        path <> " lists unknown albedo_* rules: " <> string.join(unknown, ", "),
      )
      panic as "unknown albedo_* rule in lint profile"
    }
  }
}

fn build_exclusions(cfg: config.Config) -> Set(String) {
  cfg.exclude
  |> list.filter(string.ends_with(_, "/build/"))
  |> set.from_list
}

fn assert_workspace_build_exclusions(
  default_cfg: config.Config,
  review_cfg: config.Config,
  all_cfg: config.Config,
) -> Nil {
  let required =
    set.from_list([
      "packages/*/build/",
      "extensions/*/build/",
      "apps/albedo/build/",
    ])
  let default_builds = build_exclusions(default_cfg)
  let review_builds = build_exclusions(review_cfg)
  let all_builds = build_exclusions(all_cfg)

  assert_equal_sets(
    "apps/albedo/gleam.toml workspace build exclusions",
    set.difference(required, default_builds),
    set.new(),
  )
  assert_equal_sets(
    "glinter-review.toml build/ exclusions vs apps/albedo/gleam.toml",
    review_builds,
    default_builds,
  )
  assert_equal_sets(
    "glinter-all.toml build/ exclusions vs apps/albedo/gleam.toml",
    all_builds,
    default_builds,
  )

  let sample_build_files = [
    "packages/demo/build/dev/erlang/demo/mod.gleam",
    "extensions/demo/build/dev/erlang/demo/mod.gleam",
    "apps/albedo/build/dev/erlang/albedo/mod.gleam",
  ]
  list.each(
    [
      #(default_profile, default_cfg),
      #(review_profile, review_cfg),
      #(all_profile, all_cfg),
    ],
    fn(entry) {
      let #(path, cfg) = entry
      list.each(sample_build_files, fn(file) {
        case ignore.is_file_excluded(file, cfg.exclude) {
          True -> Nil
          False -> {
            io.println_error(path <> " failed to exclude build file: " <> file)
            panic as "workspace build file not excluded by lint profile"
          }
        }
      })
    },
  )
}

fn assert_equal_sets(
  label: String,
  actual: Set(String),
  expected: Set(String),
) -> Nil {
  case actual == expected {
    True -> Nil
    False -> {
      io.println_error(
        label
        <> ": expected ["
        <> string.join(set.to_list(expected) |> list.sort(string.compare), ", ")
        <> "], got ["
        <> string.join(set.to_list(actual) |> list.sort(string.compare), ", ")
        <> "]",
      )
      panic as "lint profile exclusion mismatch"
    }
  }
}
