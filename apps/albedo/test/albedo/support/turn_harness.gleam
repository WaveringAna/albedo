//// An in-process session with a scripted provider, for tier-2 tests of
//// turns: the real runtime, session actor, model loop, and store, with the
//// provider replaced by a script of replies.
////
//// `start` installs a `scripted` extension whose `ModelProviderPlugin`
//// answers every model request from the script and records the request.
//// Each test gets its own home, workspace, and SQLite file, so `restart`
//// can stop the actor and start a new one on the same store. Nothing here
//// is a fake of the unit under test: only the provider is scripted.

import albedo/assembly/composition/extensions
import albedo/observation/session_activity
import albedo/platform/host/host_memory
import albedo/records/history/conversation
import albedo/records/storage/operations
import albedo/records/storage/submission
import albedo/runtime
import albedo/session
import albedo/session/actor/coordinator
import albedo/session/session_fixture
import albedo/support/scratch
import albedo_clock
import albedo_file
import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/transcript
import gleam/bit_array
import gleam/dynamic
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// One scripted model reply: the events it streams, then how it ends.
pub type Reply {
  Reply(events: List(types.Event), ending: Ending)
}

pub type Ending {
  /// The stream completes with this turn.
  Ends(types.Turn)
  /// The stream fails with this error after its events.
  Fails(types.Error)
  /// Deliver the ending only after the test releases the request.
  AfterRelease(reached: Subject(Subject(Nil)), outcome: Ending)
  /// The stream sends `reached` once its events are delivered, then waits
  /// until the run is stopped.
  Hangs(reached: Subject(Nil))
  /// The stream sends `reached` a subject once its events are delivered,
  /// and completes with `turn` when the test sends to that subject.
  Waits(reached: Subject(Subject(Nil)), turn: types.Turn)
}

/// What the script server answers and keeps.
pub opaque type ScriptMessage {
  Next(
    request: types.Request,
    effort: Option(types.Effort),
    tier: Option(String),
    reply: Subject(Option(Reply)),
  )
  Push(List(Reply))
  Requests(reply: Subject(List(Sent)))
  NextTitle(request: types.Request, reply: Subject(Option(Reply)))
  PushTitles(List(Reply))
  TitleRequests(reply: Subject(List(types.Request)))
}

pub type Harness {
  Harness(
    host: runtime.Runtime,
    home: String,
    workspace: String,
    id: String,
    script: Subject(ScriptMessage),
    session: session.Session,
  )
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> dynamic.Dynamic

const provider = "scripted"

const model = "scripted-model"

/// A catalog's model of this name offers no tiers; any other offers `fast`
/// and `slow`.
pub const tierless = "tierless"

/// A catalog's model of this name is on a route that keeps conversations.
pub const keeping = "keeping"

/// A catalog's model of this name asks the provider to keep its system prompt
/// for an hour and its last input for five minutes; `brief` asks for five
/// minutes alone. Any other asks for nothing, so its cache has no known end.
pub const hourly = "hourly"

pub const brief = "brief"

/// A request with the effort and tier its upstream was resolved with.
type Sent =
  #(types.Request, Option(types.Effort), Option(String))

/// Forwards turn lifecycle events in the order the session emits them.
pub fn listener(heard: Subject(String)) -> extension.Extension {
  extension.Extension(
    "responding-listener",
    "reports turn events to the test",
    [],
    [
      extension.ManagedPlugin(fn(_) {
        Ok(
          extension.Managed(..extension.empty(), observe: fn(_, event) {
            case event {
              extension.TurnStarted(_) -> process.send(heard, "started")
              extension.Responding -> process.send(heard, "responding")
              extension.TurnFailed(reason) ->
                process.send(heard, "failed:" <> reason)
              extension.TurnEnded(_) -> process.send(heard, "ended")
              _ -> Nil
            }
          }),
        )
      }),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// A text answer.
pub fn text(body: String) -> Reply {
  Reply([types.TextDelta(0, 0, body)], Ends(text_turn(body)))
}

/// A turn whose output is `body` as one assistant message.
pub fn text_turn(body: String) -> types.Turn {
  let output = case body {
    "" -> []
    _ -> [
      types.replay_item(
        types.Responses,
        dynamic.properties([
          #(dynamic.string("type"), dynamic.string("message")),
          #(dynamic.string("role"), dynamic.string("assistant")),
          #(
            dynamic.string("content"),
            dynamic.list([
              dynamic.properties([
                #(dynamic.string("type"), dynamic.string("output_text")),
                #(dynamic.string("text"), dynamic.string(body)),
              ]),
            ]),
          ),
        ]),
      ),
    ]
  }
  types.Turn(
    response_id: None,
    output:,
    tool_calls: [],
    usage: None,
    finish: types.Complete,
    thought_ms: None,
    call_indices: [],
    thread: None,
  )
}

/// A reply that calls the python tool with `code`.
pub fn python(call_id: String, code: String) -> Reply {
  call(call_id, "python", code)
}

/// A reply that calls tool `name` with `{"code": code}`, as a model that
/// names a tool it was not offered would.
pub fn call(call_id: String, name: String, code: String) -> Reply {
  calls([types.ToolCall(call_id, name, code_arguments(code))])
}

pub fn pythons(cells: List(#(String, String))) -> Reply {
  calls(
    list.map(cells, fn(cell) {
      types.ToolCall(cell.0, "python", code_arguments(cell.1))
    }),
  )
}

fn code_arguments(code: String) -> String {
  json.to_string(json.object([#("code", json.string(code))]))
}

fn calls(tool_calls: List(types.ToolCall)) -> Reply {
  let output =
    list.map(tool_calls, fn(call) {
      types.replay_item(
        types.Responses,
        dynamic.properties([
          #(dynamic.string("type"), dynamic.string("function_call")),
          #(dynamic.string("id"), dynamic.string("fc_" <> call.id)),
          #(dynamic.string("call_id"), dynamic.string(call.id)),
          #(dynamic.string("name"), dynamic.string(call.name)),
          #(dynamic.string("arguments"), dynamic.string(call.arguments)),
        ]),
      )
    })
  Reply(
    list.index_map(tool_calls, fn(call, index) {
      types.ArgumentsDelta(index, call.name, call.arguments)
    }),
    Ends(types.Turn(
      response_id: None,
      output:,
      tool_calls:,
      usage: None,
      finish: types.ToolCalls,
      thought_ms: None,
      call_indices: list.index_map(tool_calls, fn(call, index) {
        #(call.id, index)
      }),
      thread: None,
    )),
  )
}

fn script_server(replies: List(Reply)) -> Subject(ScriptMessage) {
  let ready = process.new_subject()
  process.spawn(fn() {
    let inbox = process.new_subject()
    process.send(ready, inbox)
    serve(inbox, replies, [], [], [])
  })
  let assert Ok(inbox) = process.receive(ready, 5000)
  inbox
}

fn serve(
  inbox: Subject(ScriptMessage),
  replies: List(Reply),
  requests: List(Sent),
  titles: List(Reply),
  asked: List(types.Request),
) -> Nil {
  case process.receive_forever(inbox) {
    Next(request, effort, tier, reply) ->
      case replies {
        [next, ..rest] -> {
          process.send(reply, Some(next))
          serve(
            inbox,
            rest,
            [#(request, effort, tier), ..requests],
            titles,
            asked,
          )
        }
        [] -> {
          process.send(reply, None)
          serve(
            inbox,
            [],
            [#(request, effort, tier), ..requests],
            titles,
            asked,
          )
        }
      }
    Push(more) ->
      serve(inbox, list.append(replies, more), requests, titles, asked)
    Requests(reply) -> {
      process.send(reply, list.reverse(requests))
      serve(inbox, replies, requests, titles, asked)
    }
    NextTitle(request, reply) ->
      case titles {
        [next, ..rest] -> {
          process.send(reply, Some(next))
          serve(inbox, replies, requests, rest, [request, ..asked])
        }
        [] -> {
          process.send(reply, None)
          serve(inbox, replies, requests, [], [request, ..asked])
        }
      }
    PushTitles(more) ->
      serve(inbox, replies, requests, list.append(titles, more), asked)
    TitleRequests(reply) -> {
      process.send(reply, list.reverse(asked))
      serve(inbox, replies, requests, titles, asked)
    }
  }
}

fn upstream(
  script: Subject(ScriptMessage),
  context: extension.ModelContext,
) -> extension.Upstream {
  let extension.ModelContext(effort:, tier:, model:, protocol:, ..) = context
  extension.Upstream(
    endpoint: "scripted",
    protocol:,
    stream: fn(request, on_event) {
      let reply = case is_title(request) {
        // Title generation is its own request, answered from its own
        // script, so a test scripts only its turns; with none pushed it is
        // "Harness title".
        True ->
          case process.call(script, 5000, NextTitle(request, _)) {
            Some(reply) -> Some(reply)
            None -> Some(text("Harness title"))
          }
        False -> process.call(script, 5000, Next(request, effort, tier, _))
      }
      case reply {
        None -> Error(types.ConnectionError("the script has no more replies"))
        Some(Reply(events, ending)) -> play(events, ending, on_event)
      }
    },
    explain: fn(_) { None },
    account: fn() { None },
    cache_marks: fn(_) {
      case model {
        _ if model == hourly -> [
          types.CacheMark(types.SystemSpan, 3600),
          types.CacheMark(types.InputSpan(0), 300),
        ]
        _ if model == brief -> [types.CacheMark(types.SystemSpan, 300)]
        _ -> []
      }
    },
    images: types.any_images,
    output: extension.NoCeiling,
    resolved_effort: None,
    model_info: None,
    count: None,
    files: None,
    keeps_threads: model == keeping,
  )
}

/// Whether `request` asks for a session title rather than a turn.
pub fn is_title(request: types.Request) -> Bool {
  case request.input {
    [types.User(text)] -> string.contains(text, "\"task\":\"session_title\"")
    _ -> False
  }
}

fn play(
  events: List(types.Event),
  ending: Ending,
  on_event: fn(types.Event) -> types.Control,
) -> Result(types.Turn, types.Error) {
  case events {
    [event, ..rest] ->
      case on_event(event) {
        types.Continue -> play(rest, ending, on_event)
        types.Stop -> Error(types.Cancelled)
      }
    [] ->
      case ending {
        Ends(turn) -> Ok(turn)
        Fails(error) -> Error(error)
        AfterRelease(reached, outcome) -> {
          let release = process.new_subject()
          process.send(reached, release)
          let assert Ok(Nil) = process.receive(release, 60_000)
          play([], outcome, on_event)
        }
        Waits(reached, turn) ->
          play([], AfterRelease(reached, Ends(turn)), on_event)
        Hangs(reached) -> {
          process.send(reached, Nil)
          // The worker selects the stop wake itself; this helper only waits
          // to be abandoned.
          process.sleep_forever()
          Error(types.Cancelled)
        }
      }
  }
}

/// The models a harness's provider offers, each with the reasoning efforts
/// it lists, and the effort its saved profile asks for. The session starts
/// on the first model. With no models, the provider offers
/// `scripted-model` and leaves efforts to the (empty) global catalog.
pub type Catalog {
  Catalog(models: List(#(String, List(types.Effort))), effort: Option(String))
}

/// The extension that answers model requests for provider `scripted`, and
/// lists `catalog`'s efforts for its models.
pub fn provider_extension(
  script: Subject(ScriptMessage),
  catalog: Catalog,
) -> extension.Extension {
  let rules = case catalog.models {
    [] -> []
    models -> [
      extension.ProfileModelPlugin(
        extension.ProfileModel(
          efforts: fn(_profile, model) {
            list.key_find(models, model) |> option.from_result
          },
          replay: fn(_, _, _) { Ok(Nil) },
        ),
      ),
    ]
  }
  extension.Extension(
    "scripted",
    "a scripted model provider for in-process tests",
    [],
    [
      extension.ModelProviderPlugin(
        extension.ModelProvider(
          ..extension.chat_provider(provider, fn(context) {
            case context.provider == provider {
              True -> Some(Ok(upstream(script, context)))
              False -> None
            }
          }),
          tiers: Some(fn(context: extension.ModelContext) {
            case context.model == tierless {
              True -> extension.TiersUnavailable("this model has one tier")
              False ->
                extension.Tiers(
                  list: [
                    extension.Tier(id: "fast", label: "fast", detail: None),
                    extension.Tier(id: "slow", label: "slow", detail: None),
                  ],
                  default: None,
                  source: "test tiers",
                )
            }
          }),
        ),
      ),
      ..rules
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

/// Start a runtime and a session whose provider answers with `replies`,
/// plus `extensions`.
pub fn start(
  replies: List(Reply),
  extensions: List(extension.Extension),
) -> Harness {
  start_with_catalog(replies, extensions, Catalog([], None))
}

/// `start`, with the extensions named in `off` installed but left out of
/// the default selection, as the daemon installs optional ones.
pub fn start_with_optional(
  replies: List(Reply),
  extensions: List(extension.Extension),
  off: List(String),
) -> Harness {
  boot(replies, extensions, Catalog([], None), off, types.Responses)
}

/// `start`, with a provider that offers `catalog`.
pub fn start_with_catalog(
  replies: List(Reply),
  extensions: List(extension.Extension),
  catalog: Catalog,
) -> Harness {
  boot(replies, extensions, catalog, [], types.Responses)
}

/// A session whose provider replays native chat messages, including signed thinking.
pub fn start_chat(replies: List(Reply), catalog: Catalog) -> Harness {
  boot(replies, [], catalog, [], types.ChatCompletions)
}

fn boot(
  replies: List(Reply),
  added: List(extension.Extension),
  catalog: Catalog,
  off: List(String),
  protocol: types.Protocol,
) -> Harness {
  let model = case catalog.models {
    [#(first, _), ..] -> first
    [] -> model
  }
  let home = scratch.directory("runtime-workspace-")
  let workspace = scratch.directory("runtime-workspace-")
  let script = script_server(replies)
  // The daemon makes the folder its kernels save state into at startup,
  // and sets the kernel memory budget. Without one every resting kernel
  // counts as under pressure and is released at once.
  host_memory.set_kernel_budget(256 * 1024)
  let _ = make_dir(home <> "/kernels")
  // The session resolves its provider through a saved profile.
  let profile =
    json.object([
      #("extension", json.string("scripted")),
      #("model", json.string(model)),
      #("protocol", json.string(types.protocol_name(protocol))),
      ..case catalog.effort {
        Some(effort) -> [#("effort", json.string(effort))]
        None -> []
      }
    ])
  let assert Ok(Nil) =
    albedo_file.write_private(
      home <> "/config.json",
      bit_array.from_string(
        json.to_string(
          json.object([
            #("active", json.string("scripted")),
            #("providers", json.object([#("scripted", profile)])),
          ]),
        ),
      ),
    )
  let installed = [provider_extension(script, catalog), ..added]
  let assert Ok(host) =
    runtime.start_with_config(
      home <> "/albedo.db",
      extensions.Config(
        installed,
        installed
          |> list.map(fn(installed) { installed.name })
          |> list.filter(fn(name) { !list.contains(off, name) }),
      ),
    )
  session_fixture.initialise(host)
  let id = "session-" <> int.to_string(int.random(1_000_000_000))
  // A new session inherits its profile's effort, as one created over HTTP
  // does; without a catalog it keeps the legacy omission earlier tests use.
  let effort = case catalog.models {
    [] -> None
    _ -> Some("inherit")
  }
  let info =
    session_info.Info(
      id,
      "harness session",
      workspace,
      provider,
      model,
      protocol,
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
  let assert Ok(worker) = coordinator.start(host, info, home)
  Harness(host, home, workspace, id, script, worker)
}

/// Create a child of the harness session named `name`, as an agent spawn
/// commits it, without starting its actor. Returns the child's id.
pub fn child(harness: Harness, name: String) -> String {
  let id = harness.id <> "-" <> name
  let info =
    session_info.Info(
      id,
      name,
      harness.workspace,
      provider,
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
  let assert Ok(_) =
    conversation.create_child(
      runtime.ledger(harness.host),
      info,
      harness.id,
      name,
      "",
      None,
      None,
    )
  id
}

/// Stop the session actor and start another on the same store, as a daemon
/// restart would.
pub fn restart(harness: Harness) -> Harness {
  session.close(harness.session)
  reopen(harness)
}

/// Start a session actor on the store after the last one stopped by itself,
/// as the next lookup does after a rewind.
pub fn reopen(harness: Harness) -> Harness {
  let assert Ok(info) =
    history.get(storage.host(runtime.ledger(harness.host)), harness.id)
  let assert Ok(worker) = coordinator.start(harness.host, info, harness.home)
  Harness(..harness, session: worker)
}

pub fn stop(harness: Harness) -> Nil {
  case session.alive(harness.session) {
    True -> session.close(harness.session)
    False -> Nil
  }
  runtime.stop(harness.host)
  scratch.cleanup(harness.workspace)
  scratch.cleanup(harness.home)
}

pub fn push(harness: Harness, replies: List(Reply)) -> Nil {
  process.send(harness.script, Push(replies))
}

/// Answer the next title requests with `replies`, in order.
pub fn push_titles(harness: Harness, replies: List(Reply)) -> Nil {
  process.send(harness.script, PushTitles(replies))
}

/// Every title request the provider was sent, oldest first.
pub fn title_requests(harness: Harness) -> List(types.Request) {
  process.call(harness.script, 5000, TitleRequests)
}

/// Every request the provider was sent, oldest first.
pub fn requests(harness: Harness) -> List(types.Request) {
  process.call(harness.script, 5000, Requests) |> list.map(fn(sent) { sent.0 })
}

/// The reasoning effort the runtime resolved for each request, oldest
/// first: what a provider adapter encodes on the wire.
pub fn efforts(harness: Harness) -> List(Option(types.Effort)) {
  process.call(harness.script, 5000, Requests) |> list.map(fn(sent) { sent.1 })
}

/// The tier each turn's request went out on, oldest first.
pub fn tiers(harness: Harness) -> List(Option(String)) {
  process.call(harness.script, 5000, Requests) |> list.map(fn(sent) { sent.2 })
}

/// Send a person's message, as `PUT /sessions/{id}/inputs/{input}` does.
pub fn say(harness: Harness, text: String) -> String {
  say_from(harness, text, submission.Chat)
}

/// Send a message from `source`, such as a scheduled prompt.
pub fn say_from(
  harness: Harness,
  text: String,
  source: submission.Source,
) -> String {
  let input = uuid_v7()
  let submission =
    submission.Submission(
      text,
      text,
      "harness",
      source,
      [],
      Some(input),
      Some(input),
      None,
      [],
      None,
    )
  let assert Ok(_) =
    session.admit_durable(
      harness.session,
      operations.Request(input, input, operations.Message, harness.id, None),
      submission,
      None,
    )
  input
}

/// A fresh lowercase UUIDv7, as clients name inputs.
pub fn uuid_v7() -> String {
  let stamp =
    string.pad_start(
      string.lowercase(int.to_base16(albedo_clock.system_ms())),
      12,
      "0",
    )
  let random = fn(digits) {
    list.repeat(Nil, digits)
    |> list.map(fn(_) { string.lowercase(int.to_base16(int.random(16))) })
    |> string.concat
  }
  string.slice(stamp, 0, 8)
  <> "-"
  <> string.slice(stamp, 8, 4)
  <> "-7"
  <> random(3)
  <> "-8"
  <> random(3)
  <> "-"
  <> random(12)
}

/// Wait until the session rests, failing after `timeout_ms`.
pub fn idle(harness: Harness, timeout_ms: Int) -> Nil {
  let woken = process.new_subject()
  let key = "harness-" <> int.to_string(int.random(1_000_000_000))
  session.watch(harness.session, process.self(), key, fn() {
    process.send(woken, Nil)
  })
  let deadline = albedo_clock.monotonic_ms() + timeout_ms
  let result = await_idle(harness, woken, deadline)
  session.unwatch(harness.session, process.self(), key)
  case result {
    Ok(Nil) -> Nil
    Error(Nil) ->
      panic as {
        "the session did not come to rest: "
        <> string.inspect(session.summary(
          harness.session,
          within: session.read_timeout_ms,
        ))
      }
  }
  Nil
}

fn await_idle(
  harness: Harness,
  woken: Subject(Nil),
  deadline: Int,
) -> Result(Nil, Nil) {
  let summary = session_summary(harness)
  let remaining = deadline - albedo_clock.monotonic_ms()
  case summary.status.phase, remaining > 0 {
    session_activity.Idle, _ -> Ok(Nil)
    _, False -> Error(Nil)
    _, True -> {
      // A burst of changes may wake the watcher immediately. Count only
      // elapsed time and recheck periodically in case a wake was missed.
      let _ = process.receive(woken, int.min(remaining, 50))
      await_idle(harness, woken, deadline)
    }
  }
}

/// The session's transcript, oldest first.
pub fn transcript(harness: Harness) -> List(transcript.Entry) {
  let assert Ok(entries) =
    conversation.load_entries(runtime.ledger(harness.host), harness.id)
  entries
}

/// A short description of each transcript entry, for assertions.
pub fn describe(entry: transcript.Entry) -> String {
  string.inspect(entry.input)
}

pub fn session_summary(harness: Harness) -> session.Summary {
  let assert Ok(summary) =
    session.summary(harness.session, within: session.read_timeout_ms)
  summary
}
