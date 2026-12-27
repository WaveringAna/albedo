//// What a links note adds for each recipient comes from extension code the
//// host runs (`extension.Daemon.linked_summaries`), and what a session's
//// snapshot holds comes from the group an extension read while the session
//// prepared. The daemon only installs albedo's own registry, whose memory
//// plugin answers at once, so the ways that can go wrong are checked here
//// against fixture extensions: a plugin that hangs must not hold back any
//// recipient or outlive its caller, and a link made while a session
//// prepares must never leave it publishing the group it read before.

import albedo/assembly/composition/extensions
import albedo/runtime
import albedo/runtime/services/linked_summaries
import albedo/session/session_fixture
import albedo_clock
import albedo_ext_links
import albedo_ext_links/ledger as albedo_ext_links_ledger
import albedo_sdk/context_block
import albedo_sdk/extension
import albedo_sdk/links
import albedo_sdk/store
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process
import gleam/list
import gleam/string
import gleeunit/should
import sqlight

fn plugin_only(name: String, plugin: extension.Plugin) -> extension.Extension {
  extension.Extension(
    name,
    "one plugin",
    [],
    [plugin],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn start(installed: List(extension.Extension)) -> runtime.Runtime {
  let assert Ok(host) =
    runtime.start_with_config(
      ":memory:",
      extensions.Config(
        installed,
        list.map(installed, fn(extension) { extension.name }),
      ),
    )
  session_fixture.initialise(host)
  let assert Ok(Nil) =
    albedo_ext_links_ledger.initialise(extension.storage_of(
      albedo_ext_links.extension(),
      runtime.ledger(host),
    ))
  host
}

fn prepared(host: runtime.Runtime, id: String) -> Nil {
  session_fixture.create(host, id, "/tmp")
  let assert Ok(_) = runtime.prepare_session(host, id, "/tmp")
  Nil
}

/// Every recipient hears from the plugins that answer, although another
/// plugin active in each never returns and a third crashes. The call takes
/// one deadline for everyone: eight recipients waited on one after another
/// would take eight.
pub fn a_hung_linked_summary_holds_back_no_recipient_test() -> Nil {
  let host =
    start([
      plugin_only(
        "hangs",
        extension.LinkedSummaryPlugin(fn(_) {
          process.sleep_forever()
          "never"
        }),
      ),
      plugin_only(
        "crashes",
        extension.LinkedSummaryPlugin(fn(_) {
          panic as "linked summary plugin crashed"
        }),
      ),
      plugin_only(
        "answers",
        extension.LinkedSummaryPlugin(fn(joined) {
          "joined " <> string.join(joined, ",")
        }),
      ),
    ])
  let ids = ["s1", "s2", "s3", "s4", "s5", "s6", "s7", "s8"]
  list.each(ids, prepared(host, _))
  let recipients =
    list.map(["unprepared", ..ids], fn(id) {
      extension.LinkedRecipient(id, ["/elsewhere"])
    })
  let started = albedo_clock.monotonic_ms()
  let answered = linked_summaries.answer(host, recipients, 1000)
  let took = albedo_clock.monotonic_ms() - started
  // Waiting on the recipients one after another would take at least eight
  // deadlines; this bound leaves a loaded scheduler several of them.
  { took < 6000 } |> should.be_true
  answered
  |> should.equal(
    dict.from_list([
      #("unprepared", []),
      ..list.map(ids, fn(id) { #(id, ["joined /elsewhere"]) })
    ]),
  )
  runtime.stop(host)
}

/// A plugin that hangs after reporting its helper, and the helper's
/// guardian, the one process the helper is linked to.
fn reporting_hang(
  helpers: process.Subject(#(process.Pid, process.Pid)),
) -> extension.Extension {
  plugin_only(
    "hangs",
    extension.LinkedSummaryPlugin(fn(_) {
      let assert [guardian] = links_of(process.self())
      process.send(helpers, #(process.self(), guardian))
      process.sleep_forever()
      "never"
    }),
  )
}

/// Whether `pid` stops within a bound generous enough for a loaded
/// scheduler; it is checked for liveness, not for how fast it went.
fn stops(pid: process.Pid) -> Bool {
  let gone = process.monitor(pid)
  process.new_selector()
  |> process.select_specific_monitor(gone, fn(_) { Nil })
  |> process.selector_receive(30_000)
  == Ok(Nil)
}

/// A caller that stops while a summary hangs, such as a request handler
/// whose client went away, leaves neither the helper nor its guardian
/// behind, long before the deadline would have.
pub fn a_stopped_caller_leaves_no_helper_or_guardian_test() -> Nil {
  let helpers = process.new_subject()
  let host = start([reporting_hang(helpers)])
  prepared(host, "hung")
  let caller =
    process.spawn_unlinked(fn() {
      linked_summaries.answer(
        host,
        [extension.LinkedRecipient("hung", ["/elsewhere"])],
        600_000,
      )
    })
  let assert Ok(#(helper, guardian)) = process.receive(helpers, 30_000)
  process.kill(caller)
  stops(helper) |> should.be_true
  stops(guardian) |> should.be_true
  runtime.stop(host)
}

/// The collection deadline kills the guardian and so its helpers, and the
/// caller goes on with the answers it has.
pub fn the_deadline_kills_the_guardian_and_its_helpers_test() -> Nil {
  let helpers = process.new_subject()
  let host = start([reporting_hang(helpers)])
  prepared(host, "hung")
  linked_summaries.answer(
    host,
    [extension.LinkedRecipient("hung", ["/elsewhere"])],
    200,
  )
  |> should.equal(dict.from_list([#("hung", [])]))
  let assert Ok(#(helper, guardian)) = process.receive(helpers, 0)
  stops(helper) |> should.be_true
  stops(guardian) |> should.be_true
  runtime.stop(host)
}

/// A plugin whose linked child crashes is taken down with it, which no
/// catch inside the plugin can stop. Only its answer is lost: the caller
/// survives and the other plugin's answer arrives.
pub fn a_crashing_linked_child_costs_only_its_plugin_test() -> Nil {
  let host =
    start([
      plugin_only(
        "spawns",
        extension.LinkedSummaryPlugin(fn(_) {
          process.spawn(fn() { panic as "linked child failed" })
          process.sleep_forever()
          "never"
        }),
      ),
      plugin_only(
        "answers",
        extension.LinkedSummaryPlugin(fn(_) { "answered" }),
      ),
    ])
  prepared(host, "linked")
  // A failed plugin counts as answered, so the call ends long before this
  // deadline unless the failure went unseen.
  linked_summaries.answer(
    host,
    [extension.LinkedRecipient("linked", ["/elsewhere"])],
    600_000,
  )
  |> should.equal(dict.from_list([#("linked", ["answered"])]))
  runtime.stop(host)
}

/// The processes, not ports, linked to `pid`.
fn links_of(pid: process.Pid) -> List(process.Pid) {
  process_info(pid, atom.create("links")).1
  |> list.filter(is_pid)
  |> list.map(coerce)
}

@external(erlang, "erlang", "process_info")
fn process_info(
  pid: process.Pid,
  item: atom.Atom,
) -> #(atom.Atom, List(Dynamic))

@external(erlang, "erlang", "is_pid")
fn is_pid(term: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

/// A memory-like extension reads the link group while the session
/// prepares, another extension holds the preparation open, and the group
/// changes many times in between. No summaries call reaches the runtime, as
/// when observation admission refuses it. The open is still answered once
/// the preparation ends, it never publishes the group read before the
/// links, and the session's next preparation reads the group as it is.
pub fn a_link_during_preparation_never_publishes_the_old_group_test() -> Nil {
  let reads = process.new_subject()
  let entered = process.new_subject()
  let host =
    start([
      extension.Extension(
        "remembers",
        "reads the group as memory does",
        [],
        [
          extension.ManagedPlugin(fn(preparation) {
            let group =
              links.group(
                preparation.storage,
                preparation.origins,
                preparation.workspace,
              )
              |> string.join(",")
            process.send(reads, group)
            Ok(
              extension.Managed(..extension.empty(), context: "group " <> group),
            )
          }),
          extension.LinkedSummaryPlugin(fn(_) { "remembered" }),
        ],
        extension.no_initialise,
        tables: [],
        uses: [],
      ),
      plugin_only(
        "slow",
        extension.ManagedPlugin(fn(_) {
          let go = process.new_subject()
          process.send(entered, go)
          let _ = process.receive(go, 60_000)
          Ok(extension.empty())
        }),
      ),
    ])
  let ledger = runtime.ledger(host)
  let link = fn(sql) {
    let assert Ok(_) =
      store.query(ledger, fn(db) {
        sqlight.exec(sql, db) |> should.be_ok
        Ok(Nil)
      })
    Nil
  }
  session_fixture.create(host, "raced", "/tmp")
  let opened = process.new_subject()
  process.spawn(fn() {
    process.send(opened, runtime.prepare_session(host, "raced", "/tmp"))
  })
  process.receive(reads, 10_000) |> should.equal(Ok("/tmp"))
  let assert Ok(held) = process.receive(entered, 10_000)
  list.each(list.repeat(Nil, 10), fn(_) {
    link(
      "INSERT INTO workspace_links(workspace, grp) VALUES('/tmp', 1), ('/elsewhere', 1)",
    )
    link("DELETE FROM workspace_links")
  })
  link(
    "INSERT INTO workspace_links(workspace, grp) VALUES('/tmp', 1), ('/elsewhere', 1)",
  )
  process.send(held, Nil)

  // One attempt, answered: the composition that read the old group is
  // refused, not published and not prepared again behind the open.
  let assert Ok(Error(_)) = process.receive(opened, 60_000)
  process.receive(reads, 0) |> should.equal(Error(Nil))
  let assert Ok(found) = runtime.linked_summaries(host, ["raced"], 10_000)
  found |> should.equal([#("raced", [])])

  // The next preparation reads the group as it is now.
  process.spawn(fn() {
    process.send(opened, runtime.prepare_session(host, "raced", "/tmp"))
  })
  process.receive(reads, 10_000) |> should.equal(Ok("/tmp,/elsewhere"))
  let assert Ok(again) = process.receive(entered, 10_000)
  process.send(again, Nil)
  let assert Ok(Ok(session)) = process.receive(opened, 60_000)
  runtime.context(session)
  |> list.any(fn(block: context_block.ContextBlock) {
    string.contains(block.body, "group /tmp,/elsewhere")
  })
  |> should.be_true
  let assert Ok([#("raced", [_])]) =
    runtime.linked_summaries(host, ["raced"], 10_000)
  runtime.stop(host)
}
