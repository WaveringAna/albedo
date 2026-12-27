//// Installation and lifecycle hooks for the rolling compaction strategy.

import albedo_ext_rolling/generated/sql/migrations/observation_sql
import albedo_ext_rolling/transfer
import albedo_rolling as rolling
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/migration
import albedo_sdk/settings
import gleam/list

fn bundle(
  strategy: compaction.Strategy,
  declarations: List(extension.Plugin),
) -> extension.Extension {
  extension.Extension(
    "rolling",
    "Incremental summary, recent-user recap, and verbatim conversation tail",
    [],
    list.append(declarations, [
      extension.TransferPlugin(transfer.adapter()),
      extension.CompactionPlugin(strategy),
      // Drops a table that only cached each request's observation; a build
      // that still uses it creates it again, empty.
      extension.MigrationPlugin(extension.SchemaMigration(
        "rolling_observation",
        migration.Additive,
        observation_sql.drop_observation_table,
      )),
      extension.CleanPlugin(rolling.forget_session),
      extension.FollowPlugin(follow_history),
    ]),
    extension.storage_initialise(rolling.initialise),
    tables: rolling.tables,
    uses: [],
  )
}

pub fn configured_extension(config: rolling.Config) -> extension.Extension {
  bundle(rolling.strategy(fn() { rolling.validate_config(config) }), [])
}

pub fn extension() -> extension.Extension {
  bundle(rolling.with_settings(), [
    extension.SettingsPlugin(settings.declaration(rolling.config_section())),
  ])
}

fn follow_history(
  context: follow.Context,
  change: follow.Change,
) -> Result(Nil, String) {
  case change {
    follow.Truncated(session, _) -> rolling.truncate(context.db, session)
    follow.Forked(..) | follow.WorktreeRemoved(..) | follow.WorktreeCreated ->
      Ok(Nil)
  }
}
