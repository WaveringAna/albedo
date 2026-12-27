//// Parses fixture modules and checks the real checkout against
//// `albedo_core_layers`: tier ordering inside `apps/albedo/src/albedo`,
//// zero-exception adapter/server/entrypoint boundaries, audited upward edges,
//// twin-file safety, and stale-edge detection.

import albedo_lint/index
import albedo_lint/rules/architecture/core_layers
import argv
import glance
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import glinter/rule
import simplifile

pub fn main() -> Nil {
  let assert [root] = argv.load().arguments
  run(root)
}

/// Check the rule against a private fixture directory and the real checkout.
pub fn run(root: String) -> Nil {
  let assert Ok(_) = simplifile.create_directory_all(root)

  let assert [] = core_layers.edges
  check_tiers(root, tiers, [])

  // Zero-exception HTTP boundary: only `albedo/http/*` and `albedo/lifecycle/*`
  // may import `albedo/http/*`. Even an explicit edge entry cannot excuse it.
  check(
    root,
    "apps/albedo/src/albedo/session/leak.gleam",
    "import albedo/http/http_api\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/assembly/composition/leak.gleam",
    "import albedo/http/http_wire\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/observation/leak.gleam",
    "import albedo/http/http_transcript\n",
    1,
  )
  check_with(
    root,
    [#("albedo/session/leak", "albedo/http/http_api", "forbidden")],
    "apps/albedo/src/albedo/session/leak.gleam",
    "import albedo/http/http_api\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/http/route_a.gleam",
    "import albedo/http/http_api\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/lifecycle/server.gleam",
    "import albedo/http/http_api\n",
    0,
  )

  check(
    root,
    "apps/albedo/src/albedo.gleam",
    "import albedo/http/http_api\n",
    1,
  )

  // Zero-exception server boundary: only `albedo/lifecycle/*` and root `albedo`
  // may import `albedo/lifecycle/server`, even if listed in `edges`.
  check(
    root,
    "apps/albedo/src/albedo/records/storage/leak.gleam",
    "import albedo/lifecycle/server\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/http/leak.gleam",
    "import albedo/lifecycle/server\n",
    1,
  )
  check_with(
    root,
    [#("albedo/records/storage/leak", "albedo/lifecycle/server", "forbidden")],
    "apps/albedo/src/albedo/records/storage/leak.gleam",
    "import albedo/lifecycle/server\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/lifecycle/boot_helper.gleam",
    "import albedo/lifecycle/server\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo.gleam",
    imports(["lifecycle/server", "records/storage/storage_cli"]),
    0,
  )
  // A nested `albedo/albedo/*` module is NOT the root `albedo` module: it does
  // not get tier 18 or the `albedo/lifecycle/server` exemption.
  check(
    root,
    "apps/albedo/src/albedo/albedo/probe.gleam",
    "import albedo/lifecycle/server\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/albedo/probe.gleam",
    "import albedo/platform/refusal\n",
    1,
  )

  // Zero-exception root entrypoint boundary: nothing may import `albedo`.
  check(
    root,
    "apps/albedo/src/albedo/lifecycle/caller.gleam",
    "import albedo\n",
    1,
  )
  check_with(
    root,
    [#("albedo/lifecycle/caller", "albedo", "forbidden")],
    "apps/albedo/src/albedo/lifecycle/caller.gleam",
    "import albedo\n",
    1,
  )

  // Leaf tiers (0 and 1): no upward or cross-subsystem same-tier imports.
  check(
    root,
    "apps/albedo/src/albedo/generated/sql/sample_sql.gleam",
    "import albedo/platform/refusal\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/platform/accounts/sample.gleam",
    "import albedo/generated/sql/accounts/quota_sql\n",
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/platform/accounts/sample.gleam",
    "import albedo/platform/network/trust\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/platform/network/sample.gleam",
    "import albedo/platform/refusal\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/platform/refusal.gleam",
    "import albedo/records/storage/operations\n",
    1,
  )

  // Storage cannot import usage, and kernel cannot import commands.
  check(
    root,
    "apps/albedo/src/albedo/records/storage/sample.gleam",
    imports([
      "generated/sql/storage/mail_sql",
      "platform/refusal",
      "platform/host/disk",
      "records/usage/usage",
    ]),
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/records/storage/sample.gleam",
    "import albedo/session/registry\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/kernel/sample.gleam",
    imports([
      "platform/network/trust",
      "workspace/ssh",
      "records/commands/shell_commands",
    ]),
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/kernel/sample.gleam",
    "import albedo/runtime/state\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/session/sample.gleam",
    imports([
      "records/storage/mail",
      "records/history/projection",
      "runtime/catalog",
      "platform/network/webhook_intake",
    ]),
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/session/sample.gleam",
    "import albedo/lifecycle/standby\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/http/sample.gleam",
    imports(["session/registry", "records/history/projection"]),
    0,
  )
  check(
    root,
    "apps/albedo/src/albedo/http/sample.gleam",
    "import albedo/lifecycle/boot_code\n",
    1,
  )

  // An exception applies to the exact pair, not either endpoint alone.
  let family_edge = #(
    "albedo/platform/settings/core_settings",
    "albedo/records/storage/sessions/family",
    "fixture",
  )
  let settings_path =
    "apps/albedo/src/albedo/platform/settings/core_settings.gleam"
  let family_import = "import albedo/records/storage/sessions/family\n"
  check(root, settings_path, family_import, 1)
  check_with(root, [family_edge], settings_path, family_import, 0)
  check_with(
    root,
    [family_edge],
    settings_path,
    "import albedo/session/registry\n",
    1,
  )

  // Unclassified core subsystems are flagged when participating in albedo/* imports.
  check(
    root,
    "apps/albedo/src/albedo/mystery/sample.gleam",
    "import albedo/platform/refusal\n",
    1,
  )
  check(
    root,
    "apps/albedo/src/albedo/records/mystery/sample.gleam",
    "import albedo/records/mystery/helper\n",
    1,
  )
  check_with(
    root,
    [#("albedo/runtime", "albedo/storage/mail", "legacy")],
    "apps/albedo/src/albedo/runtime.gleam",
    imports(["storage/mail", "platform/storage/mail", "records"]),
    3,
  )
  check(
    root,
    "apps/albedo/src/albedo/settings/core_settings.gleam",
    "import albedo/generated/sql/storage/mail_sql\n",
    1,
  )
  // Modules with no `albedo/*` imports (such as standalone fixtures) are unaffected.
  check(
    root,
    "apps/albedo/src/albedo/mystery/standalone.gleam",
    "import gleam/list\n",
    0,
  )

  // Tests and non-core packages are outside `albedo_core_layers`.
  check(
    root,
    "apps/albedo/test/albedo/records/storage/sample_test.gleam",
    "import albedo/http/http_api\nimport albedo/lifecycle/server\n",
    0,
  )
  check(
    root,
    "packages/albedo_sdk/src/albedo_sdk/sample.gleam",
    "import gleam/list\n",
    0,
  )

  // Twin-file safety: an exempt test or allow-listed module with identical
  // source never hides a violation in another core module.
  check_pair(
    root,
    core_layers.edges,
    "apps/albedo/test/albedo/records/storage/twin_test.gleam",
    "apps/albedo/src/albedo/records/storage/twin.gleam",
    "import albedo/http/http_api\n",
    1,
  )
  check_pair(
    root,
    [family_edge],
    settings_path,
    "apps/albedo/src/albedo/platform/settings/other.gleam",
    family_import,
    1,
  )

  // Stale-edge detection distinguishes stale, missing, unneeded, forbidden,
  // unreadable, and parse-error cases.
  let stale_root = root <> "/stale"
  let _ = write_fixture(stale_root, settings_path, family_import)
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/records/storage/broken.gleam",
      "pub fn (\n",
    )
  let _ =
    write_fixture(
      stale_root,
      "apps/albedo/src/albedo/records/storage/mystery_user.gleam",
      "import albedo/mystery/target\n",
    )
  let unreadable_dir =
    stale_root <> "/apps/albedo/src/albedo/records/storage/unreadable.gleam"
  let assert Ok(_) = simplifile.create_directory_all(unreadable_dir)

  let problems =
    core_layers.stale_edges(stale_root, [
      family_edge,
      #(
        "albedo/platform/settings/core_settings",
        "albedo/agent/model_loop/repetition",
        "stale",
      ),
      #("albedo/records/storage/absent", "albedo/session/registry", "missing"),
      #("albedo/session/sample", "albedo/records/storage/mail", "unneeded"),
      #("albedo/session/sample", "albedo/http/http_api", "forbidden http"),
      #(
        "albedo/records/storage/sample",
        "albedo/lifecycle/server",
        "forbidden server",
      ),
      #(
        "albedo/records/storage/mystery_user",
        "albedo/mystery/target",
        "unclassified",
      ),
      #(
        "albedo/records/storage/broken",
        "albedo/session/registry",
        "parse error",
      ),
      #(
        "albedo/records/storage/unreadable",
        "albedo/session/registry",
        "unreadable",
      ),
    ])

  let assert True =
    list.contains(
      problems,
      core_layers.ParseError(
        "apps/albedo/src/albedo/records/storage/broken.gleam",
      ),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.UnreadableFile(
        "apps/albedo/src/albedo/records/storage/unreadable.gleam",
        simplifile.Eisdir,
      ),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.StaleEdge(
        "albedo/platform/settings/core_settings",
        "albedo/agent/model_loop/repetition",
      ),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.MissingModule(
        "albedo/records/storage/absent",
        "albedo/session/registry",
      ),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.UnneededEdge(
        "albedo/session/sample",
        "albedo/records/storage/mail",
      ),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.ForbiddenEdge("albedo/session/sample", "albedo/http/http_api"),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.ForbiddenEdge(
        "albedo/records/storage/sample",
        "albedo/lifecycle/server",
      ),
    )
  let assert True =
    list.contains(
      problems,
      core_layers.UnclassifiedEdge(
        "albedo/records/storage/mystery_user",
        "albedo/mystery/target",
        "mystery",
      ),
    )
  let assert True = list.length(problems) == 8

  // Parse errors and unreadable files must not tell contributors to delete the entry.
  let assert True =
    !string.contains(
      core_layers.describe_stale(core_layers.ParseError(
        "apps/albedo/src/albedo/records/storage/broken.gleam",
      )),
      "Delete it",
    )
  let assert True =
    !string.contains(
      core_layers.describe_stale(core_layers.UnreadableFile(
        "apps/albedo/src/albedo/records/storage/unreadable.gleam",
        simplifile.Eisdir,
      )),
      "Delete it",
    )
  let assert True =
    string.contains(
      core_layers.describe_stale(core_layers.StaleEdge(
        "albedo/platform/settings/core_settings",
        "albedo/agent/model_loop/repetition",
      )),
      "core_layers.gleam",
    )
  let assert True =
    string.contains(
      core_layers.describe_stale(core_layers.MissingModule(
        "albedo/records/storage/absent",
        "albedo/session/registry",
      )),
      "does not exist",
    )

  let assert [] = core_layers.stale_edges("../../", core_layers.edges)
  Nil
}

// Exercise the full order in both directions, including imports between
// a subsystem's nested modules and its top-level module.
const tiers = [
  ["generated", "telemetry"],
  [
    "platform/accounts",
    "platform/bus",
    "platform/network",
    "platform/refusal",
    "platform/settings",
  ],
  ["platform/host"],
  ["workspace"],
  ["kernel"],
  ["records/storage"],
  [
    "records/attachments",
    "records/commands",
    "records/turn",
    "records/transfer",
    "records/usage",
  ],
  ["records/history", "records/side_question"],
  ["assembly/acp"],
  ["assembly/composition"],
  ["runtime"],
  ["observation"],
  ["agent/context"],
  ["agent/model_loop"],
  ["agent/acp_client"],
  ["session"],
  ["http"],
  ["lifecycle"],
]

fn check_tiers(
  root: String,
  remaining: List(List(String)),
  lower: List(String),
) -> Nil {
  case remaining {
    [] -> Nil
    [tier, ..higher] -> {
      let above = list.flatten(higher)
      list.each(tier, fn(subsystem) {
        let path = "apps/albedo/src/albedo/" <> subsystem <> "/probe.gleam"
        let peers = list.filter(tier, fn(other) { other != subsystem })
        let denied = list.append(peers, above)
        check(root, path, imports([subsystem, ..lower]), 0)
        check(
          root,
          path,
          imports(denied) <> "import albedo\n",
          list.length(denied) + 1,
        )
      })
      check_tiers(root, higher, list.append(tier, lower))
    }
  }
}

fn imports(subsystems: List(String)) -> String {
  subsystems
  |> list.map(fn(subsystem) { "import albedo/" <> subsystem <> "\n" })
  |> string.concat
}

fn check(root: String, path: String, source: String, count: Int) -> Nil {
  check_with(root, core_layers.edges, path, source, count)
}

fn check_with(
  root: String,
  edge_list: List(#(String, String, String)),
  path: String,
  source: String,
  count: Int,
) -> Nil {
  let file = write_fixture(root, path, source)
  use indexed <- index.scoped(root)
  let assert Ok(module) = glance.module(source)
  let errors =
    rule.run_on_module(
      core_layers.rule_with(indexed, edge_list),
      module,
      source,
    )
  let assert Ok(_) = simplifile.delete(file)
  assert_count(path, errors, count)
}

fn check_pair(
  root: String,
  edge_list: List(#(String, String, String)),
  exempt_path: String,
  checked_path: String,
  source: String,
  count: Int,
) -> Nil {
  let exempt_file = write_fixture(root, exempt_path, source)
  check_with(root, edge_list, checked_path, source, count)
  let assert Ok(_) = simplifile.delete(exempt_file)
  Nil
}

fn write_fixture(root: String, path: String, source: String) -> String {
  case string.split(path, "/") {
    [workspace, package, ..]
      if workspace == "apps"
      || workspace == "packages"
      || workspace == "extensions"
    -> {
      let package_dir = root <> "/" <> workspace <> "/" <> package
      let assert Ok(_) = simplifile.create_directory_all(package_dir)
      let assert Ok(_) =
        simplifile.write(
          package_dir <> "/gleam.toml",
          "name = \"" <> package <> "\"\n",
        )
      Nil
    }
    _ -> Nil
  }
  let file = root <> "/" <> path
  let assert [_, ..parents] = list.reverse(string.split(file, "/"))
  let assert Ok(_) =
    simplifile.create_directory_all(list.reverse(parents) |> string.join("/"))
  let assert Ok(_) = simplifile.write(file, source)
  file
}

fn assert_count(path: String, errors: List(rule.RuleError), count: Int) -> Nil {
  case list.length(errors) == count {
    True -> Nil
    False -> {
      io.println_error(
        path
        <> ": expected "
        <> int.to_string(count)
        <> ", found "
        <> string.inspect(list.map(errors, rule.error_message)),
      )
      panic as "unexpected finding count"
    }
  }
}
