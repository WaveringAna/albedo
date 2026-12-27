import albedo/assembly/composition/selection
import albedo/records/storage/inbox
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/kernel
import albedo_sdk/peers
import albedo_sdk/platform
import albedo_sdk/store
import gleam/list
import gleam/option.{Some}

fn startup_context(
  ledger: store.Store,
  installed: List(extension.Extension),
) -> #(extension.Startup, fn() -> Nil) {
  let assert Ok(#(registry, stop_peers)) =
    peers.start(list.map(installed, fn(item) { item.name }))
  #(
    extension.Startup(
      inbox.extension_inbox(),
      fn(_, _, _) { Nil },
      selection.capability(installed, []),
      registry,
      extension.unscoped(ledger),
      kernel.Events(post: fn(_, _, _) { Ok(Nil) }),
      editor_mcp.no_servers(),
    ),
    stop_peers,
  )
}

fn plain(name: String, plugins: List(extension.Plugin)) -> extension.Extension {
  extension.Extension(
    name:,
    description: name,
    requires: [],
    plugins:,
    initialise: extension.no_initialise,
    tables: [],
    uses: [],
  )
}

pub fn install_for_platform_omits_unsupported_without_quarantine_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let shared = plain("shared", [])
  let mac_only = plain("mac-only", [extension.PlatformPlugin([platform.MacOS])])
  let declared = [shared, mac_only]

  let #(startup_linux, stop_linux) = startup_context(ledger, declared)
  let assert Ok(#(on_linux, quarantined_linux)) =
    extension.install_for_platform(
      declared,
      [],
      [],
      startup_linux,
      Some(platform.Linux),
    )
  stop_linux()
  assert list.map(on_linux, fn(item) { item.name }) == ["shared"]
  assert quarantined_linux == []

  let #(startup_mac, stop_mac) = startup_context(ledger, declared)
  let assert Ok(#(on_mac, quarantined_mac)) =
    extension.install_for_platform(
      declared,
      [],
      [],
      startup_mac,
      Some(platform.MacOS),
    )
  stop_mac()
  assert list.map(on_mac, fn(item) { item.name }) == ["shared", "mac-only"]
  assert quarantined_mac == []

  let dependent =
    extension.Extension(..plain("needs-mac", []), requires: ["mac-only"])
  let with_dep = [mac_only, dependent]
  let #(startup_dep, stop_dep) = startup_context(ledger, with_dep)
  let assert Ok(#(kept_linux, rejected_linux)) =
    extension.install_for_platform(
      with_dep,
      [],
      [],
      startup_dep,
      Some(platform.Linux),
    )
  stop_dep()
  assert kept_linux == []
  assert list.map(rejected_linux, fn(item) { item.name }) == ["needs-mac"]
}
