//// A session on an `acp` profile, with the real runtime, session actor,
//// store, python kernel and MCP route, and a Python peer for the agent.
//// It catches the wiring no unit sees: a turn that reaches albedo's own
//// model loop instead of the agent, rows committed out of order, an agent
//// started again each turn, history a new conversation is not given, a
//// restart that resumes what only the agent could continue, requests
//// outside a turn that reach the agent's stub instead of the fallback, an
//// event from outside that gets no recorded answer, and a switch to
//// another agent's profile that fails the turn it arrives in.
//// The listener's port and the kernel budget are VM-wide, so it runs in a
//// VM of its own.

import albedo/acp_client/bridge
import albedo/composition/extensions
import albedo/history/conversation
import albedo/http/http_agent_mcp
import albedo/lifecycle/host_install
import albedo/lifecycle/host_memory
import albedo/lifecycle/lifecycle
import albedo/runtime
import albedo/session
import albedo/session/command_state
import albedo/session/session_activity
import albedo/session/session_configuration as config
import albedo/session/session_fixture
import albedo/session/session_provider
import albedo/session/turn as queued
import albedo/storage/agent_conversations
import albedo/storage/mail
import albedo/support/agent_peer
import albedo/support/fresh_vm
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/support/turn_harness.{type Harness, Harness} as h
import albedo_env
import albedo_ext_acp
import albedo_file
import albedo_model as types
import albedo_property
import albedo_protect
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/hook
import albedo_sdk/input
import albedo_sdk/letter
import albedo_sdk/message_content
import albedo_sdk/profiles
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript
import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import mist
import sqlight

pub fn an_agent_profile_runs_its_turns_through_the_agent_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  let home = scratch.directory("albedo-agent-turn-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  fresh_vm.run("'albedo@session@agent_turn_test':isolated()", [
    #("ALBEDO_HOME", home),
    #("HOME", home),
  ])
}

/// What the fallback provider was asked: whether for a title, and for which
/// model.
type Asked =
  #(Bool, String)

/// An ordinary provider, which answers every request and reports it.
fn native(asked: Subject(Asked)) -> extension.Extension {
  let upstream =
    extension.Upstream(
      endpoint: "native",
      protocol: types.Responses,
      stream: fn(request, on_event) {
        let title = h.is_title(request)
        process.send(asked, #(title, request.model))
        let body = case title {
          True -> "A title"
          False -> "native answer"
        }
        let _ = on_event(types.TextDelta(0, 0, body))
        Ok(h.text_turn(body))
      },
      explain: fn(_) { None },
      account: fn() { None },
      cache_marks: fn(_) { [] },
      images: types.any_images,
      output: extension.NoCeiling,
      resolved_effort: None,
      model_info: None,
      count: None,
      files: None,
      keeps_threads: False,
    )
  extension.Extension(
    "native",
    "an ordinary provider for the agent turn test",
    [],
    [
      extension.ModelProviderPlugin(
        extension.chat_provider("native", fn(context) {
          case context.provider == "native" {
            True -> Some(Ok(upstream))
            False -> None
          }
        }),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// Hooks around a turn: a prompt naming BLOCK-zq is blocked, one naming
/// CONTEXT-zq gets context, and a reply naming hold-zq is held once. It
/// also records the answers of turns an outside event opened alone, as an
/// extension that delivers them would, and reports each to `answers`.
fn gate(answers: Subject(extension.ExternalAnswer)) -> extension.Extension {
  extension.Extension(
    "gate",
    "hooks for the agent turn test",
    [],
    [
      extension.hook_plugin(fn(_, event) {
        case event {
          hook.Prompted(text:, ..) ->
            case
              string.contains(text, "BLOCK-zq"),
              string.contains(text, "CONTEXT-zq")
            {
              True, _ -> hook.Verdict(..hook.proceed, block: Some("no"))
              _, True -> hook.Verdict(..hook.proceed, context: ["HOOKED-zq"])
              _, _ -> hook.proceed
            }
          hook.Stopping(reply:, held: 0, ..) ->
            case string.contains(reply, "hold-zq") {
              True -> hook.Verdict(..hook.proceed, context: ["GO-ON-zq"])
              False -> hook.proceed
            }
          _ -> hook.proceed
        }
      }),
      extension.ExternalAnswerPlugin(fn(_, answer) {
        process.send(answers, answer)
        Ok(Nil)
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn begin(
  host: runtime.Runtime,
  home: String,
  workspace: String,
  id: String,
  profile: String,
  model: String,
  effort: option.Option(String),
) -> Harness {
  let info =
    session_info.Info(
      id,
      "agent turn",
      workspace,
      profile,
      model,
      types.Responses,
      session_info.Idle,
      None,
      effort,
      None,
      False,
      None,
      None,
      None,
    )
  let assert Ok(_) = conversation.create(runtime.ledger(host), info)
  let assert Ok(worker) = session.start(host, info, home)
  Harness(host, home, workspace, id, process.new_subject(), worker)
}

/// Waits for the turn `text` opens to end. It prints as it waits, since the
/// VM that started this one gives up on a silent one.
fn turn(harness: Harness, text: String) -> Nil {
  let _ = h.say(harness, text)
  rest(harness, 1200)
  io.println("turn done: " <> text)
}

fn rest(harness: Harness, tries: Int) -> Nil {
  case h.session_summary(harness).status.phase, tries {
    session_activity.Idle, _ -> Nil
    _, 0 -> panic as "the session did not come to rest"
    _, _ -> {
      case tries % 50 {
        0 -> io.println("waiting")
        _ -> Nil
      }
      // nolint: albedo_test_sleep -- Polling helper: the session summary is read until the session rests.
      process.sleep(100)
      rest(harness, tries - 1)
    }
  }
}

fn stage(harness: Harness) -> session_info.Stage {
  let assert Ok(info) =
    history.get(storage.host(runtime.ledger(harness.host)), harness.id)
  info.stage
}

/// The text blocks of each prompt the peer was sent, oldest first.
fn prompts(peer: String) -> List(List(String)) {
  agent_peer.heard(peer)
  |> list.filter(fn(message) { message.0 == "session/prompt" })
  |> list.map(fn(message) {
    let assert Ok(blocks) =
      decode.run(
        message.1,
        decode.at(
          ["prompt"],
          decode.list(decode.optionally_at(["text"], "", decode.string)),
        ),
      )
    blocks
  })
}

/// The text of each tool result the peer read, oldest first.
fn results(peer: String) -> List(String) {
  agent_peer.heard(peer)
  |> list.filter(fn(message) { message.0 == "test/result" })
  |> list.map(fn(message) {
    let assert Ok(text) =
      decode.run(message.1, decode.at(["text"], decode.string))
    text
  })
}

/// Whether the peer logs `method` more than `before` times within `tries`
/// short waits: it reads a message once it has finished the prompt it was
/// answering.
fn heard_more(peer: String, method: String, before: Int, tries: Int) -> Bool {
  case count(peer, method) > before, tries {
    True, _ -> True
    False, 0 -> False
    False, _ -> {
      // nolint: albedo_test_sleep -- Polling helper: the peer's request log is read, which sends no event.
      process.sleep(20)
      heard_more(peer, method, before, tries - 1)
    }
  }
}

fn count(peer: String, method: String) -> Int {
  list.count(agent_peer.methods(peer), fn(heard) { heard == method })
}

fn said(entry_input: types.Input) -> String {
  message_content.visible_assistant_text(entry_input) |> option.unwrap("")
}

fn configure(harness: Harness, profile: String, model: String) -> Nil {
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  let current = captured.configuration
  let assert Ok(_) =
    session.change_configuration(
      harness.session,
      config.Version(current.revision, current.family.revision),
      config.Patch(
        name: None,
        provider_profile: Some(profile),
        model: Some(model),
        effort: None,
        tier: None,
        fast: None,
        cyber_access: None,
        context_window: None,
        pinned: None,
        archived: None,
        pin_before: None,
        selection: config.SelectionPatch(None, None, None, None),
        catalog_revision: None,
        prompts: None,
        assistant_name: None,
        live_output: None,
      ),
      None,
    )
  Nil
}

/// Drops the session's reasoning effort, which the plain profile's model
/// does not take.
fn calm(harness: Harness) -> Nil {
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  let current = captured.configuration
  let assert Ok(_) =
    session.change_configuration(
      harness.session,
      config.Version(current.revision, current.family.revision),
      config.Patch(
        name: None,
        provider_profile: None,
        model: None,
        effort: Some(None),
        tier: None,
        fast: None,
        cyber_access: None,
        context_window: None,
        pinned: None,
        archived: None,
        pin_before: None,
        selection: config.SelectionPatch(None, None, None, None),
        catalog_revision: None,
        prompts: None,
        assistant_name: None,
        live_output: None,
      ),
      None,
    )
  Nil
}

fn profile(fields: List(#(String, json.Json))) -> json.Json {
  json.object([#("protocol", json.string("responses")), ..fields])
}

/// Runs in the VM `an_agent_profile_runs_its_turns_through_the_agent_test_`
/// starts.
pub fn isolated() -> Nil {
  host_install.install()
  let home = albedo_env.get("ALBEDO_HOME")
  let workspace = scratch.directory("albedo-agent-workspace-")
  let peer = scratch.directory("albedo-agent-peer-")
  host_memory.set_kernel_budget(256 * 1024)
  let assert Ok(Nil) = albedo_file.ensure_directory(home <> "/kernels")
  let launch = agent_peer.launch(peer, [])
  let second = scratch.directory("albedo-agent-peer-")
  let other = agent_peer.launch(second, [])
  let config =
    json.object([
      #("active", json.string("agent")),
      #(
        "providers",
        json.object([
          #(
            "agent",
            profile([
              #("extension", json.string("acp")),
              #("model", json.string("small")),
              #(
                "agent",
                json.object([
                  #(
                    "command",
                    json.array(
                      [launch.executable, ..launch.arguments],
                      json.string,
                    ),
                  ),
                  #(
                    "env",
                    json.object([
                      #("PEER_DIR", json.string(peer)),
                      #("PEER_RESUMES", json.string("1")),
                    ]),
                  ),
                  #("models", json.array(["small", "large"], json.string)),
                  #("fallback", json.string("plain")),
                ]),
              ),
            ]),
          ),
          #(
            "other",
            profile([
              #("extension", json.string("acp")),
              #("model", json.string("small")),
              #(
                "agent",
                json.object([
                  #(
                    "command",
                    json.array(
                      [other.executable, ..other.arguments],
                      json.string,
                    ),
                  ),
                  #("env", json.object([#("PEER_DIR", json.string(second))])),
                ]),
              ),
            ]),
          ),
          #(
            "plain",
            profile([
              #("extension", json.string("native")),
              #("model", json.string("plain-model")),
            ]),
          ),
        ]),
      ),
    ])
  let assert Ok(Nil) =
    albedo_file.write_private(
      home <> "/config.json",
      bit_array.from_string(json.to_string(config)),
    )
  let asked = process.new_subject()
  let answers = process.new_subject()
  let installed = [native(asked), albedo_ext_acp.extension(), gate(answers)]
  let assert Ok(host) =
    runtime.start_with_config(
      home <> "/albedo.db",
      extensions.Config(installed, ["native", "acp", "gate"]),
    )
  session_fixture.initialise(host)
  let ledger = runtime.ledger(host)
  let assert Ok(port) = lifecycle.free_port()
  let assert Ok(_) =
    mist.new(http_agent_mcp.route)
    |> mist.bind("127.0.0.1")
    |> mist.port(port)
    |> mist.start
  bridge.publish(port)

  // Before any conversation the profile offers the models it lists, with
  // nothing known of their levels. A profile no agent runs offers nothing.
  let assert Ok(saved) = profiles.named(home, "agent")
  let assert Ok(plain) = profiles.named(home, "plain")
  let assert Some(listed) = session_provider.agent_offers(host, home, saved)
  assert list.map(listed.models, fn(model) { model.value })
    == ["small", "large"]
  assert listed.levels == dict.new()
  assert session_provider.agent_offers(host, home, plain) == None

  // A turn goes to the agent, whose python call runs in the session's
  // kernel, and its rows land in the order they happened.
  let a = begin(host, home, workspace, "a", "agent", "large", Some("high"))
  turn(a, "python print(6*7)")
  // The turn's conversation taught the profile what its agent offers.
  let assert Some(learned) = session_provider.agent_offers(host, home, saved)
  assert list.map(learned.models, fn(model) { model.value })
    == ["small", "large"]
  assert dict.get(learned.levels, "large") == Ok(["low", "high"])
  let assert [
    types.User("python print(6*7)"),
    types.Replay(_) as called,
    types.ToolOutput(_, output, _),
    answer,
  ] = list.map(h.transcript(a), fn(entry) { entry.input })
  let assert [types.ToolCall(_, "python", _)] = message_content.calls(called)
  assert string.contains(output, "42")
  assert said(answer) == "it printed 42"
  assert stage(a) == session_info.Idle
  // The agent was started once, held to the session's model and effort, and
  // told albedo's instructions ahead of the prompt, since it takes no
  // system prompt. A new session has no earlier conversation to give.
  assert agent_peer.methods(peer)
    == [
      "initialize",
      "session/new",
      "session/set_config_option",
      "session/set_config_option",
      "session/prompt",
      "test/result",
    ]
  let assert [[instructions, "python print(6*7)"]] = prompts(peer)
  assert string.contains(instructions, "MCP tool `python`")
  let assert Ok(Some(kept)) = agent_conversations.load(ledger, "a")
  assert kept.profile == "agent"
  // The prompt is one provider request of the turn, with the agent's tokens
  // and no price, attached to the answer it produced. The conversation is
  // saved as holding the transcript through the turn's last row.
  assert store_fixture.read(
      ledger,
      "SELECT kind, profile, input_tokens, output_tokens, cost IS NULL, seq IS NOT NULL FROM provider_requests WHERE session=? AND kind='turn'",
      [sqlight.text("a")],
      {
        use kind <- decode.field(0, decode.string)
        use profile <- decode.field(1, decode.string)
        use input <- decode.field(2, decode.int)
        use output <- decode.field(3, decode.int)
        use free <- decode.field(4, decode.int)
        use attached <- decode.field(5, decode.int)
        decode.success(#(kind, profile, input, output, free, attached))
      },
    )
    == Ok([#("turn", "agent", 15, 2, 1, 1)])
  let assert Ok(boundary) = conversation.committed_snapshot(ledger, "a")
  assert read_through(ledger, "a", 100) == Some(boundary.upper)

  // The next turn is one more prompt in the same conversation.
  turn(a, "hello")
  let assert Ok(last) = list.last(h.transcript(a))
  assert said(last.input) == "heard hello"
  let assert [_, ["hello"]] = prompts(peer)
  assert count(peer, "session/new") == 1

  // The summary of what a rewind would remove is written by the agent, in a
  // conversation of its own that holds only those rows and has no python
  // tool. The session's conversation is not asked, and nothing is removed.
  let assert Ok(sources) = conversation.load_sources(ledger, "a")
  let assert Ok(greeting) =
    list.find(sources, fn(row) { row.entry.input == types.User("hello") })
  let assert Ok(newest) = list.last(sources)
  assert session.summarize_tail(
      a.session,
      greeting.source.seq,
      Some("keep the greeting"),
    )
    == Ok(#("SUMMARY-zq", newest.source.seq))
  rest(a, 1200)
  let assert [#("session/new", aside)] =
    agent_peer.heard(peer)
    |> list.filter(fn(message) { message.0 == "session/new" })
    |> list.drop(1)
  assert decode.run(
      aside,
      decode.at(["mcpServers"], decode.list(decode.dynamic)),
    )
    == Ok([])
  let assert Ok([branch]) = list.last(prompts(peer))
  assert string.contains(branch, "abandoned branch")
  assert string.contains(branch, "keep the greeting")
  assert string.contains(branch, "heard hello")
  assert !string.contains(branch, "print(6*7)")
  assert list.length(h.transcript(a)) == list.length(sources)
  io.println("summarized a branch")

  // A note that arrives while a python call runs joins the turn. The agent
  // reads it with the call's result, and is sent no prompt for it.
  let _ = h.say(a, "python await asyncio.sleep(2); print(7)")
  // nolint: albedo_test_sleep -- Timing fixture: the agent's 2 s cell sends nothing to wait on; this lands the note inside it.
  process.sleep(400)
  let _ = h.say_from(a, "NOTE-zq", queued.Note("daemon"))
  rest(a, 1200)
  let assert Ok(last) = list.last(h.transcript(a))
  assert said(last.input) == "it printed 7"
  assert list.length(prompts(peer)) == 4
  let assert Ok(carried) = list.last(results(peer))
  assert string.contains(carried, "NOTE-zq")
  assert list.any(h.transcript(a), fn(entry) {
    case entry.input {
      types.User(text) -> string.contains(text, "NOTE-zq")
      _ -> False
    }
  })
  io.println("rode along")

  // An event from outside that opens a turn alone is answered with the
  // agent's reply, recorded as the turn ends. A person's own turn records
  // none.
  assert process.receive(answers, 0) == Error(Nil)
  let assert Ok(True) =
    mail.post_input(
      ledger,
      input.Input(
        "a",
        input.Outside("outside"),
        letter.Event,
        "EVENT-zq",
        "EVENT-zq",
        letter.Alone,
        input.Once("letter-zq"),
      ),
    )
  let assert Ok(extension.ExternalAnswer("a", "letter-zq", reply)) =
    process.receive(answers, 60_000)
  assert string.starts_with(reply, "heard ")
    && string.contains(reply, "EVENT-zq")
  rest(a, 1200)
  io.println("answered an event")

  // A cell that ends the turn (`end_turn()`) ends it: the agent is cancelled
  // as it reads the cell's result, and what it says after is not stored.
  turn(a, "python await end_turn()")
  let assert Ok(last) = list.last(h.transcript(a))
  let assert types.ToolOutput(..) = last.input
  assert stage(a) == session_info.Idle
  assert heard_more(peer, "session/cancel", 0, 100)
  io.println("ended quietly")

  // Output of another cell of the step is read first, whichever ran first,
  // so the agent goes on. That holds for an agent that starts a step's cells
  // together, as `omp` does, and for one that runs them in turn.
  list.each(
    [
      "together print('0 failed') ;; await end_turn()",
      "together await end_turn() ;; print('0 failed')",
      "together await end_turn() ;; raise ValueError('no table')",
      "in turn print('0 failed') ;; await end_turn()",
      "listed await end_turn() ;; print('0 failed')",
    ],
    fn(cells) {
      let cancelled = count(peer, "session/cancel")
      turn(a, cells)
      let assert Ok(last) = list.last(h.transcript(a))
      assert #(cells, said(last.input)) == #(cells, "read 2 results")
      assert count(peer, "session/cancel") == cancelled
    },
  )
  // A silent cell beside it runs, and the turn ends. So does a turn whose
  // output was read in an earlier step.
  list.each(
    [
      "together await end_turn() ;; kept = 41",
      "together kept += 1 ;; await end_turn()",
      "steps print('0 failed') ;; await end_turn()",
    ],
    fn(cells) {
      let cancelled = count(peer, "session/cancel")
      turn(a, cells)
      let assert Ok(last) = list.last(h.transcript(a))
      assert #(cells, said(last.input)) == #(cells, "")
      assert heard_more(peer, "session/cancel", cancelled, 100)
    },
  )
  turn(a, "python print(kept)")
  let assert Ok(last) = list.last(h.transcript(a))
  assert said(last.input) == "it printed 42"
  io.println("read a step's cells")

  // The hooks around a turn are asked for an agent's turn too. A blocked
  // prompt stays in the transcript and never reaches the agent.
  let sent = list.length(prompts(peer))
  turn(a, "BLOCK-zq")
  assert list.length(prompts(peer)) == sent
  let assert Ok(last) = list.last(h.transcript(a))
  assert last.input == types.User("BLOCK-zq")
  // What a hook adds to a prompt is read right after it.
  // The agent reads the blocked message too, as something the session
  // recorded since its last turn: it stays in the transcript.
  turn(a, "CONTEXT-zq")
  let assert Ok([blocked, "CONTEXT-zq", added]) = list.last(prompts(peer))
  assert string.contains(blocked, "BLOCK-zq")
  assert string.contains(added, "HOOKED-zq")
  // A hook that holds the turn as it would end gets it one more prompt.
  turn(a, "hold-zq")
  let assert [["hold-zq"], [held]] = list.drop(prompts(peer), sent + 1)
  assert string.contains(held, "GO-ON-zq")
  let assert Ok(last) = list.last(h.transcript(a))
  assert string.contains(said(last.input), "GO-ON-zq")
  io.println("hooked")

  // A model switch a parent queues while a call runs applies where a model's
  // next request would be built: the agent is set to it before it reads the
  // call's result, and reads the session's note of the switch with it.
  let sets = count(peer, "session/set_config_option")
  let _ = h.say(a, "python await asyncio.sleep(2); print(8)")
  // nolint: albedo_test_sleep -- Timing fixture: the agent's 2 s cell sends nothing to wait on; this lands the switch inside it.
  process.sleep(400)
  assert session.switch_model(a.session, "tester", "agent", "small", None)
    == Ok(True)
  rest(a, 1200)
  assert heard_more(peer, "session/set_config_option", sets, 100)
  let assert Ok(#("session/set_config_option", set)) =
    list.last(agent_peer.heard(peer))
  assert decode.run(set, decode.at(["value"], decode.string)) == Ok("small")
  let assert Ok(carried) = list.last(results(peer))
  assert string.contains(carried, "switched this session")
  let assert Ok(last) = list.last(h.transcript(a))
  assert said(last.input) == "it printed 8"
  io.println("switched")

  // What the session records while the agent rests reaches the agent with
  // its next turn, ahead of the turn's own words, and only once. Here it
  // is the note of a switch made while the session was idle.
  assert session.switch_model(a.session, "tester", "agent", "large", None)
    == Ok(False)
  turn(a, "after the switch")
  let assert Ok([since, "after the switch"]) = list.last(prompts(peer))
  // The agent was set to the model of the first switch while it was busy,
  // and nobody read its answer. This turn sets the model again, so the
  // agent runs on what the session says.
  let assert Ok(#("session/set_config_option", set)) =
    agent_peer.heard(peer)
    |> list.filter(fn(message) { message.0 == "session/set_config_option" })
    |> list.last
  assert decode.run(set, decode.at(["value"], decode.string)) == Ok("large")
  assert string.contains(since, "since-your-last-turn")
  assert string.contains(since, "agent/small to agent/large")
  assert !string.contains(since, "it printed 8")
  turn(a, "once more")
  assert list.last(prompts(peer)) == Ok(["once more"])
  io.println("told since")

  // A request outside a turn goes to the fallback profile, as its model.
  let _ = session.generate_title(a.session)
  assert titled(asked) == "plain-model"
  io.println("titled")

  // A daemon restart that finds the turn unfinished leaves it interrupted:
  // nothing is sent to the agent, and nothing runs in its stead.
  session.close(a.session)
  let assert Ok(Nil) =
    store_fixture.write(ledger, "UPDATE sessions SET stage='tool' WHERE id=?", [
      sqlight.text("a"),
    ])
  let sent = list.length(prompts(peer))
  let a = h.reopen(a)
  rest(a, 1200)
  assert stage(a) == session_info.Interrupted
  assert list.length(prompts(peer)) == sent
  assert native_turns(asked, 0) == 0
  // The session's next turn resumes the conversation in a new agent process.
  turn(a, "again")
  assert list.drop(prompts(peer), sent) == [["again"]]
  assert count(peer, "session/resume") == 1
  assert count(peer, "session/new") == 2
  io.println("restarted")

  // The model's own choice of effort waits for the turn's end too: the agent
  // reads its settings as a turn opens.
  let _ = h.say(a, "python await asyncio.sleep(2); print(4)")
  // nolint: albedo_test_sleep -- Timing fixture: the agent's 2 s cell sends nothing to wait on; this lands the choice inside it.
  process.sleep(400)
  let assert Ok(chosen) =
    command_state.context(a.id).state(command.EffortSelect(
      "default",
      command.ModelCall,
    ))
  assert string.contains(
    json.to_string(command.result_json(chosen)),
    "applies when this turn ends",
  )
  rest(a, 1200)
  let assert Ok(carried) = list.last(results(peer))
  assert !string.contains(carried, "set your effort")
  let assert Ok(transcript.Entry(input: types.User(note), ..)) =
    list.last(h.transcript(a))
  assert string.contains(note, "You set your effort to default")
  io.println("chose effort")

  // A switch to another agent's profile that arrives mid-turn waits for the
  // turn's end: the agent that began the turn finishes it, and the next
  // turn opens a conversation with the other agent from the transcript.
  let _ = h.say(a, "python await asyncio.sleep(2); print(5)")
  // nolint: albedo_test_sleep -- Timing fixture: the agent's 2 s cell sends nothing to wait on; this lands the switch inside it.
  process.sleep(400)
  assert session.switch_model(a.session, "tester", "other", "small", None)
    == Ok(True)
  rest(a, 1200)
  assert stage(a) == session_info.Idle
  let assert Ok(carried) = list.last(results(peer))
  assert !string.contains(carried, "switched this session")
  let assert [types.User(note), finished, ..] =
    list.reverse(h.transcript(a)) |> list.map(fn(entry) { entry.input })
  assert said(finished) == "it printed 5"
  assert string.contains(note, "from agent/large to other/small")
  assert agent_peer.methods(second) == []
  turn(a, "over there")
  let assert [[_, earlier, "over there"]] = prompts(second)
  assert string.contains(earlier, "it printed 5")
  assert string.contains(earlier, "from agent/large to other/small")
  let assert Ok(last) = list.last(h.transcript(a))
  assert said(last.input) == "heard over there"
  io.println("switched agents between turns")

  // A switch that takes the session off the agent mid-turn ends the agent's
  // part there: the call's result is stored, the agent is stopped, and the
  // model the session now runs on finishes the turn.
  calm(a)
  let _ = h.say(a, "python await asyncio.sleep(2); print(9)")
  // nolint: albedo_test_sleep -- Timing fixture: the agent's 2 s cell sends nothing to wait on; this lands the switch inside it.
  process.sleep(400)
  assert session.switch_model(a.session, "tester", "plain", "plain-model", None)
    == Ok(True)
  rest(a, 1200)
  let assert Ok(last) = list.last(h.transcript(a))
  assert said(last.input) == "native answer"
  assert list.any(h.transcript(a), fn(entry) {
    case entry.input {
      types.ToolOutput(_, output, _) ->
        string.contains(output, "\"output\":\"9")
      _ -> False
    }
  })
  assert agent_conversations.load(ledger, "a") == Ok(None)
  assert native_turns(asked, 0) == 1
  io.println("left")

  // A session that already has history gives it to the conversation the
  // agent opens, ahead of the first prompt.
  let b = begin(host, home, workspace, "b", "plain", "plain-model", None)
  turn(b, "first")
  configure(b, "agent", "small")
  turn(b, "second")
  let assert Ok([_, earlier, "second"]) = list.last(prompts(peer))
  assert string.contains(earlier, "earlier-conversation")
  assert string.contains(earlier, "first")
  assert string.contains(earlier, "native answer")
  assert !string.contains(earlier, "second")
  assert count(peer, "session/new") == 3
  // A profile change ends the agent's conversation: turns another profile
  // ran are not in it, so coming back opens a new one from the transcript.
  configure(b, "plain", "plain-model")
  assert agent_conversations.load(ledger, "b") == Ok(None)
  configure(b, "agent", "small")
  turn(b, "third")
  let assert Ok([_, earlier, "third"]) = list.last(prompts(peer))
  assert string.contains(earlier, "heard second")
  assert count(peer, "session/new") == 4

  session.close(a.session)
  session.close(b.session)
  runtime.stop(host)
  list.each([workspace, peer, second], scratch.cleanup)
}

/// How far the session's saved conversation read, once a turn's end reached
/// the store: the keeper saves it after the turn's worker is done.
fn read_through(
  ledger: store.Store,
  session: String,
  tries: Int,
) -> option.Option(Int) {
  case agent_conversations.load(ledger, session), tries {
    Ok(Some(agent_conversations.Conversation(through: Some(through), ..))), _ ->
      Some(through)
    _, 0 -> None
    _, _ -> {
      // nolint: albedo_test_sleep -- Polling helper: the stored conversation row is read until it records how far it read.
      process.sleep(20)
      read_through(ledger, session, tries - 1)
    }
  }
}

/// The model the next title request named.
fn titled(asked: Subject(Asked)) -> String {
  case process.receive(asked, 30_000) {
    Ok(#(True, model)) -> model
    Ok(#(False, _)) -> titled(asked)
    Error(Nil) -> panic as "no title was asked for"
  }
}

/// How many requests that are not for a title wait in `asked`.
fn native_turns(asked: Subject(Asked), seen: Int) -> Int {
  case process.receive(asked, 0) {
    Ok(#(False, _)) -> native_turns(asked, seen + 1)
    Ok(#(True, _)) -> native_turns(asked, seen)
    Error(Nil) -> seen
  }
}
