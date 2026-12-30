//// The keeper of a session's agent, against a Python peer that plays one:
//// when it starts the agent, which conversation it opens, what it asks the
//// conversation to change, and when the agent ends. The MCP address a
//// conversation is given comes from the listener's port, which is VM-wide,
//// so the fixture runs in a VM of its own. A keeper that reused a
//// conversation it should not, or opened one it need not, shows here as a
//// request the peer was or was not sent. So does a turn that begins while
//// the agent still reports on an earlier prompt.

import albedo/agent/acp_client/bridge
import albedo/agent/acp_client/connection
import albedo/agent/acp_client/keeper
import albedo/agent/acp_client/offers.{Offers}
import albedo/agent/acp_client/options
import albedo/agent/acp_client/sign_in
import albedo/agent/acp_client/wire.{Choice}
import albedo/agent/context/backoff
import albedo/records/storage/sessions/agent_conversations.{
  Context, Conversation,
}
import albedo/runtime
import albedo/session/session_fixture
import albedo/support/agent_peer
import albedo/support/fresh_vm
import albedo/support/scratch
import albedo_file
import albedo_property
import albedo_sdk/local_agent
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{None, Some}

pub fn a_keeper_holds_one_agent_and_conversation_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  fresh_vm.run("'albedo@agent@acp_client@keeper_test':isolated()", [])
}

fn spec(
  host: runtime.Runtime,
  directory: String,
  flags: List(#(String, String)),
  profile: String,
  model: String,
) -> keeper.Spec {
  keeper.Spec(
    ledger: runtime.ledger(host),
    session: "s",
    profile:,
    launch: agent_peer.launch(directory, flags),
    system: "SYSTEM",
    wanted: options.wanted(model, Some("high"), None),
    // Kept under the peer's own directory, as a daemon keeps it in its home.
    offered: fn(reported) {
      let assert Ok(Nil) = offers.record(directory, profile, peer, reported)
      Nil
    },
    sign_in: sign_in.ByHand(""),
  )
}

/// The command the fixture's profiles are saved with, as far as what an
/// agent offers is kept by it.
const peer = ["peer"]

fn sets(directory: String) -> List(#(String, String)) {
  agent_peer.heard(directory)
  |> list.filter(fn(message) { message.0 == "session/set_config_option" })
  |> list.map(fn(message) {
    let assert Ok(set) =
      decode.run(message.1, {
        use option <- decode.field("configId", decode.string)
        use value <- decode.field("value", decode.string)
        decode.success(#(option, value))
      })
    set
  })
}

fn given(directory: String, method: String) -> List(String) {
  agent_peer.heard(directory)
  |> list.filter(fn(message) { message.0 == method })
  |> list.map(fn(message) {
    let assert Ok(url) =
      decode.run(
        message.1,
        decode.at(
          ["mcpServers"],
          decode.at([0], decode.at(["url"], decode.string)),
        ),
      )
    url
  })
}

/// Waits for `pid` to exit, which closing an agent or its owner brings.
fn ended(pid: process.Pid) -> Bool {
  let down = process.monitor(pid)
  process.new_selector()
  |> process.select_specific_monitor(down, fn(_) { Nil })
  |> process.selector_receive(20_000)
  == Ok(Nil)
}

/// Runs in the VM `a_keeper_holds_one_agent_and_conversation_test_` starts.
pub fn isolated() -> Nil {
  use _ <- fresh_vm.with_home()
  let assert Ok(host) = runtime.start(":memory:")
  session_fixture.initialise(host)
  session_fixture.create(host, "s", "/tmp")
  let ledger = runtime.ledger(host)
  let resumes = [#("PEER_RESUMES", "1")]
  let kept = keeper.start(process.self())

  // Without the listener there is no address to give, and nothing is saved.
  bridge.clear()
  let first = scratch.directory("albedo-keeper-peer-")
  let assert Error(keeper.Failed(_)) =
    keeper.open(kept, spec(host, first, resumes, "p", "large"))
  assert agent_conversations.load(ledger, "s") == Ok(None)
  bridge.publish(4321)
  io.println("no listener: refused")

  // The first turn starts the agent and opens a conversation at the session's
  // settings. The peer takes no system prompt, so the text is left to say.
  let assert Ok(opened) =
    keeper.open(kept, spec(host, first, resumes, "p", "large"))
  assert opened.fresh
  assert opened.unsaid == Some("SYSTEM")
  assert Ok(given(first, "session/new"))
    == result_list(bridge.address(opened.token))
  assert sets(first) == [#("model", "large"), #("thought_level", "high")]
  // What the agent offers was learned from its reports: its models, and the
  // levels of each model the conversation was on.
  let both = [Choice("small", "small"), Choice("large", "large")]
  assert offers.read(first, "p", peer)
    == Some(Offers(
      peer,
      both,
      dict.from_list([#("small", ["low", "high"]), #("large", ["low", "high"])]),
    ))
  // A conversation no turn has prompted is not the session's yet: a turn
  // stopped here must find it new again.
  assert agent_conversations.load(ledger, "s") == Ok(None)
  let assert Ok(again) =
    keeper.open(kept, spec(host, first, resumes, "p", "large"))
  assert again.fresh
  assert again.conversation == opened.conversation
  keeper.told(kept)
  io.println("opened")

  // Later turns find the same agent and conversation, and ask for nothing
  // that already holds.
  let asked = list.length(agent_peer.heard(first))
  let assert Ok(next) =
    keeper.open(kept, spec(host, first, resumes, "p", "large"))
  assert !next.fresh
  assert next.unsaid == None
  assert next.agent == opened.agent
  assert next.conversation == opened.conversation
  assert list.length(agent_peer.heard(first)) == asked
  assert agent_conversations.load(ledger, "s")
    == Ok(
      Some(Conversation("p", opened.conversation, opened.token, None, None)),
    )
  // A changed model is one request.
  let assert Ok(_) = keeper.open(kept, spec(host, first, resumes, "p", "small"))
  assert list.drop(sets(first), 2) == [#("model", "small")]
  // A setting a turn asked for without waiting for the agent's answer is set
  // again by the next turn, and one the agent reported meanwhile is what
  // the next turn compares the session's with.
  keeper.doubt(kept, "model")
  let assert Ok(_) = keeper.open(kept, spec(host, first, resumes, "p", "small"))
  assert list.drop(sets(first), 3) == [#("model", "small")]
  keeper.noticed(kept, [
    wire.ConfigOption("model", "Model", "model", "large", both),
  ])
  let assert Ok(_) = keeper.open(kept, spec(host, first, resumes, "p", "small"))
  assert list.drop(sets(first), 4) == [#("model", "small")]
  // What a turn left stays with the conversation: how far it read, and what
  // the agent said it holds.
  keeper.reported(kept, Context(120, 1000))
  keeper.caught_up(kept, 7)
  let assert Ok(left) =
    keeper.open(kept, spec(host, first, resumes, "p", "small"))
  assert left.through == Some(7)
  assert left.context == Some(Context(120, 1000))
  let read =
    Conversation(
      "p",
      opened.conversation,
      opened.token,
      Some(7),
      Some(Context(120, 1000)),
    )
  assert agent_conversations.load(ledger, "s") == Ok(Some(read))
  io.println("reused")

  // An agent that died is started again and resumes the saved conversation
  // at the address it had.
  connection.close(opened.agent)
  assert ended(connection.pid(opened.agent))
  let assert Ok(resumed) =
    keeper.open(kept, spec(host, first, resumes, "p", "small"))
  assert !resumed.fresh
  assert resumed.conversation == opened.conversation
  assert resumed.through == Some(7)
  assert resumed.agent != opened.agent
  assert Ok(given(first, "session/resume"))
    == result_list(bridge.address(opened.token))
  assert list.length(given(first, "session/new")) == 1
  io.println("resumed")

  // A changed launch replaces the agent.
  let appends = [#("PEER_APPENDS", "1"), ..resumes]
  let assert Ok(relaunched) =
    keeper.open(kept, spec(host, first, appends, "p", "small"))
  assert ended(connection.pid(resumed.agent))
  assert relaunched.conversation == opened.conversation
  // Another profile's agent does not get this profile's conversation, and
  // one that takes a system prompt is given it when the conversation opens.
  let assert Ok(other) =
    keeper.open(kept, spec(host, first, appends, "q", "small"))
  assert other.fresh
  assert other.unsaid == None
  assert other.conversation != opened.conversation
  let assert [_, #(_, opening)] =
    agent_peer.heard(first)
    |> list.filter(fn(message) { message.0 == "session/new" })
  assert decode.run(
      opening,
      decode.at(
        ["_meta", "antigravity", "systemPrompt", "append"],
        decode.string,
      ),
    )
    == Ok("SYSTEM")
  keeper.told(kept)
  let assert Ok(_) = keeper.open(kept, spec(host, first, appends, "q", "small"))
  assert agent_conversations.load(ledger, "s")
    == Ok(Some(Conversation("q", other.conversation, other.token, None, None)))
  io.println("relaunched")

  // A setting the agent refuses fails the turn, and the next one works.
  let assert Error(keeper.Failed(_)) =
    keeper.open(kept, spec(host, first, appends, "q", "refused"))
  let assert Ok(after) =
    keeper.open(kept, spec(host, first, appends, "q", "small"))
  assert after.conversation == other.conversation
  io.println("refused setting")

  // An agent that no longer has the saved conversation, or cannot resume
  // one, opens a new one.
  let second = scratch.directory("albedo-keeper-peer-")
  let assert Ok(lost) =
    keeper.open(kept, spec(host, second, resumes, "q", "small"))
  assert lost.fresh
  // A turn that ended in a conversation the agent never took saves nothing.
  keeper.caught_up(kept, 9)
  let assert Ok(_) =
    keeper.open(kept, spec(host, second, resumes, "q", "small"))
  let assert Ok(Some(still)) = agent_conversations.load(ledger, "s")
  assert still.id == other.conversation
  assert agent_peer.methods(second)
    == [
      "initialize",
      "session/resume",
      "session/new",
      "session/set_config_option",
    ]
  keeper.told(kept)
  let third = scratch.directory("albedo-keeper-peer-")
  let assert Ok(plain) = keeper.open(kept, spec(host, third, [], "q", "small"))
  assert plain.fresh
  assert agent_peer.methods(third)
    == ["initialize", "session/new", "session/set_config_option"]
  io.println("new conversations")

  // An agent that takes no MCP server over HTTP cannot run a session.
  let fourth = scratch.directory("albedo-keeper-peer-")
  let assert Error(keeper.Failed(_)) =
    keeper.open(kept, spec(host, fourth, [#("PEER_HTTP", "0")], "q", "small"))

  // The keeper ends its agent when asked, and with its owner.
  let assert Ok(last) = keeper.open(kept, spec(host, third, [], "q", "small"))
  keeper.close(kept)
  assert ended(connection.pid(last.agent))
  let owned = process.new_subject()
  let owner =
    process.spawn_unlinked(fn() {
      let mine = keeper.start(process.self())
      process.send(
        owned,
        keeper.open(mine, spec(host, third, [], "q", "small")),
      )
      process.sleep_forever()
    })
  let assert Ok(Ok(theirs)) = process.receive(owned, 30_000)
  process.kill(owner)
  assert ended(connection.pid(theirs.agent))
  io.println("ended")

  // A session keeps the keeper it has while that one lives. One that died
  // answers no turn, so the session's next turn gets another.
  let lone = keeper.start(process.self())
  assert keeper.living(Some(lone), process.self()) == lone
  keeper.close(lone)
  let assert Error(keeper.Failed(_)) =
    keeper.open(lone, spec(host, third, [], "q", "small"))
  let heir = keeper.living(Some(lone), process.self())
  assert heir != lone
  let assert Ok(_) = keeper.open(heir, spec(host, third, [], "q", "small"))
  keeper.close(heir)
  io.println("replaced")

  // A conversation of its own opens beside the session's in the same
  // agent, with no MCP server and at the session's settings, and is not
  // the session's.
  let fifth = scratch.directory("albedo-keeper-peer-")
  let solo = keeper.start(process.self())
  let assert Ok(mine) =
    keeper.open(solo, spec(host, fifth, resumes, "p", "large"))
  keeper.told(solo)
  let assert Ok(aside) =
    keeper.scratch(solo, spec(host, fifth, resumes, "p", "large"))
  assert aside.agent == mine.agent
  assert aside.conversation != mine.conversation
  let assert [_, #(_, alone)] =
    agent_peer.heard(fifth)
    |> list.filter(fn(message) { message.0 == "session/new" })
  assert decode.run(
      alone,
      decode.at(["mcpServers"], decode.list(decode.dynamic)),
    )
    == Ok([])
  let assert Ok(_) = keeper.open(solo, spec(host, fifth, resumes, "p", "large"))
  let assert Ok(Some(own)) = agent_conversations.load(ledger, "s")
  assert own.id == mine.conversation
  // The agent does not say it closes conversations, so none was closed.
  assert !list.contains(agent_peer.methods(fifth), "session/close")
  // A fold that failed is remembered from turn to turn.
  assert own.id == mine.conversation && mine.unfolded == None
  keeper.unfolded(solo, Some(backoff.Failed(900, 1)))
  let assert Ok(waiting) =
    keeper.open(solo, spec(host, fifth, resumes, "p", "large"))
  assert waiting.unfolded == Some(backoff.Failed(900, 1))
  // A retired conversation is forgotten, with the fold that failed in it:
  // the session's next turn opens a new one in the same agent, which holds
  // none of its turns.
  keeper.retire(solo, ledger, "s")
  let assert Ok(after) =
    keeper.open(solo, spec(host, fifth, resumes, "p", "large"))
  assert after.fresh
  assert after.unfolded == None
  assert after.agent == mine.agent
  // It reaches albedo at the address the first one was given: an agent names
  // a server at a second address differently from what the instructions say.
  assert after.token == mine.token
  assert after.conversation != mine.conversation
  assert after.conversation != aside.conversation
  assert agent_conversations.load(ledger, "s") == Ok(None)
  let changed = scratch.directory("albedo-keeper-changed-")
  let assert Ok(summary) =
    keeper.scratch(solo, spec(host, changed, resumes, "p", "large"))
  assert summary.agent != mine.agent
  assert list.contains(agent_peer.methods(changed), "session/new")
  keeper.close(solo)
  io.println("scratch and retire")

  // A prompt whose turn died still runs in the agent, and what it reports
  // late would read as the next turn's own. The next turn cancels it and
  // waits for its answer, so only its own prompt's reports reach it.
  let seventh = scratch.directory("albedo-keeper-peer-")
  let patient = keeper.start(process.self())
  let assert Ok(begun) =
    keeper.open(patient, spec(host, seventh, resumes, "p", "large"))
  let abandoned =
    connection.call(
      begun.agent,
      wire.prompt_method,
      wire.prompt(begun.conversation, [wire.Text("hang")]),
    )
  let assert Ok(next) =
    keeper.open(patient, spec(host, seventh, resumes, "p", "large"))
  assert next.agent == begun.agent
  let assert Ok(Ok(stopped)) = process.receive(abandoned, 0)
  assert decode.run(stopped, wire.stopped())
    == Ok(wire.Stopped(wire.Cancelled, None))
  let mine = process.new_subject()
  connection.listen(next.agent, mine)
  let answer =
    connection.call(
      next.agent,
      wire.prompt_method,
      wire.prompt(next.conversation, [wire.Text("hello")]),
    )
  let assert Ok(_) = connection.await(answer, 20_000)
  assert said(mine, []) == ["heard hello"]
  keeper.close(patient)
  io.println("drained")

  // An agent that closes conversations is told to close the ones nothing
  // reads again: a scratch conversation once it was asked, one whose worker
  // died without saying so at the next turn, and a retired conversation.
  let eighth = scratch.directory("albedo-keeper-peer-")
  let closing = [#("PEER_CLOSES", "1"), ..resumes]
  let tidy = keeper.start(process.self())
  let assert Ok(main) =
    keeper.open(tidy, spec(host, eighth, closing, "p", "large"))
  keeper.told(tidy)
  let assert Ok(asked) =
    keeper.scratch(tidy, spec(host, eighth, closing, "p", "large"))
  keeper.dismiss(tidy, asked)
  let assert Ok(orphan) =
    keeper.scratch(tidy, spec(host, eighth, closing, "p", "large"))
  assert closed(eighth) == [asked.conversation]
  let assert Ok(_) =
    keeper.open(tidy, spec(host, eighth, closing, "p", "large"))
  assert closed(eighth) == [asked.conversation, orphan.conversation]
  keeper.retire(tidy, ledger, "s")
  let assert Ok(renewed) =
    keeper.open(tidy, spec(host, eighth, closing, "p", "large"))
  assert renewed.fresh
  assert closed(eighth)
    == [asked.conversation, orphan.conversation, main.conversation]
  keeper.close(tidy)
  io.println("closed")

  // A profile whose model the agent refuses still learns what the agent
  // offers, since that is reported before any setting is asked for.
  let sixth = scratch.directory("albedo-keeper-peer-")
  let unlucky = keeper.start(process.self())
  let assert Error(keeper.Failed(_)) =
    keeper.open(unlucky, spec(host, sixth, [], "r", "refused"))
  assert offers.read(sixth, "r", peer)
    == Some(Offers(peer, both, dict.from_list([#("small", ["low", "high"])])))
  keeper.close(unlucky)
  io.println("offers")

  // An agent that wants a sign-in is asked to sign the person in, and then
  // opens the turn's conversation. Signed out again, it resumes the saved
  // conversation once the person signed in again: a new one would have to
  // be sent the session's history over.
  let ninth = scratch.directory("albedo-keeper-peer-")
  let guarded = [#("PEER_AUTH", "browser"), ..resumes]
  let signing = fn() {
    keeper.Spec(
      ..spec(host, ninth, guarded, "p", "large"),
      sign_in: sign_in.ThroughAgent("", 20_000, fn() { Nil }),
    )
  }
  keeper.retire(kept, ledger, "s")
  let visitor = keeper.start(process.self())
  let assert Ok(admitted) = keeper.open(visitor, signing())
  assert admitted.fresh
  assert agent_peer.methods(ninth)
    |> list.filter(fn(method) { method != "session/set_config_option" })
    == ["initialize", "session/new", "authenticate", "session/new"]
  keeper.told(visitor)
  keeper.close(visitor)
  let assert Ok(Nil) = albedo_file.remove(ninth <> "/signed-in")
  let returning = keeper.start(process.self())
  let assert Ok(back) = keeper.open(returning, signing())
  assert !back.fresh
  assert back.conversation == admitted.conversation
  assert agent_peer.methods(ninth)
    |> list.drop(6)
    |> list.filter(fn(method) { method != "session/set_config_option" })
    == ["initialize", "session/resume", "authenticate", "session/resume"]
  keeper.close(returning)
  io.println("signed in")

  runtime.stop(host)
  list.each(
    [first, second, third, fourth, fifth, sixth, seventh, eighth, ninth],
    scratch.cleanup,
  )
}

/// The conversations the peer was told to close, oldest first.
fn closed(directory: String) -> List(String) {
  agent_peer.heard(directory)
  |> list.filter(fn(message) { message.0 == "session/close" })
  |> list.map(fn(message) {
    let assert Ok(id) =
      decode.run(message.1, decode.at(["sessionId"], decode.string))
    id
  })
}

/// The text the agent has reported to `events` so far, oldest first.
fn said(
  events: process.Subject(connection.Event),
  seen: List(String),
) -> List(String) {
  case process.receive(events, 0) {
    Error(Nil) -> list.reverse(seen)
    Ok(local_agent.Notified(_, params)) ->
      case decode.run(params, wire.update()) {
        Ok(#(_, wire.MessageChunk(text))) -> said(events, [text, ..seen])
        _ -> said(events, seen)
      }
    Ok(_) -> said(events, seen)
  }
}

fn result_list(address: Result(String, Nil)) -> Result(List(String), Nil) {
  case address {
    Ok(address) -> Ok([address])
    Error(Nil) -> Error(Nil)
  }
}
