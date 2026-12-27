//// A home records a breaking migration by name alone, and a daemon refuses a
//// name it does not know.

import albedo/assembly/composition/extensions
import albedo/assembly/composition/selection
import albedo/records/storage/inbox
import albedo/records/storage/migrations
import albedo/runtime/services/core_store
import albedo/session/registry
import albedo/support/scratch
import albedo/support/store_fixture
import albedo_ext_discord/extension as discord
import albedo_ext_webhooks/extension as webhooks
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/kernel as sdk_kernel
import albedo_sdk/migration
import albedo_sdk/peers
import albedo_sdk/store
import albedo_sqlite
import gleam/list
import gleeunit/should
import sqlight

/// Two migrations sharing a name, or a retired name declared again, would let
/// a build that ran only one of them open a home the other rewrote.
pub fn every_migration_name_is_declared_once_test() -> Nil {
  let names =
    registry.known_migrations(
      extensions.declared().extensions,
      migrations.retired,
    )
  list.unique(names) |> should.equal(names)
}

/// A build that dropped a migration, or the whole extension that declared
/// it, still opens a home that recorded it, through the retired list.
pub fn a_retired_name_is_known_test() -> Nil {
  let path = scratch.database()
  let assert Ok(db) = sqlight.open(path)
  let assert Ok(_) = migration.record(db, "removed_extension_rewrite")
  let assert Ok(_) = albedo_sqlite.close(db)
  migration.unknown(path, registry.known_migrations([], []))
  |> should.equal(Ok(["removed_extension_rewrite"]))
  migration.unknown(
    path,
    registry.known_migrations([], ["removed_extension_rewrite"]),
  )
  |> should.equal(Ok([]))
  scratch.remove_database(path)
}

/// Regression: the columns that mark a credential as a staged-secret
/// reference were additive, so a build from before them opened a home this
/// build upgraded. It then read each reference as the credential itself and
/// accepted archives whose credential column anyone could read. A home whose
/// webhooks and Discord tables this build created is refused by a build that
/// lacks those migrations.
pub fn a_build_without_credential_references_refuses_the_home_test() -> Nil {
  let path = scratch.database()
  let assert Ok(ledger) = store_fixture.start(path, core_store.tables())
  // Only their tables and migrations: startup would start workers.
  let installed =
    list.map([webhooks.extension(), discord.extension()], fn(owner) {
      extension.Extension(
        ..owner,
        plugins: list.filter(owner.plugins, fn(plugin) {
          case plugin {
            extension.MigrationPlugin(_) -> True
            _ -> False
          }
        }),
      )
    })
  let assert Ok(#(_, [])) =
    extension.install(
      installed,
      [],
      [],
      extension.Startup(
        inbox.extension_inbox(),
        fn(_, _, _) { Nil },
        selection.capability([], []),
        peers.empty(),
        extension.unscoped(ledger),
        sdk_kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
        editor_mcp.no_servers(),
      ),
    )
  assert store.close(ledger) == Ok(Nil)
  let added = ["discord_token_ref", "webhooks_secret_ref"]
  let older =
    registry.known_migrations(extensions.declared().extensions, [])
    |> list.filter(fn(name) { !list.contains(added, name) })
  migration.unknown(path, older) |> should.equal(Ok(added))
  scratch.remove_database(path)
}
