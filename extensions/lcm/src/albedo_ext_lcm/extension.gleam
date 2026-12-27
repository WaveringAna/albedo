//// Installation, settings and migration for coding-lcm.

import albedo_lcm as core
import albedo_lcm/graph
import albedo_sdk/compaction
import albedo_sdk/extension as harness_extension
import albedo_sdk/migration
import albedo_sdk/settings
import gleam/list
import gleam/result

pub fn configured_extension(
  config: core.Config,
) -> harness_extension.Extension {
  bundle(fn() { core.validate(config) }, [])
}

pub fn extension() -> harness_extension.Extension {
  bundle(fn() { settings.load_section(core.config_section()) }, [
    harness_extension.SettingsPlugin(
      settings.declaration(core.config_section()),
    ),
  ])
}

fn bundle(
  resolve: fn() -> Result(core.Config, String),
  declarations: List(harness_extension.Plugin),
) -> harness_extension.Extension {
  harness_extension.Extension(
    core.name,
    "Source-backed hierarchical summaries for coding work, with bounded history retrieval",
    ["lcm-memory"],
    list.append(declarations, [
      harness_extension.CompactionPlugin(compaction.Strategy(
        core.name,
        fn(context, history) {
          use config <- result.try(resolve())
          core.project(config, context, history)
        },
        fn(context, history) {
          use config <- result.try(resolve())
          core.compact(config, context, history)
        },
        True,
        core.horizon,
      )),
      // The graph's owner is lcm-memory, which this extension requires.
      harness_extension.FeaturePlugin(graph.owner()),
      // A build that still calls the extension `lcm` finds sessions and
      // settings naming one it does not have.
      harness_extension.MigrationPlugin(harness_extension.DataMigration(
        "coding_lcm_name",
        migration.Breaking,
        rename_former,
      )),
    ]),
    harness_extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// Sessions, the global default, and the settings section that still name
/// `lcm` take the new name. Idempotent: once renamed, nothing matches.
fn rename_former(
  context: harness_extension.DataMigrationContext,
) -> Result(Int, String) {
  let home = context.home
  use _ <- result.try(settings.rename_key(
    home,
    settings.Root,
    core.former_name,
    core.name,
  ))
  use _ <- result.try(settings.rename_key(
    home,
    settings.NamedSection("enabled"),
    core.former_name,
    core.name,
  ))
  context.rename_migrated_choices()
}
