//// Session commands: one catalog drives the CLI menu, user invocation, and the
//// Python kernel's typed `commands` bindings.
////
//// A command runs outside the session actor — on the kernel's host-call process
//// or an HTTP request process — and reaches session state only through
//// `Invocation.state`, which serializes on the session actor. A handler
//// running inside that actor must never run a command: its state calls would
//// deadlock against the actor it is running in.
////
//// An extension declares a `Command(Invocation)`: its `run` receives its own
//// extension's storage handle. The host binds each one (`bind`) to a
//// `Command(Context)`, which the dispatchers here run with the handle-free
//// `Context` the host builds for a session.

import albedo_model as types
import albedo_protect
import albedo_sdk/capability.{type Capability}
import albedo_sdk/kernel
import albedo_sdk/queue
import albedo_sdk/selection
import albedo_sdk/skills/catalog as skills_catalog
import albedo_sdk/storage
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Naming guidance shared by the main model and auxiliary title requests.
pub const naming_guidance =
  "Choose a few words naming the work, not repeating the message. Use the user's language."

/// One command argument, in invocation order.
pub type Argument {
  Argument(
    name: String,
    description: String,
    required: Bool,
    choices: List(String),
  )
}

/// The single trailing argument of every skill command. The skills extension
/// and the daemon's input catalog both declare skill commands with it.
pub fn skill_arguments() -> List(Argument) {
  [Argument("arguments", "arguments for the skill", False, [])]
}

/// Who invoked the command. Only a user invocation may submit a turn.
pub type Caller {
  UserCall
  ModelCall
}

pub type Outcome {
  Data(json.Json)
  /// One user turn: the label shown in the transcript, the model-visible text,
  /// and the skill it loads when it is a skill activation.
  Turn(display: String, text: String, skill: Option(skills_catalog.Load))
}

/// Failures a state caller may distinguish without inspecting display text.
pub type StateError {
  SessionUnavailable
  JobNotFound
  OutputLost(String)
  Other(String)
}

/// The message shown when a state failure is only displayed.
pub fn state_error_text(error: StateError) -> String {
  case error {
    SessionUnavailable -> "session unavailable"
    JobNotFound -> "job not found"
    OutputLost(detail) -> "output no longer retained: " <> detail
    Other(detail) -> detail
  }
}

pub type ModelSelection {
  ModelSelection(
    provider: String,
    model: String,
    protocol: types.Protocol,
    effort: Option(String),
  )
}

/// Encode a session's active model selection for commands and state results.
pub fn model_selection_json(selection: ModelSelection) -> json.Json {
  json.object([
    #("provider", json.string(selection.provider)),
    #("model", json.string(selection.model)),
    #("protocol", json.string(types.protocol_name(selection.protocol))),
    #("effort", json.nullable(selection.effort, json.string)),
  ])
}

/// Typed answers returned by `StateOp` queries and mutations.
pub type StateResult {
  JsonState(json.Json)
  SelectedModel(ModelSelection)
  CatalogsReloaded(List(#(String, Result(Nil, String))))
  Queued(items: List(queue.Item), total: Int)
  QueueDropped(ids: List(String))
  RunningJobs(jobs: List(kernel.Job), live_job_count: Option(Int))
  AttachedKernel(Option(kernel.Kernel))
}

/// Encode any `StateResult` as canonical JSON for commands returning raw data.
pub fn result_json(result: StateResult) -> json.Json {
  case result {
    JsonState(value) -> value
    SelectedModel(selection) -> model_selection_json(selection)
    CatalogsReloaded(outcomes) -> catalogs_json(outcomes)
    Queued(items, total) ->
      json.object([
        #("items", json.array(items, queue.item_json)),
        #("total", json.int(total)),
      ])
    QueueDropped(ids) ->
      json.object([#("dropped", json.array(ids, json.string))])
    RunningJobs(jobs, live_job_count) ->
      json.object(kernel.jobs_fields(jobs, live_job_count))
    AttachedKernel(attached) ->
      json.object([#("attached", json.bool(option.is_some(attached)))])
  }
}

fn catalogs_json(outcomes: List(#(String, Result(Nil, String)))) -> json.Json {
  let #(reloaded, failed) =
    list.fold_right(outcomes, #([], []), fn(acc, outcome) {
      case outcome {
        #(name, Ok(_)) -> #([json.string(name), ..acc.0], acc.1)
        #(name, Error(error)) -> #(acc.0, [#(name, json.string(error)), ..acc.1])
      }
    })
  json.object([
    #("reloaded", json.preprocessed_array(reloaded)),
    #("failed", json.object(failed)),
  ])
}

/// Run `op` through `state` and encode the resulting state as JSON.
pub fn state_json(
  state: fn(StateOp) -> Result(StateResult, StateError),
  op: StateOp,
) -> Result(json.Json, StateError) {
  state(op) |> result.map(result_json)
}

/// Session state a command may reach. The session actor answers these through
/// its registered bridge, reusing its ordinary message handlers; an unknown
/// operation is unrepresentable.
pub type StateOp {
  ModelGet
  ModelSelect(model: String, provider: Option(String), effort: Option(String))
  EffortGet
  /// Choose the reasoning effort; it waits for the next request of a turn
  /// that runs. `TierSelect` does the same.
  EffortSelect(effort: String, caller: Caller)
  TierGet
  TierSelect(tier: Option(String), caller: Caller)
  CompactAtGet
  CompactAtSet(tokens: Option(Int))
  /// Who named the session, and what it is called.
  NameGet
  /// The person's own name for the session; None clears it.
  NameSelect(name: Option(String))
  /// The model's name for the session, which a person's name outranks.
  NameSuggest(name: String)
  ContextSummary
  /// Compact now; a named strategy first becomes the session's own.
  Compact(strategy: Option(String))
  Shake(selectors: List(String))
  ContextPage(section: String, page: Int)
  Submit(display: String, text: String, client: String)
  Refresh
  /// Refetch every enabled model catalog's own list, answering which ones
  /// reloaded and why the rest kept their previous list.
  ReloadCatalogs
  /// Announce a committed change to an extension resource on this session's stream.
  ExtensionChanged(url: String)
  /// Read the first `limit` inputs waiting in the session's inbox, in the
  /// order they will be read, and how many wait in all.
  QueueRead(limit: Int)
  /// Take waiting rows out of the queue for good, answering the ones taken;
  /// a producer withdraws a notice that is no longer news this way.
  QueueDrop(ids: List(String))
  /// Put waiting rows first in the queue, in this order.
  QueueArrange(ids: List(String))
  /// End the running turn without user-facing output once this step's tool
  /// calls finish. With `turn`, only while that turn runs: once it has ended
  /// the call fails and a later turn is left alone. Cleared if steering or a
  /// `Stopping` hook continues the turn onto another step. So does output of
  /// the step's other cells that the model has not read, unless the turn
  /// `waits` for an answer.
  QuietTurn(turn: Option(String), waits: Bool)
  /// Whether the session's kernel is stale and what keeps it.
  KernelReport
  /// Swap a stale kernel now, ending its live jobs as a restart would.
  KernelUpgrade
  /// Replace the kernel with an empty one, stopping the running turn first.
  KernelRestart
  /// Restart the kernel of the session `session` names; the model may only
  /// name its own children and peers.
  KernelRestartOf(session: String, caller: Caller)
  /// Read the session's running background job snapshots and top-level count.
  KernelJobs
  /// Terminate one background job by id.
  KernelStopJob(id: String)
  /// Provider accounts as `oauth.account_overview` describes them.
  Accounts
  /// Read the session's attached kernel handle, if it currently has one.
  KernelRead
  /// The session's attached kernel, booting one when it keeps none. Work
  /// outside a turn, such as another extension posting an event frame, uses
  /// this instead of reading a handle that may not exist yet.
  KernelEnsure
}

/// What running `op` on a session other than the one a handle is bound to
/// needs beyond `SessionState`, decided for every operation so a new one
/// cannot pass unclassified. `capability.session_functions` lists each
/// operation that needs one under its `operation_name`, which
/// `extension_capability_test` checks, and `extension.gate_daemon` refuses
/// an operation whose listing disagrees.
///
/// - Reading, dropping, or ordering the session's queue of letters needs
///   `Correspondence`.
/// - Reading its context, its kernel, or its jobs, whose answers carry what
///   the session ran and its output, and listing or shaking the media its
///   history holds, need `History`.
/// - Setting or reporting its settings, driving its turn, and starting,
///   stopping, or replacing its kernel or jobs, which answer no output, need
///   nothing more.
pub fn other_session_needs(op: StateOp) -> Option(Capability) {
  case op {
    QueueRead(..) | QueueDrop(..) | QueueArrange(..) ->
      Some(capability.Correspondence)
    ContextSummary
    | ContextPage(..)
    | Shake(..)
    | KernelJobs
    | KernelRead
    | KernelEnsure -> Some(capability.History)
    ModelGet
    | ModelSelect(..)
    | EffortGet
    | EffortSelect(..)
    | TierGet
    | TierSelect(..)
    | CompactAtGet
    | CompactAtSet(..)
    | NameGet
    | NameSelect(..)
    | NameSuggest(..)
    | Compact(..)
    | Submit(..)
    | Refresh
    | ReloadCatalogs
    | ExtensionChanged(..)
    | QuietTurn(..)
    | KernelReport
    | KernelUpgrade
    | KernelRestart
    | KernelRestartOf(..)
    | KernelStopJob(..)
    | Accounts -> None
  }
}

/// The constructor name of `op`, by which `capability.session_functions`
/// lists the operations `other_session_needs` gives a capability.
pub fn operation_name(op: StateOp) -> String {
  case op {
    ModelGet -> "ModelGet"
    ModelSelect(..) -> "ModelSelect"
    EffortGet -> "EffortGet"
    EffortSelect(..) -> "EffortSelect"
    TierGet -> "TierGet"
    TierSelect(..) -> "TierSelect"
    CompactAtGet -> "CompactAtGet"
    CompactAtSet(..) -> "CompactAtSet"
    NameGet -> "NameGet"
    NameSelect(..) -> "NameSelect"
    NameSuggest(..) -> "NameSuggest"
    ContextSummary -> "ContextSummary"
    Compact(..) -> "Compact"
    Shake(..) -> "Shake"
    ContextPage(..) -> "ContextPage"
    Submit(..) -> "Submit"
    Refresh -> "Refresh"
    ReloadCatalogs -> "ReloadCatalogs"
    ExtensionChanged(..) -> "ExtensionChanged"
    QueueRead(..) -> "QueueRead"
    QueueDrop(..) -> "QueueDrop"
    QueueArrange(..) -> "QueueArrange"
    QuietTurn(..) -> "QuietTurn"
    KernelReport -> "KernelReport"
    KernelUpgrade -> "KernelUpgrade"
    KernelRestart -> "KernelRestart"
    KernelRestartOf(..) -> "KernelRestartOf"
    KernelJobs -> "KernelJobs"
    KernelStopJob(..) -> "KernelStopJob"
    Accounts -> "Accounts"
    KernelRead -> "KernelRead"
    KernelEnsure -> "KernelEnsure"
  }
}

/// The dispatch context, bound to one session: `state` serializes through
/// that session's actor. The host supplies it (`host.Context.session_state`,
/// `extension.Daemon.session_state`). The SDK cannot discover a session's
/// state callback, so use the context the host supplies. It carries no
/// storage handle: the host builds it before it knows which extension's
/// command runs.
pub type Context {
  Context(
    state: fn(StateOp) -> Result(StateResult, StateError),
    /// The session `state` serves.
    session: String,
    intake_port: fn() -> Result(Int, Nil),
  )
}

/// What a command's own `run` and `skill_activation` receive: the host's
/// `Context` and the storage handle of the command's extension, bound to
/// `session`. The host builds it for each call (`bind`), so a command reads
/// its handle here rather than capturing one: the command is copied into
/// each process that holds the composition, and each copy of a closure
/// copies what it captures.
pub type Invocation {
  Invocation(
    state: fn(StateOp) -> Result(StateResult, StateError),
    /// The session `state` serves.
    session: String,
    storage: storage.Storage,
    /// The daemon's saved extension selection (`sdk/selection`).
    selection: selection.Selection,
    /// Announce committed changes to clients, as `Daemon.invalidate` does.
    invalidate: fn(List(String), List(String), Bool) -> Nil,
    intake_port: fn() -> Result(Int, Nil),
  )
}

/// A session command. An extension declares a `Command(Invocation)`; the
/// host runs the `Command(Context)` that `bind` makes of it.
pub type Command(context) {
  Command(
    /// The slash spelling, e.g. "/model".
    name: String,
    description: String,
    /// Declared in invocation order; the last argument takes the rest of the raw
    /// invocation with outer whitespace trimmed and inner spacing exact, so
    /// `/fix-lint one  two` reaches the command as "one  two".
    arguments: List(Argument),
    model_callable: Bool,
    /// User invocations submit the outcome as a turn instead of returning it.
    user_turn: Bool,
    /// Marks commands whose client presentation is an HTTP resource page.
    page: Bool,
    /// Activates a selected skill for the user with trimmed arguments and
    /// records its load, without running a command or submitting a turn.
    skill_activation: Option(
      fn(context, String) -> Result(skills_catalog.Activation, String),
    ),
    run: fn(context, Caller, Dict(String, String)) -> Result(Outcome, String),
  )
}

/// `declared` as the host runs it: each call's `Context` becomes the
/// `Invocation` that `invocation` makes of it.
pub fn bind(
  declared: Command(Invocation),
  invocation: fn(Context) -> Invocation,
) -> Command(Context) {
  let Command(
    name:,
    description:,
    arguments:,
    model_callable:,
    user_turn:,
    page:,
    skill_activation:,
    run:,
  ) = declared
  Command(
    name:,
    description:,
    arguments:,
    model_callable:,
    user_turn:,
    page:,
    skill_activation: option.map(skill_activation, fn(activate) {
      fn(context, arguments) { activate(invocation(context), arguments) }
    }),
    run: fn(context, caller, arguments) {
      run(invocation(context), caller, arguments)
    },
  )
}

/// Catalog metadata for a human HTTP resource operation. Its implementation
/// belongs to the extension service, never to the kernel command dispatcher.
pub fn resource(name: String, description: String) -> Command(context) {
  Command(name, description, [], False, False, True, None, fn(_, _, _) {
    Error("command is an HTTP resource operation")
  })
}

const identifier_characters =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"

const digits = "0123456789"

/// Binding names the Python object reserves for itself.
const reserved_methods = ["catalog", "invoke", "help", "__init__"]

/// The Python binding name of one command: `/model` -> "model",
/// `/fix-lint` -> "fix_lint".
pub fn method_name(name: String) -> String {
  let mangled =
    string.replace(name, "/", "")
    |> string.to_graphemes
    |> list.map(fn(char) {
      case string.contains(identifier_characters, char) {
        True -> char
        False -> "_"
      }
    })
    |> string.join("")
  case string.first(mangled) {
    Error(_) -> "command"
    Ok(char) ->
      case string.contains(digits, char) {
        True -> "_" <> mangled
        False -> mangled
      }
  }
}

/// Every command's minted binding name, computed for the whole catalog:
/// reserved names gain a suffix and collisions gain a numeric suffix, so the
/// name advertised in the catalog and prompt is always the name Python mints.
pub fn method_names(commands: List(Command(context))) -> Dict(String, String) {
  let #(_taken, pairs) =
    list.fold(commands, #(dict.new(), []), fn(state, command) {
      let #(taken, pairs) = state
      let method = unique_method(method_name(command.name), taken)
      #(dict.insert(taken, method, True), [#(command.name, method), ..pairs])
    })
  dict.from_list(list.reverse(pairs))
}

fn unique_method(base: String, taken: Dict(String, Bool)) -> String {
  let candidate = case list.contains(reserved_methods, base) {
    True -> base <> "_"
    False -> base
  }
  find_free(candidate, taken, 2)
}

fn find_free(candidate: String, taken: Dict(String, Bool), n: Int) -> String {
  use <- bool.guard(when: !dict.has_key(taken, candidate), return: candidate)
  find_free(candidate <> int.to_string(n), taken, n + 1)
}

/// Split one raw invocation into declared arguments. Leading arguments take one
/// whitespace token each; the last declared argument takes the rest with outer
/// whitespace trimmed and inner spacing exact, so `/fix-lint one  two` reaches
/// the command as "one  two". Missing required arguments answer a usage error.
fn parse_arguments(
  command: Command(context),
  raw: String,
) -> Result(Dict(String, String), String) {
  use values <- result.try(
    take_arguments(command.arguments, string.trim(raw), []),
  )
  Ok(dict.from_list(values))
}

fn take_arguments(
  arguments: List(Argument),
  raw: String,
  taken: List(#(String, String)),
) -> Result(List(#(String, String)), String) {
  case arguments, raw {
    [], "" -> Ok(list.reverse(taken))
    [], _ -> Error("usage: command takes no arguments")
    // The last declared argument takes the rest of the raw text, trimmed at
    // the edges and exact inside.
    [argument], _ ->
      take(argument, string.trim(raw), taken) |> result.map(list.reverse)
    [argument, ..rest], _ -> {
      let #(token, remainder) = case string.split_once(raw, " ") {
        Ok(#(token, remainder)) -> #(string.trim(token), string.trim(remainder))
        Error(_) -> #(string.trim(raw), "")
      }
      use taken <- result.try(take(argument, token, taken))
      take_arguments(rest, remainder, taken)
    }
  }
}

/// One argument's value: the pair onto `taken`, or the usage error an empty
/// required argument answers. `taken` stays newest-first.
fn take(
  argument: Argument,
  value: String,
  taken: List(#(String, String)),
) -> Result(List(#(String, String)), String) {
  case value, argument.required {
    "", True -> Error("missing argument <" <> argument.name <> ">")
    "", False -> Ok(taken)
    _, _ -> Ok([#(argument.name, value), ..taken])
  }
}

/// One command's invocation shape: `/model [model] [provider]`.
fn usage(command: Command(context)) -> String {
  let arguments =
    command.arguments
    |> list.map(fn(argument) {
      case argument.required {
        True -> "<" <> argument.name <> ">"
        False -> "[" <> argument.name <> "]"
      }
    })
  string.join([command.name, ..arguments], " ")
}

/// Validate supplied arguments against the declaration: unknown names fail,
/// and every required argument must be present and nonempty.
fn check_arguments(
  command: Command(context),
  args: Dict(String, String),
) -> Result(Dict(String, String), String) {
  use _ <- result.try(
    dict.to_list(args)
    |> list.try_each(fn(entry) {
      case
        list.any(command.arguments, fn(argument) { argument.name == entry.0 })
      {
        True -> Ok(Nil)
        False -> Error("unknown argument <" <> entry.0 <> ">")
      }
    })
    |> result.map_error(fn(error) { error <> "; usage: " <> usage(command) }),
  )
  use _ <- result.try(
    command.arguments
    |> list.try_each(fn(argument) {
      case argument.required, dict.get(args, argument.name) {
        True, Ok(value) if value != "" -> Ok(Nil)
        True, _ -> Error("missing argument <" <> argument.name <> ">")
        False, _ -> Ok(Nil)
      }
    })
    |> result.map_error(fn(error) { error <> "; usage: " <> usage(command) }),
  )
  Ok(args)
}

fn find(
  commands: List(Command(context)),
  name: String,
) -> Result(Command(context), String) {
  list.find(commands, fn(command) { command.name == name })
  |> result.replace_error("unknown command " <> name)
}

/// Resolve one wire call: declared arguments or raw invocation text, never
/// both. This is the single precedence rule behind both entry paths.
fn call(
  commands: List(Command(Context)),
  context: Context,
  caller: Caller,
  client: String,
  name: String,
  supplied: Dict(String, String),
  raw: String,
) -> Result(Outcome, String) {
  use command <- result.try(find(commands, name))
  use args <- result.try(case raw, dict.size(supplied) {
    "", _ -> Ok(supplied)
    text, 0 -> parse_arguments(command, text)
    _, _ -> Error("pass either arguments or args, not both")
  })
  run(command, context, caller, client, args)
}

/// Prepare a declared user input before durable admission. State reads remain
/// available, while a turn command cannot submit or mutate session state as a
/// side effect of preparation.
pub fn prepare_input(
  selected: Command(Context),
  context: Context,
  supplied: Dict(String, String),
) -> Result(#(String, String, Option(skills_catalog.Load)), String) {
  use _ <- result.try(case selected.user_turn {
    True -> Ok(Nil)
    False -> Error("command is an HTTP resource operation")
  })
  use arguments <- result.try(check_arguments(selected, supplied))
  let read_only =
    Context(..context, state: fn(operation) {
      case operation {
        ModelGet
        | EffortGet
        | TierGet
        | CompactAtGet
        | NameGet
        | ContextSummary
        | ContextPage(_, _)
        | KernelReport -> context.state(operation)
        _ -> Error(Other("input preparation cannot mutate session state"))
      }
    })
  use outcome <- result.try(
    albedo_protect.guarded(fn() { selected.run(read_only, UserCall, arguments) }),
  )
  case outcome {
    Turn(display, text, skill) -> Ok(#(display, text, skill))
    Data(_) -> Error("input command did not produce a turn")
  }
}

/// Runs one command and applies the caller policy. A user invocation of a
/// `user_turn` command submits its turn through state and otherwise returns
/// data; a model invocation may never submit a turn.
fn run(
  command: Command(Context),
  context: Context,
  caller: Caller,
  client: String,
  args: Dict(String, String),
) -> Result(Outcome, String) {
  use args <- result.try(check_arguments(command, args))
  use _ <- result.try(case caller, command.model_callable {
    ModelCall, False -> Error(command.name <> " is not callable from the model")
    _, _ -> Ok(Nil)
  })
  use outcome <- result.try(
    albedo_protect.guarded(fn() { command.run(context, caller, args) }),
  )
  case caller, outcome {
    ModelCall, Turn(..) ->
      Error(
        command.name
        <> " submits a user turn, so the model cannot run it. Ask the user to run it.",
      )
    UserCall, Turn(display, text, skill) if command.user_turn -> {
      use _ <- result.try(
        context.state(Submit(display, text, client))
        |> result.map_error(state_error_text)
        |> result.replace(Nil),
      )
      Ok(Turn(display, text, skill))
    }
    UserCall, Turn(..) ->
      Error(command.name <> " returned a turn but is not a user-turn command")
    UserCall, Data(_) if command.user_turn ->
      Error(command.name <> " is a user-turn command but returned data")
    _, data -> Ok(data)
  }
}

fn command_json(command: Command(context), method: String) -> json.Json {
  json.object([
    #("name", json.string(command.name)),
    #("description", json.string(command.description)),
    #("method", json.string(method)),
    #("usage", json.string(usage(command))),
    #(
      "arguments",
      json.array(command.arguments, fn(argument) {
        let fields = [
          #("name", json.string(argument.name)),
          #("description", json.string(argument.description)),
          #("required", json.bool(argument.required)),
        ]
        json.object(case argument.choices {
          [] -> fields
          choices ->
            list.append(fields, [#("choices", json.array(choices, json.string))])
        })
      }),
    ),
    #("modelCallable", json.bool(command.model_callable)),
    #("userTurn", json.bool(command.user_turn)),
    #("page", json.bool(command.page)),
    #(
      "skill",
      json.bool(case command.skill_activation {
        Some(_) -> True
        None -> False
      }),
    ),
  ])
}

fn method_for(
  methods: Dict(String, String),
  command: Command(context),
) -> String {
  dict.get(methods, command.name)
  |> result.unwrap(method_name(command.name))
}

/// Encode command metadata for clients and the kernel binding.
/// This does not invoke command handlers.
fn catalog_json(commands: List(Command(context))) -> json.Json {
  let methods = method_names(commands)
  json.array(commands, fn(command) {
    command_json(command, method_for(methods, command))
  })
}

/// Metadata-only startup context so the model knows the catalog before it can
/// call it, minted from the same list as the typed bindings. An empty catalog
/// adds nothing to the request.
pub fn context_block(commands: List(Command(context))) -> String {
  use <- bool.guard(when: list.is_empty(commands), return: "")
  let methods = method_names(commands)
  let #(skills, others) =
    list.partition(commands, fn(command) {
      option.is_some(command.skill_activation)
    })
  let rows = list.map(others, format_command_row(_, methods))
  // The skills context describes each skill; naming its method is enough.
  let rows = case skills {
    [] -> rows
    _ ->
      list.append(rows, [
        "  skills, each `/name [arguments]` and described in <available_skills>: "
        <> string.join(
          list.map(skills, fn(command) {
            command.name <> " (" <> method_for(methods, command) <> ")"
          }),
          ", ",
        ),
      ])
  }
  let rows = string.join(rows, "\n")
  "Session commands are exposed through the async `commands` object. Every"
  <> " model-callable command is a typed method (commands.<method>(...));"
  <> " commands.catalog() lists the current catalog with argument details, and"
  <> " help(commands.<method>) shows one command's help. commands.invoke(name, arguments)"
  <> " runs any model-callable command by its slash name, including one added by a"
  <> " session reload after the kernel started. Invoking a command returns data and never"
  <> " submits a turn; a refusal raises CommandsError.\n<session_commands>\n"
  <> rows
  <> "\n</session_commands>"
}

fn format_command_row(
  command: Command(context),
  methods: Dict(String, String),
) -> String {
  let availability = case command.model_callable {
    True -> " (method: " <> method_for(methods, command) <> ")"
    False -> " (user only)"
  }
  "  " <> usage(command) <> availability <> ": " <> command.description
}

/// Answer one `commands.*` kernel route call over one materialized command
/// list, with `context` bound to the calling session. `commands.list` answers
/// from the captured list alone, so it can serve kernel boot. `commands.run`
/// executes outside any session actor.
pub fn respond(
  commands: List(Command(Context)),
  context: Context,
  method: String,
  args: decode.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "commands.list" -> Ok(catalog_json(commands))
    "commands.run" -> run_request(commands, context, args)
    _ -> Error(#("commands", "unknown commands operation"))
  }
}

fn run_request(
  commands: List(Command(Context)),
  context: Context,
  args: decode.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case decode_run(["name", "args", "arguments"], args) {
    Error(message) -> Error(#("commands", message))
    Ok(#(name, supplied, raw)) ->
      case call(commands, context, ModelCall, "kernel", name, supplied, raw) {
        Ok(Data(value)) -> Ok(value)
        Ok(Turn(..)) ->
          Error(#("commands", "command submitted a turn from the model"))
        Error(message) -> Error(#("commands", message))
      }
  }
}

/// Decode one run request strictly: unknown fields fail, non-string argument
/// values fail, and `arguments` (raw text) and `args` (declared names) are
/// mutually exclusive at `call`.
fn decode_run(
  allowed: List(String),
  args: decode.Dynamic,
) -> Result(#(String, Dict(String, String), String), String) {
  let decoder = {
    use fields <- decode.then(decode.dict(decode.string, decode.dynamic))
    use name <- decode.field("name", decode.string)
    use supplied <- decode.optional_field(
      "args",
      dict.new(),
      decode.dict(decode.string, decode.string),
    )
    use raw <- decode.optional_field("arguments", "", decode.string)
    use _ <- decode.then(case unknown_fields(fields, allowed) {
      [] -> decode.success(Nil)
      names ->
        decode.failure(Nil, "unknown fields: " <> string.join(names, ", "))
    })
    decode.success(#(name, supplied, raw))
  }
  decode.run(args, decoder)
  |> result.map_error(fn(errors) {
    list.first(errors)
    |> result.map(fn(error) { error.expected })
    |> result.unwrap("invalid commands run request")
  })
}

fn unknown_fields(
  fields: Dict(String, decode.Dynamic),
  allowed: List(String),
) -> List(String) {
  fields
  |> dict.keys
  |> list.filter(fn(key) { !list.contains(allowed, key) })
  |> list.sort(string.compare)
}
