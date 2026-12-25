//// What `PUT /agent-enquiries/{profile}` decides: which agent a request
//// names, saved or still in a form, and how a profile that cannot be asked
//// is answered. A Python peer plays the agent. A form that asked the wrong
//// agent, or a model picker that started an agent it had already heard
//// from or opened a sign-in, shows in what the peer was sent.

import albedo/acp_client/enquiry
import albedo/acp_client/offers
import albedo/http/http_agent_enquiries
import albedo/runtime
import albedo/session/session_provider
import albedo/settings/settings
import albedo/support/agent_peer
import albedo/support/scratch
import albedo_file
import albedo_property
import albedo_protect
import albedo_sdk/profiles
import gleam/bit_array
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

fn scene(run: fn(String, runtime.Runtime) -> Nil) -> Nil {
  let home = scratch.directory("albedo-agent-enquiries-")
  let assert Ok(host) = runtime.start(":memory:")
  use <- albedo_protect.finally(after: fn() {
    runtime.stop(host)
    scratch.cleanup(home)
  })
  run(home, host)
}

/// A providers patch's `agent` that starts the peer kept in `directory`.
fn change(
  directory: String,
  flags: List(#(String, String)),
) -> dynamic.Dynamic {
  let launch = agent_peer.launch(directory, flags)
  let assert Ok(change) =
    json.parse(
      json.to_string(
        json.object([
          #(
            "command",
            json.array([launch.executable, ..launch.arguments], json.string),
          ),
          #(
            "environment",
            json.object(
              list.map(launch.environment, fn(variable) {
                #(
                  variable.0,
                  json.object([
                    #("source", json.string("literal")),
                    #("value", json.string(variable.1)),
                  ]),
                )
              }),
            ),
          ),
        ]),
      ),
      decode.dynamic,
    )
  change
}

fn peer(home: String, name: String) -> String {
  let directory = home <> "/" <> name
  let assert Ok(Nil) = albedo_file.ensure_directory(directory)
  directory
}

fn answered(home: String, name: String, tries: Int) -> enquiry.Progress {
  case enquiry.progress(home, name), tries {
    Ok(enquiry.Asking), tries if tries > 0 -> {
      // nolint: albedo_test_sleep -- Polling helper: enquiry progress is read from its registry, which sends no event.
      process.sleep(50)
      answered(home, name, tries - 1)
    }
    Ok(progress), _ -> progress
    Error(Nil), _ -> enquiry.Failed("no enquiry")
  }
}

pub fn a_form_asks_the_agent_it_has_not_saved_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use home, host <- scene
  let begun = fn(name, extension, change) {
    http_agent_enquiries.begun(home, host, name, extension, change)
  }
  // Nothing is saved, so the request has to say which agent it means.
  let assert Error(missing) = begun("new", None, None)
  assert #(missing.status, missing.code) == #(404, "profile_not_found")
  let directory = peer(home, "new")
  let assert Error(ordinary) =
    begun("new", Some("openai"), Some(change(directory, [])))
  assert #(ordinary.status, ordinary.code) == #(409, "not_an_agent_profile")
  let assert Error(empty) =
    begun("new", Some("acp"), Some(dynamic.properties([])))
  assert empty.status == 400
  assert agent_peer.methods(directory) == []

  // The agent the form describes is asked, and nothing is saved for it.
  assert begun("new", Some("acp"), Some(change(directory, [])))
    == Ok(enquiry.Asking)
  let assert enquiry.Answered(told) = answered(home, "new", 400)
  assert list.map(told.models, fn(model) { model.value }) == ["small", "large"]
  assert agent_peer.methods(directory) == ["initialize", "session/new"]
  assert profiles.named(home, "new") == Error(profiles.NotConfigured)

  // A program that is not there fails the enquiry as it would fail a turn,
  // and the reason reaches the form.
  let assert Ok(lost) =
    json.parse("{\"command\":[\"no-such-agent-zq\"]}", decode.dynamic)
  let assert Ok(enquiry.Failed(why)) = begun("lost", Some("acp"), Some(lost))
  assert string.contains(why, "no-such-agent-zq")
}

/// A saved profile is asked as it is saved, and as a change would leave it.
pub fn a_saved_profile_is_asked_with_its_change_merged_test() -> Nil {
  let home = scratch.directory("albedo-agent-enquiries-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  let assert Ok(Nil) =
    albedo_file.write(
      home <> "/config.json",
      bit_array.from_string(
        "{\"providers\":{\"kept\":{\"extension\":\"acp\",\"model\":\"m\",\"protocol\":\"responses\",\"agent\":{\"command\":[\"old\",\"acp\"],\"env\":{\"A\":\"1\",\"B\":{\"env\":\"HOME\"}},\"mode\":\"plan\",\"models\":[\"by-hand\"]}}}}",
      ),
    )
  let with = fn(change) {
    let assert Ok(profile) =
      settings.profile_with_agent(home, "kept", None, change)
    let assert Some(agent) = profile.agent
    agent
  }
  let saved =
    profiles.Agent(
      ["old", "acp"],
      [#("A", profiles.Literal("1")), #("B", profiles.FromEnvironment("HOME"))],
      Some("plan"),
      profiles.GenericAgent,
      ["by-hand"],
      None,
    )
  assert with(None) == saved
  // A change names what differs. What it leaves out stays as it is saved:
  // the mode and the models a person wrote by hand among it.
  let assert Ok(change) =
    json.parse(
      "{\"command\":[\"new\"],\"flavor\":\"antigravity\",\"environment\":{\"A\":null,\"C\":{\"source\":\"env\",\"value\":\"PATH\"}}}",
      decode.dynamic,
    )
  assert with(Some(change))
    == profiles.Agent(
      ..saved,
      command: ["new"],
      env: [
        #("B", profiles.FromEnvironment("HOME")),
        #("C", profiles.FromEnvironment("PATH")),
      ],
      flavor: profiles.Antigravity,
    )
  // The enquiry is of the agent as a turn would start it, so a flavor the
  // form chose reaches it.
  let change =
    dynamic.properties([#(dynamic.string("flavor"), dynamic.string("omp"))])
  assert with(Some(change)) == profiles.Agent(..saved, flavor: profiles.OhMyPi)
}

/// A model picker asks an agent it has not heard from, once, and never has
/// it open a sign-in.
pub fn a_model_picker_asks_an_agent_it_has_not_heard_from_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use home, host <- scene
  let profile = fn(name, flags) {
    let directory = peer(home, name)
    let assert Ok(profile) =
      settings.profile_with_agent(
        home,
        name,
        Some("acp"),
        Some(change(directory, flags)),
      )
    let assert Some(agent) = profile.agent
    #(
      directory,
      profiles.Provider(
        ..profile,
        agent: Some(profiles.Agent(..agent, models: ["by-hand"])),
      ),
    )
  }
  let listed = fn(profile) {
    let assert Some(told) =
      session_provider.asked_agent_offers(host, home, profile)
    list.map(told.models, fn(model) { model.value })
  }
  let #(open, ready) = profile("ready", [])
  assert listed(ready) == ["small", "large"]
  assert listed(ready) == ["small", "large"]
  assert agent_peer.methods(open) == ["initialize", "session/new"]
  let assert Some(agent) = ready.agent
  assert offers.read(home, "ready", agent.command) != None

  // An agent that wants a sign-in is left alone, and the picker lists what
  // the profile names by hand.
  let #(shut, guarded) = profile("guarded", [#("PEER_AUTH", "browser")])
  assert listed(guarded) == ["by-hand"]
  assert agent_peer.methods(shut) == ["initialize", "session/new"]

  // So is the list of an agent that has no model setting to report.
  let #(_, plain) = profile("plain", [#("PEER_PLAIN", "1")])
  assert listed(plain) == ["by-hand"]
}
