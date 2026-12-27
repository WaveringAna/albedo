//// A home saved while Albedo had the `antigravity` extension: a profile
//// that names it, a session on that profile, its sign-in, its place in the
//// enabled extensions, and its table. Albedo no longer has the extension
//// and must change none of that. It catches a daemon that fails to start
//// on such a home, a profile list that fails as a whole, a session that
//// cannot load, a turn that fails without saying what to do, and saved
//// data that is rewritten or dropped. The production extensions read the
//// process-wide home, so it runs in a VM of its own.

import albedo/lifecycle/host_install
import albedo/platform/host/host_memory
import albedo/platform/settings/settings
import albedo/records/history/conversation
import albedo/runtime
import albedo/session
import albedo/session/actor/coordinator
import albedo/session/session_fixture
import albedo/support/fresh_vm
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/support/turn_harness.{type Harness, Harness} as h
import albedo_env
import albedo_file
import albedo_model as types
import albedo_property
import albedo_property/poll
import albedo_protect
import albedo_sdk/profiles
import albedo_sdk/session_info
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import sqlight

const config =
  "{\"active\":\"work\",\"providers\":{
  \"gem\":{\"extension\":\"antigravity\",\"model\":\"gemini-3.5-pro-high\",
    \"protocol\":\"chat_completions\",\"accountId\":\"g1\"},
  \"work\":{\"extension\":\"openai\",\"model\":\"gpt\",\"protocol\":\"responses\",
    \"baseUrl\":\"http://127.0.0.1:1/v1\"}
}}"

const creds =
  "{\"accounts\":{\"google-antigravity\":[{\"type\":\"oauth\",\"_albedo_account_id\":\"g1\",\"access\":\"a1\",\"refresh\":\"r1\",\"expires\":9999999999999,\"projectId\":\"p1\",\"email\":\"one@example.com\"}]}}"

const extensions = "{\"enabled\":{\"antigravity\":true,\"warm\":false}}"

pub fn a_home_that_used_the_removed_extension_still_works_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  let home = scratch.directory("albedo-removed-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  let _ = scratch.write(home, "config.json", config)
  let _ = scratch.write(home, "creds.json", creds)
  let _ = scratch.write(home, "extensions.json", extensions)
  fresh_vm.run(
    "'albedo@assembly@composition@extensions@removed_extension_test':isolated()",
    [
      #("ALBEDO_HOME", home),
      #("HOME", home),
    ],
  )
}

fn begin(
  host: runtime.Runtime,
  home: String,
  workspace: String,
  id: String,
  profile: String,
  model: String,
) -> Harness {
  let info =
    session_info.Info(
      id,
      "saved before the removal",
      workspace,
      profile,
      model,
      types.ChatCompletions,
      session_info.Idle,
      None,
      None,
      None,
      False,
      None,
      None,
      None,
    )
  let assert Ok(_) = conversation.create(runtime.ledger(host), info)
  let assert Ok(worker) = coordinator.start(host, info, home)
  Harness(host, home, workspace, id, process.new_subject(), worker)
}

/// What holds the session's waiting inputs back, once something does. It
/// prints as it waits, since the VM that started this one gives up on a
/// silent one.
fn blocked(harness: Harness, remaining_ms: Int) -> String {
  let reason =
    poll.until(5000, 100, fn() {
      h.session_summary(harness).status.blocking_reason
      |> option.to_result(Nil)
    })
  case reason {
    Ok(reason) -> reason
    Error(Nil) if remaining_ms <= 5000 ->
      panic as "the session never said why its input waits"
    Error(Nil) -> {
      io.println("waiting")
      blocked(harness, remaining_ms - 5000)
    }
  }
}

/// Runs in the VM `a_home_that_used_the_removed_extension_still_works_test_`
/// starts, whose home holds the documents above.
pub fn isolated() -> Nil {
  host_install.install()
  let home = albedo_env.get("ALBEDO_HOME")
  let workspace = scratch.directory("albedo-removed-workspace-")
  host_memory.set_kernel_budget(256 * 1024)
  let assert Ok(Nil) = albedo_file.ensure_directory(home <> "/kernels")
  // The table the extension kept, with a row for a session.
  let database = home <> "/albedo.db"
  let assert Ok(Nil) =
    sqlight.with_connection(database, fn(db) {
      sqlight.exec(
        "CREATE TABLE antigravity_request_state(session TEXT PRIMARY KEY,trajectory TEXT NOT NULL,next_request INTEGER NOT NULL);
         INSERT INTO antigravity_request_state VALUES('old','t-1',7);",
        db,
      )
    })

  // The daemon's own extensions start on that home, without the removed one.
  let assert Ok(host) = runtime.start(database)
  session_fixture.initialise(host)
  let ledger = runtime.ledger(host)
  let installed = list.map(runtime.installed(host), fn(item) { item.name })
  assert !list.contains(installed, "antigravity")
  assert list.contains(installed, "acp")
  io.println("started")

  // Every saved profile is read and listed, the old one as it was saved.
  let assert Ok(gem) = profiles.named(home, "gem")
  assert gem.extension == "antigravity"
  let assert Ok(_) = profiles.named(home, "work")
  let assert Ok(settings.GroupSnapshot(shown, _)) =
    settings.observe_group(home, "providers", [], None, fn(_) { True })
  let assert Ok(listed) =
    json.parse(
      shown,
      decode.at(["profiles"], decode.dict(decode.string, decode.dynamic)),
    )
  assert list.sort(dict.keys(listed), string.compare) == ["gem", "work"]
  io.println("listed")

  // Another profile reaches its own provider and resolves its custom endpoint.
  let assert Ok(work) =
    runtime.upstream(
      host,
      "",
      home,
      "work",
      "openai",
      "gpt",
      types.Responses,
      None,
      None,
      False,
      None,
    )
  assert work.endpoint == "http://127.0.0.1:1/v1"
  // The old profile says what it names, that it is gone, and what to add.
  let assert Error(refused) =
    runtime.upstream(
      host,
      "",
      home,
      "gem",
      "antigravity",
      "gemini-3.5-pro-high",
      types.ChatCompletions,
      None,
      None,
      False,
      None,
    )
  let told = runtime.upstream_error_text(refused)
  assert string.contains(told, "profile gem")
  assert string.contains(told, "no longer has")
  assert string.contains(told, "`acp`")

  // A session on the old profile loads, and a message to it waits with that
  // notice instead of failing a turn or the session.
  let old = begin(host, home, workspace, "old", "gem", "gemini-3.5-pro-high")
  let _ = h.say(old, "hello")
  assert blocked(old, 60_000) == told
  assert list.map(h.transcript(old), fn(entry) { entry.input }) == []
  io.println("told")

  // Nothing saved for the extension was touched.
  session.close(old.session)
  assert store_fixture.read(
      ledger,
      "SELECT session, next_request FROM antigravity_request_state",
      [],
      {
        use session <- decode.field(0, decode.string)
        use next <- decode.field(1, decode.int)
        decode.success(#(session, next))
      },
    )
    == Ok([#("old", 7)])
  runtime.stop(host)
  assert albedo_file.read(home <> "/config.json") == Ok(<<config:utf8>>)
  assert albedo_file.read(home <> "/creds.json") == Ok(<<creds:utf8>>)
  assert albedo_file.read(home <> "/extensions.json") == Ok(<<extensions:utf8>>)
  scratch.cleanup(workspace)
}
