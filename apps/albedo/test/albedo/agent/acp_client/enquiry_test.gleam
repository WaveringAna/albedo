//// Asking an agent what it offers outside a turn, against a Python peer
//// that plays the agent. The requests the peer was sent show an enquiry
//// that prompted, skipped the sign-in, signed in when it was told not to,
//// or asked twice. The peer's process shows an agent left running.

import albedo/agent/acp_client/connection
import albedo/agent/acp_client/enquiry
import albedo/agent/acp_client/keeper
import albedo/agent/acp_client/offers.{Offers}
import albedo/agent/acp_client/sign_in
import albedo/agent/acp_client/wire.{Choice}
import albedo/records/turn
import albedo/runtime
import albedo/support/agent_peer
import albedo/support/scratch
import albedo_file
import albedo_property
import albedo_property/poll
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/profiles
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/string

const advice = "RUN-zq"

const command = ["peer", "acp"]

type Scene {
  Scene(home: String, host: runtime.Runtime, waited: process.Subject(Nil))
}

fn scene(run: fn(Scene) -> Nil) -> Nil {
  let home = scratch.directory("albedo-enquiry-")
  let assert Ok(host) = runtime.start(":memory:")
  use <- albedo_protect.finally(after: fn() {
    runtime.stop(host)
    scratch.cleanup(home)
  })
  run(Scene(home, host, process.new_subject()))
}

/// A peer of its own directory under the scene's home. `flags` are its
/// environment and `files` the empty files its directory starts with.
fn agent(
  scene: Scene,
  profile: String,
  flags: List(#(String, String)),
  files: List(String),
) -> #(String, enquiry.Agent) {
  let directory = scene.home <> "/" <> profile
  let assert Ok(Nil) = albedo_file.ensure_directory(directory)
  list.each(files, fn(name) {
    let assert Ok(Nil) = albedo_file.write(directory <> "/" <> name, <<>>)
  })
  let assert connection.Launch(executable, arguments, environment, _) =
    agent_peer.launch(directory, [#("PEER_CLOSES", "1"), ..flags])
  #(
    directory,
    enquiry.Agent(
      profile,
      command,
      extension.AgentLaunch(
        executable,
        arguments,
        environment,
        None,
        profiles.GenericAgent,
      ),
    ),
  )
}

fn through_agent(scene: Scene, patience_ms: Int) -> sign_in.SignIn {
  sign_in.ThroughAgent(advice:, patience_ms:, waiting: fn() {
    process.send(scene.waited, Nil)
  })
}

fn waits(scene: Scene) -> Int {
  case process.receive(scene.waited, 0) {
    Ok(Nil) -> 1 + waits(scene)
    Error(Nil) -> 0
  }
}

const wants_sign_in = #("PEER_AUTH", "first,second")

pub fn an_agent_is_asked_what_it_offers_without_a_prompt_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use scene <- scene
  let #(directory, asked) = agent(scene, "p", [], [])
  let ledger = runtime.ledger(scene.host)
  let assert Ok(told) =
    enquiry.ask(scene.home, ledger, asked, sign_in.ByHand(advice))
  // The peer's models, and the levels of the model the conversation was on.
  assert told
    == Offers(
      command,
      [Choice("small", "small"), Choice("large", "large")],
      dict.from_list([#("small", ["low", "high"])]),
    )
  // The same is kept for the profile, which is what a model picker reads.
  assert offers.read(scene.home, "p", command) == Some(told)
  // One conversation, given no MCP server and no prompt, then closed.
  assert agent_peer.methods(directory)
    == ["initialize", "session/new", "session/close"]
  let assert [_, #(_, opening), _] = agent_peer.heard(directory)
  assert decode.run(opening, {
      use cwd <- decode.field("cwd", decode.string)
      use servers <- decode.field("mcpServers", decode.list(decode.dynamic))
      decode.success(#(cwd, servers))
    })
    == Ok(#(scene.home <> "/acp/enquiries", []))
  assert !agent_peer.running(directory)
}

/// An agent with no model setting is asked like any other and names no
/// models: a person then types the id of one it runs.
pub fn an_agent_with_no_model_setting_names_no_models_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use scene <- scene
  let #(directory, asked) = agent(scene, "p", [#("PEER_PLAIN", "1")], [])
  assert enquiry.ask(
      scene.home,
      runtime.ledger(scene.host),
      asked,
      sign_in.ByHand(advice),
    )
    == Ok(Offers(command, [], dict.new()))
  assert offers.read(scene.home, "p", command) == None
  assert agent_peer.methods(directory)
    == ["initialize", "session/new", "session/close"]
}

/// What each kind of agent is sent when it wants a sign-in, and whether the
/// enquiry then learns its models.
pub fn an_agent_that_wants_a_sign_in_is_asked_to_sign_in_once_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use scene <- scene
  let ledger = runtime.ledger(scene.host)
  let signed_out = ["initialize", "session/new"]
  let cases = [
    // Signing in through the agent opens the conversation at the second try.
    #("fine", [wants_sign_in], [], through_agent(scene, 20_000), True, 1, [
      "initialize", "session/new", "authenticate", "session/new",
      "session/close",
    ]),
    // A read must not open a browser: the agent is not asked to sign in.
    #("read", [wants_sign_in], [], sign_in.ByHand(advice), False, 0, signed_out),
    // An agent that is signed in already is asked nothing more.
    #(
      "signed-in",
      [wants_sign_in],
      ["signed-in"],
      through_agent(scene, 20_000),
      True,
      0,
      ["initialize", "session/new", "session/close"],
    ),
    #(
      "refuse",
      [wants_sign_in],
      ["auth-refuse"],
      through_agent(scene, 20_000),
      False,
      1,
      ["initialize", "session/new", "authenticate"],
    ),
    // A sign-in that changed nothing is not tried again.
    #(
      "useless",
      [wants_sign_in],
      ["auth-useless"],
      through_agent(scene, 20_000),
      False,
      1,
      ["initialize", "session/new", "authenticate", "session/new"],
    ),
    // Nobody finishes the sign-in, so the person's time runs out.
    #(
      "hang",
      [wants_sign_in],
      ["auth-hang"],
      through_agent(scene, 300),
      False,
      1,
      ["initialize", "session/new", "authenticate"],
    ),
  ]
  use #(name, flags, files, how, learns, waited, sent) <- list.each(cases)
  let #(directory, asked) = agent(scene, name, flags, files)
  let outcome = enquiry.ask(scene.home, ledger, asked, how)
  assert #(name, agent_peer.methods(directory)) == #(name, sent)
  assert #(name, waits(scene)) == #(name, waited)
  case outcome {
    Ok(_) -> {
      assert #(name, learns) == #(name, True)
      Nil
    }
    // Every failure says what to do by hand.
    Error(why) -> {
      assert #(name, learns, string.contains(why, advice))
        == #(name, False, True)
      Nil
    }
  }
  // The agent is stopped when the enquiry ends; its process exits after.
  assert #(name, gone(directory)) == #(name, True)
}

/// The agent is asked to sign in by the first way it advertises.
pub fn the_first_advertised_way_signs_in_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use scene <- scene
  let #(directory, asked) = agent(scene, "p", [wants_sign_in], [])
  let assert Ok(_) =
    enquiry.ask(
      scene.home,
      runtime.ledger(scene.host),
      asked,
      through_agent(scene, 20_000),
    )
  let assert Ok(#(_, params)) =
    list.find(agent_peer.heard(directory), fn(message) {
      message.0 == "authenticate"
    })
  assert decode.run(params, decode.at(["methodId"], decode.string))
    == Ok("first")
}

/// A turn that is stopped while its agent waits for a sign-in ends the
/// wait, and the agent with it: nothing else would for minutes. So does a
/// worker that was killed, which stops nothing itself.
pub fn stopping_the_worker_gives_a_sign_in_up_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use scene <- scene
  let kept = keeper.start(process.self())
  use #(name, leave) <- list.each([
    #("stopped", fn(worker) { turn.cancel_call(worker, turn.latch()) }),
    #("killed", process.kill),
  ])
  let #(directory, _) = agent(scene, name, [wants_sign_in], ["auth-hang"])
  let answered = process.new_subject()
  let worker =
    process.spawn_unlinked(fn() {
      process.send(
        answered,
        keeper.scratch(
          kept,
          keeper.Spec(
            ledger: runtime.ledger(scene.host),
            session: "",
            profile: name,
            launch: agent_peer.launch(directory, [wants_sign_in]),
            system: "",
            wanted: [],
            offered: fn(_) { Nil },
            sign_in: through_agent(scene, 600_000),
          ),
        )
          |> option.from_result,
      )
      // A stopped worker goes on to end its turn, so the keeper cannot
      // wait for its exit.
      process.sleep_forever()
    })
  // The agent is waiting for the person by now.
  assert #(name, process.receive(scene.waited, 20_000)) == #(name, Ok(Nil))
  assert #(name, agent_peer.running(directory)) == #(name, True)
  leave(worker)
  assert #(name, gone(directory)) == #(name, True)
  case name {
    "stopped" -> {
      assert process.receive(answered, 20_000) == Ok(None)
      Nil
    }
    _ -> Nil
  }
  process.kill(worker)
}

fn gone(directory: String) -> Bool {
  poll.eventually(5000, 50, fn() { !agent_peer.running(directory) })
}

/// An enquiry a form began is read while it runs and can be given up, which
/// ends the agent and the sign-in it waits for.
pub fn an_enquiry_is_followed_and_given_up_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use scene <- scene
  let ledger = runtime.ledger(scene.host)
  assert enquiry.progress(scene.home, "p") == Error(Nil)
  let #(directory, hanging) = agent(scene, "p", [wants_sign_in], ["auth-hang"])
  let begin = fn(asked) {
    enquiry.begin(scene.home, ledger, asked, advice, "NOTE-zq")
  }
  assert begin(hanging) == Ok(enquiry.Asking)
  assert poll.eventually(20_000, 50, fn() {
    enquiry.progress(scene.home, "p") == Ok(enquiry.SigningIn("NOTE-zq"))
  })
  // Asking the same again joins the enquiry that runs: one agent was started.
  assert begin(hanging) == Ok(enquiry.SigningIn("NOTE-zq"))
  assert list.count(agent_peer.methods(directory), fn(m) { m == "initialize" })
    == 1
  enquiry.cancel(scene.home, "p")
  assert enquiry.progress(scene.home, "p") == Ok(enquiry.Cancelled)
  assert gone(directory)
  // Giving it up again changes nothing.
  enquiry.cancel(scene.home, "p")
  assert enquiry.progress(scene.home, "p") == Ok(enquiry.Cancelled)

  // A finished enquiry is asked again, and answers what the agent offers.
  let #(_, ready) = agent(scene, "p", [], [])
  assert begin(ready) == Ok(enquiry.Asking)
  let assert Some(told) = offers_once_answered(scene, "p")
  assert offers.read(scene.home, "p", command) == Some(told)
  // Another home's enquiry of the same name is its own.
  assert enquiry.progress(scene.home <> "/other", "p") == Error(Nil)

  // Only so many agents are asked at once.
  let held =
    list.index_map(list.repeat(Nil, enquiry.most_running), fn(_, index) {
      let name = "held-" <> string.inspect(index)
      let #(_, asked) = agent(scene, name, [wants_sign_in], ["auth-hang"])
      assert begin(asked) == Ok(enquiry.Asking)
      name
    })
  let #(_, extra) = agent(scene, "extra", [], [])
  assert begin(extra) == Error(enquiry.Busy)
  list.each(held, enquiry.cancel(scene.home, _))
  assert begin(extra) == Ok(enquiry.Asking)
  let assert Some(_) = offers_once_answered(scene, "extra")
  Nil
}

fn offers_once_answered(
  scene: Scene,
  profile: String,
) -> option.Option(offers.Offers) {
  let progress =
    poll.settle(
      20_000,
      50,
      fn() { enquiry.progress(scene.home, profile) },
      fn(reply) { reply != Ok(enquiry.Asking) },
    )
  case progress {
    Ok(enquiry.Answered(told)) -> Some(told)
    _ -> None
  }
}
