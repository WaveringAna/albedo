//// Compaction of a session an external agent runs, with the real runtime,
//// session actor, store and MCP route, a Python peer for the agent, and a
//// compaction strategy this test controls. The agent's conversation is
//// what holds the history, so a fold has to end in a new conversation that
//// starts from it. It catches: a fold that is never due because the
//// agent's own report of its conversation is not read; a summary asked of
//// albedo's model instead of the agent; a fold saved while the agent goes
//// on in the conversation that still holds the folded turns; a new
//// conversation given neither the summary nor the rows kept after it; a
//// failed summary that loses the conversation, that is not asked a second
//// time, or that is asked again at every turn while the conversation has
//// not grown; `/compact` refused or leaving the old conversation in use;
//// hooks around the fold not asked.
//// The listener's port is VM-wide, so it runs in a VM of its own.

import albedo/acp_client/bridge
import albedo/composition/extensions
import albedo/history/conversation
import albedo/http/http_agent_mcp
import albedo/lifecycle/host_install
import albedo/lifecycle/host_memory
import albedo/lifecycle/lifecycle
import albedo/observation/context_snapshot
import albedo/runtime
import albedo/session
import albedo/session/session_activity
import albedo/session/session_configuration as config
import albedo/session/session_fixture
import albedo/storage/agent_conversations
import albedo/support/agent_peer
import albedo/support/fresh_vm
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/support/turn_harness.{type Harness, Harness} as h
import albedo/usage/usage
import albedo_env
import albedo_ext_acp
import albedo_file
import albedo_model as types
import albedo_model/size
import albedo_property
import albedo_protect
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/session_info
import albedo_sdk/store
import gleam/bit_array
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import mist
import sqlight

pub fn an_agent_session_compacts_into_a_new_conversation_test_() -> albedo_property.Timed {
  use <- albedo_property.within(300)
  let home = scratch.directory("albedo-agent-compaction-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  fresh_vm.run("'albedo@session@agent_compaction_test':isolated()", [
    #("ALBEDO_HOME", home),
    #("HOME", home),
  ])
}

/// What the strategy saved for a session: its summary, and how many rows
/// of the history it stands for.
type Saved =
  #(String, Int)

type Ask {
  Save(session: String, saved: Saved)
  Load(session: String, reply: Subject(Option(Saved)))
}

/// Keeps the strategy's folds for the test, as its own storage would.
fn keep(saved: List(#(String, Saved)), asks: Subject(Ask)) -> Nil {
  case process.receive_forever(asks) {
    Save(session, fold) -> keep(list.key_set(saved, session, fold), asks)
    Load(session, reply) -> {
      process.send(reply, list.key_find(saved, session) |> option.from_result)
      keep(saved, asks)
    }
  }
}

fn kept() -> Subject(Ask) {
  let ready = process.new_subject()
  process.spawn_unlinked(fn() {
    let asks = process.new_subject()
    process.send(ready, asks)
    keep([], asks)
  })
  process.receive_forever(ready)
}

fn loaded(asks: Subject(Ask), session: String) -> Option(Saved) {
  process.call(asks, 5000, Load(session, _))
}

/// A strategy that folds everything but the last two rows into one
/// summary, once the request reaches half its window. It asks for the
/// summary at the end of the request when it may, and of the rows alone
/// when it may not.
fn folding(asks: Subject(Ask)) -> extension.Extension {
  let shown = fn(saved: Option(Saved), history: List(compaction.Row)) {
    case saved {
      Some(#(summary, cut)) -> [
        row.wrote(types.User("FOLD-zq " <> summary)),
        ..list.drop(history, cut)
      ]
      None -> history
    }
  }
  let strategy =
    compaction.Strategy(
      "folding",
      fn(context: compaction.Context, history) {
        let saved = loaded(asks, context.session)
        let inputs = shown(saved, history)
        let total = context.sizing.request(inputs)
        let window =
          compaction.effective_window(None, context, history)
          |> option.map(fn(capacity) { capacity.tokens })
        Ok(
          compaction.View(
            inputs,
            Some(compaction.Observation(
              strategy: "folding",
              status: "not_needed",
              source: "before handoff: " <> size.describe_total(total),
              history_source: "test",
              trigger_tokens: option.map(window, fn(tokens) { tokens / 2 }),
              input_limit_tokens: window,
              size: Some(total),
              before_items: Some(list.length(history)),
              after_items: Some(list.length(inputs)),
            )),
            compaction.triggered(False, size.total_tokens(total), window, 50),
            case saved {
              Some(_) -> 1
              None -> 0
            },
          ),
        )
      },
      fn(context: compaction.Context, history) {
        let cut = int.max(0, list.length(history) - 2)
        let asked =
          context.summarize(compaction.SummaryRequest(
            context.model,
            None,
            case context.current {
              Some(_) -> []
              None -> list.take(history, cut)
            },
            1000,
            "Write a summary of the conversation so far.",
            context.current,
            compaction.HistorySummary,
          ))
        case asked {
          Ok(summary) -> {
            process.send(asks, Save(context.session, #(summary.text, cut)))
            Ok(True)
          }
          Error(error) -> Error(error.reason)
        }
      },
      False,
      compaction.no_horizon,
    )
  extension.Extension(
    "folding",
    "a compaction strategy for the agent compaction test",
    [],
    [
      extension.CompactionPlugin(strategy),
      extension.hook_plugin(fn(_, event) {
        case event {
          hook.PreCompact(trigger:, ..) ->
            io.println("hook: before " <> hook.compaction_trigger(trigger))
          hook.PostCompact(trigger:, ..) ->
            io.println("hook: after " <> hook.compaction_trigger(trigger))
          _ -> Nil
        }
        hook.proceed
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// An ordinary provider for the turns a session ran before its agent.
fn native() -> extension.Extension {
  let upstream =
    extension.Upstream(
      endpoint: "native",
      protocol: types.Responses,
      stream: fn(request, on_event) {
        let body = case h.is_title(request) {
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
    "an ordinary provider for the agent compaction test",
    [],
    [
      extension.ModelProviderPlugin(
        extension.ModelProvider(
          ..extension.blank_provider("native"),
          resolve: Some(fn(context: extension.ModelContext) {
            case context.provider == "native" {
              True -> Some(Ok(upstream))
              False -> None
            }
          }),
        ),
      ),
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
) -> Harness {
  let info =
    session_info.Info(
      id,
      "agent compaction",
      workspace,
      profile,
      model,
      types.Responses,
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

/// Whether the inspector shows `wanted` as the request's size while the
/// session's turn is still running.
fn running_size(harness: Harness, wanted: size.Total, tries: Int) -> Bool {
  let assert Ok(inspected) = session.prepared_context(harness.session, None)
  let shown = context_snapshot.request_size(inspected) == Some(wanted)
  case h.session_summary(harness).status.phase, shown, tries {
    session_activity.Idle, _, _ | _, False, 0 -> False
    _, True, _ -> True
    _, False, _ -> {
      // nolint: albedo_test_sleep -- Polling helper: the prepared context is read until it shows the agent's size.
      process.sleep(50)
      running_size(harness, wanted, tries - 1)
    }
  }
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

/// Each prompt the peer was sent, oldest first: the conversation it went
/// to, and its text blocks.
fn prompts(peer: String) -> List(#(String, List(String))) {
  agent_peer.heard(peer)
  |> list.filter(fn(message) { message.0 == "session/prompt" })
  |> list.map(fn(message) {
    let assert Ok(prompt) =
      decode.run(message.1, {
        use conversation <- decode.field("sessionId", decode.string)
        use blocks <- decode.field(
          "prompt",
          decode.list(decode.optionally_at(["text"], "", decode.string)),
        )
        decode.success(#(conversation, blocks))
      })
    prompt
  })
}

/// How many prompts asked the peer for a summary.
fn asked_summaries(peer: String) -> Int {
  list.count(prompts(peer), fn(prompt) {
    list.any(prompt.1, string.contains(_, "Write a summary"))
  })
}

/// How many MCP servers each conversation the peer opened was given.
fn opened(peer: String) -> List(Int) {
  agent_peer.heard(peer)
  |> list.filter(fn(message) { message.0 == "session/new" })
  |> list.map(fn(message) {
    let assert Ok(servers) =
      decode.run(
        message.1,
        decode.at(["mcpServers"], decode.list(decode.dynamic)),
      )
    list.length(servers)
  })
}

/// The session's saved conversation id, once `settled` holds for it: the
/// keeper saves and forgets after the run that asked is done.
fn saved(
  ledger: store.Store,
  session: String,
  settled: fn(Option(String)) -> Bool,
  tries: Int,
) -> Option(String) {
  let assert Ok(row) = agent_conversations.load(ledger, session)
  let id = option.map(row, fn(row) { row.id })
  case settled(id), tries {
    True, _ | _, 0 -> id
    False, _ -> {
      // nolint: albedo_test_sleep -- Polling helper: the stored conversation row is read until it settles.
      process.sleep(20)
      saved(ledger, session, settled, tries - 1)
    }
  }
}

fn summaries(ledger: store.Store, session: String) -> Int {
  let assert Ok([count]) =
    store_fixture.read(
      ledger,
      "SELECT count(*) FROM provider_requests WHERE session=? AND kind='summarizer' AND profile='agent' AND cost IS NULL",
      [sqlight.text(session)],
      decode.field(0, decode.int, decode.success),
    )
  count
}

fn configure(
  harness: Harness,
  profile: Option(String),
  model: Option(String),
  window: Option(Int),
) -> Nil {
  let assert Ok(captured) =
    conversation.capture(runtime.ledger(harness.host), harness.id)
  let current = captured.configuration
  let assert Ok(_) =
    session.change_configuration(
      harness.session,
      config.Version(current.revision, current.family.revision),
      config.Patch(
        name: None,
        provider_profile: profile,
        model:,
        effort: None,
        tier: None,
        fast: None,
        cyber_access: None,
        context_window: option.map(window, Some),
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

/// Runs in the VM `an_agent_session_compacts_into_a_new_conversation_test_`
/// starts.
pub fn isolated() -> Nil {
  host_install.install()
  let home = albedo_env.get("ALBEDO_HOME")
  let workspace = scratch.directory("albedo-agent-workspace-")
  let peer = scratch.directory("albedo-agent-peer-")
  host_memory.set_kernel_budget(256 * 1024)
  let assert Ok(Nil) = albedo_file.ensure_directory(home <> "/kernels")
  let launch = agent_peer.launch(peer, [])
  // The peer reports each conversation 40,000 tokens fuller per prompt, in
  // a window of 200,000: the strategy's trigger is half of that.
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
                      #("PEER_USED_STEP", json.string("40000")),
                      #("PEER_WINDOW", json.string("200000")),
                    ]),
                  ),
                  #("models", json.array(["small", "large"], json.string)),
                  #("fallback", json.string("plain")),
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
  let folds = kept()
  let installed = [native(), albedo_ext_acp.extension(), folding(folds)]
  let assert Ok(host) =
    runtime.start_with_config(
      home <> "/albedo.db",
      extensions.Config(installed, ["native", "acp", "folding"]),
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

  // Three turns fill the agent's conversation past the trigger. Nothing
  // folds while they run: the report that crosses it arrives with the
  // third, and a fold waits for a turn's start.
  let a = begin(host, home, workspace, "a", "agent", "small")
  turn(a, "FACT1-zq")
  turn(a, "FACT2-zq")
  turn(a, "TAIL-zq")
  assert opened(peer) == [1]
  assert loaded(folds, "a") == None
  // The context inspector shows the conversation at the size the agent
  // reports for it.
  let assert Ok(inspected) = session.prepared_context(a.session, None)
  assert context_snapshot.request_size(inspected)
    == Some(size.Total(120_000, False, 0, None))
  io.println("filled")

  // A summary the agent fails to write is asked for once more, and a fold
  // that fails leaves everything as it was: the turn runs in the
  // conversation that holds the history. From here a prompt fills the
  // conversation by only 1,000 tokens.
  let assert Ok(Nil) =
    albedo_file.write(peer <> "/fail-summary", bit_array.from_string("x"))
  let assert Ok(Nil) =
    albedo_file.write(peer <> "/used-step", bit_array.from_string("1000"))
  turn(a, "NOW-zq")
  assert opened(peer) == [1]
  assert loaded(folds, "a") == None
  assert asked_summaries(peer) == 2
  let assert Ok(#("conv-1", ["NOW-zq"])) = list.last(prompts(peer))
  assert saved(ledger, "a", fn(id) { id == Some("conv-1") }, 100)
    == Some("conv-1")
  io.println("summary failed, conversation kept")

  // The fold is still due, and is not tried while the conversation has
  // barely grown since it failed: no summary is asked for.
  turn(a, "STILL-zq")
  assert asked_summaries(peer) == 2
  assert list.last(prompts(peer)) == Ok(#("conv-1", ["STILL-zq"]))
  albedo_file.delete(peer <> "/fail-summary")
  albedo_file.delete(peer <> "/used-step")
  turn(a, "GROWN-zq")
  assert asked_summaries(peer) == 2
  assert opened(peer) == [1]
  io.println("not tried again until the conversation grew")

  // That turn filled the conversation by 40,000 tokens, so the next one
  // tries the fold. The agent refuses the summary once and writes it when
  // asked again, as the last prompt of the conversation that holds the
  // turns. The fold is saved, and the turn runs in a new conversation that
  // starts from the fold: the summary, the rows kept after it, then the
  // turn's own words.
  let assert Ok(Nil) =
    albedo_file.write(peer <> "/fail-summary-once", bit_array.from_string("x"))
  turn(a, "AGAIN-zq")
  assert opened(peer) == [1, 1]
  assert asked_summaries(peer) == 4
  let assert Some(#("SUMMARY-zq", _)) = loaded(folds, "a")
  let assert [#("conv-1", [asked]), #("conv-2", [_, earlier, "AGAIN-zq"])] =
    list.reverse(prompts(peer)) |> list.take(2) |> list.reverse
  assert string.contains(asked, "Write a summary of the conversation so far.")
  assert string.contains(earlier, "earlier-conversation")
  assert string.contains(earlier, "FOLD-zq SUMMARY-zq")
  assert string.contains(earlier, "GROWN-zq")
  assert string.contains(earlier, "heard GROWN-zq")
  assert !string.contains(earlier, "FACT1-zq")
  assert !string.contains(earlier, "AGAIN-zq")
  assert saved(ledger, "a", fn(id) { id == Some("conv-2") }, 100)
    == Some("conv-2")
  assert summaries(ledger, "a") == 1
  let assert Ok(last) = list.last(h.transcript(a))
  let assert types.Replay(_) = last.input
  // The transcript keeps every row: a fold only changes what is shown.
  assert list.length(h.transcript(a)) == 14
  io.println("folded into a new conversation")

  // Later turns go on in the new conversation, which is nowhere near full.
  turn(a, "AFTER-zq")
  assert list.last(prompts(peer)) == Ok(#("conv-2", ["AFTER-zq"]))
  assert opened(peer) == [1, 1]
  io.println("went on")

  // `/compact` folds now, whatever the size. The conversation that held
  // the folded turns is retired, and the next turn opens one from the fold.
  let assert Ok(report) = session.compact_session(a.session, None)
  assert report.state == "compacted"
  assert report.effective_strategy == Some("folding")
  assert saved(ledger, "a", fn(id) { id == None }, 100) == None
  assert summaries(ledger, "a") == 2
  turn(a, "LATER-zq")
  assert opened(peer) == [1, 1, 1]
  let assert Ok(#("conv-3", [_, earlier, "LATER-zq"])) =
    list.last(prompts(peer))
  assert string.contains(earlier, "FOLD-zq SUMMARY-zq")
  assert string.contains(earlier, "heard AFTER-zq")
  assert !string.contains(earlier, "GROWN-zq")
  // The turn's own message is the prompt, and not part of the history too.
  assert !string.contains(earlier, "LATER-zq")
  io.println("compacted by hand")

  // A session that comes to the agent with history its window cannot hold
  // folds before the agent has read any of it. The summary is then asked
  // of the rows alone, in a conversation with no MCP server, and the
  // session's conversation starts from the fold.
  let b = begin(host, home, workspace, "b", "plain", "plain-model")
  let filler = string.repeat("lorem ipsum dolor sit amet ", 2000)
  turn(b, "OLD1-zq " <> filler)
  turn(b, "OLD2-zq")
  configure(b, Some("agent"), Some("small"), Some(40_000))
  turn(b, "FIRST-zq")
  assert list.drop(opened(peer), 3) == [1, 0]
  let assert [#(aside, [rows]), #(own, [_, earlier, "FIRST-zq"])] =
    list.reverse(prompts(peer)) |> list.take(2) |> list.reverse
  assert aside != own
  assert string.contains(rows, "<history>")
  assert string.contains(rows, "OLD1-zq")
  assert string.contains(earlier, "FOLD-zq SUMMARY-zq")
  assert string.contains(earlier, "OLD2-zq")
  assert !string.contains(earlier, "OLD1-zq")
  let assert Ok(context_snapshot.Ready(compaction: detail, ..)) =
    session.prepared_context(b.session, None)
  // The agent measured the conversation, not the strategy's earlier estimate.
  let assert Some(source) = context_snapshot.compaction_source(detail)
  assert string.starts_with(
    source,
    "from the provider's reported usage; before handoff: no provider numbers",
  )
  io.println("folded before the agent read it")

  // While a cell of a turn still runs, the inspector already shows the size
  // the agent reported for the turn. Once the turn ends it holds the rows
  // the turn wrote, the cell's result among them, and the session's window
  // is the one the agent named.
  let c = begin(host, home, workspace, "c", "agent", "small")
  let _ = h.say(c, "python await asyncio.sleep(3); print(7)")
  assert running_size(c, size.Total(40_000, False, 0, None), 400)
  rest(c, 1200)
  let assert Ok(ended) = session.prepared_context(c.session, None)
  let assert Some([_]) = context_snapshot.retained_tool_calls(ended)
  let assert Ok(window) = session.read_compact_at(c.session)
  assert json.parse(
      json.to_string(window),
      decode.at(["model_context_tokens"], decode.int),
    )
    == Ok(200_000)
  // What a client shows after the answer is that size too. The answer's own
  // usage is not: it counts every request the prompt took.
  let assert Ok(session.Summary(
    usage: Some(usage.Metadata(tokens: Some(shown), size: Some(sized), ..)),
    ..,
  )) = session.summary(c.session)
  assert shown.prompt_tokens == 40_000
  assert sized == size.total([size.Measured(40_000, size.ReportedUsage)])
  io.println("inspected mid-turn")

  session.close(a.session)
  session.close(b.session)
  session.close(c.session)
  runtime.stop(host)
  list.each([workspace, peer], scratch.cleanup)
}
