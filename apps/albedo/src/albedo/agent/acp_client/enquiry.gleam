//// Asking an agent what it offers, without a turn. An agent names its
//// models and their thought levels in the options of a conversation, so
//// `ask` starts the agent, opens one conversation that is given no MCP
//// server and no prompt, keeps what it reported for the profile (`offers`),
//// has the agent close the conversation and ends the agent. Nothing is
//// sent to a model.
////
//// A person setting a profile up waits for the answer in a form, and may
//// have to sign in to the agent meanwhile, so `begin` asks in a process of
//// its own and keeps how far it got under the profile's name, for the form
//// to read (`progress`) and to give up (`cancel`).

import albedo/agent/acp_client/connection
import albedo/agent/acp_client/keeper
import albedo/agent/acp_client/offers.{type Offers}
import albedo/agent/acp_client/sign_in.{type SignIn}
import albedo_env/log
import albedo_file
import albedo_process
import albedo_process/registry.{type Registry}
import albedo_protect
import albedo_sdk/extension
import albedo_sdk/store
import gleam/bool
import gleam/dict
import gleam/erlang/atom.{type Atom}
import gleam/erlang/process.{type Pid}
import gleam/list
import gleam/option.{None, Some}
import gleam/result

/// How long a runner that was killed may take to be gone.
const end_wait_ms = 5000

/// The most agents asked at once. Each one is a running program.
pub const most_running = 4

/// The agent a profile names, saved or still being set up.
pub type Agent {
  Agent(
    profile: String,
    /// The profile's command as it is written, which `offers` keeps beside
    /// what the agent reported.
    command: List(String),
    launch: extension.AgentLaunch,
  )
}

/// What `agent` offers, asked of it now and kept for its profile under
/// `home`: no models for an agent that has no model setting. `how` says whether an agent that wants a sign-in is asked to
/// sign the person in. The agent runs in `<home>/acp/enquiries`, away from
/// any project, and is gone when this returns. A caller that is killed
/// meanwhile takes the agent with it.
pub fn ask(
  home: String,
  ledger: store.Store,
  agent: Agent,
  how: SignIn,
) -> Result(Offers, String) {
  let cwd = albedo_file.join(home, "acp/enquiries")
  use _ <- result.try(
    albedo_file.ensure_directory(cwd)
    |> result.map_error(fn(failed) {
      "could not make " <> cwd <> ": " <> albedo_file.describe(failed.reason)
    }),
  )
  let kept = keeper.start(process.self())
  let asked =
    keeper.scratch(
      kept,
      keeper.Spec(
        ledger:,
        session: "",
        profile: agent.profile,
        launch: connection.Launch(
          agent.launch.executable,
          agent.launch.arguments,
          agent.launch.environment,
          cwd,
        ),
        system: "",
        wanted: [],
        offered: fn(reported) {
          case offers.record(home, agent.profile, agent.command, reported) {
            Ok(Nil) -> Nil
            Error(why) ->
              log.warning(
                "what profile " <> agent.profile <> "'s agent offers: " <> why,
              )
          }
        },
        sign_in: how,
      ),
    )
  case asked {
    Ok(scratch) -> keeper.dismiss(kept, scratch)
    Error(_) -> Nil
  }
  keeper.end(kept)
  case asked {
    // An agent with no model setting names none, and its model is typed.
    Ok(_) ->
      offers.read(home, agent.profile, agent.command)
      |> option.unwrap(offers.Offers(agent.command, [], dict.new()))
      |> Ok
    Error(keeper.Failed(why)) -> Error(why)
    Error(keeper.Stopped) -> Error("asking the agent was stopped")
  }
}

/// How far an enquiry got.
pub type Progress {
  /// The agent is being started and asked.
  Asking
  /// The agent waits for the person to sign in to it. `note` says where.
  SigningIn(note: String)
  Answered(Offers)
  /// `reason` says what to do about it.
  Failed(reason: String)
  Cancelled
}

type Enquiry {
  Enquiry(agent: Agent, runner: Pid, progress: Progress)
}

fn enquiries() -> Registry(#(String, String), Enquiry) {
  registry.new(table())
}

fn table() -> Atom {
  atom.create("albedo_acp_client_enquiries")
}

/// Why `begin` started nothing.
pub type Refused {
  /// `most_running` agents are being asked already.
  Busy
}

/// Asks `agent` in a process of its own, signing the person in through the
/// agent when it wants that, and answers how far the enquiry is. One that
/// is already running for the same profile and agent is joined. Any other
/// enquiry of the profile is replaced: a running one is given up, and a
/// finished one is asked again. `note` is what a person is told while the
/// agent waits for their sign-in.
pub fn begin(
  home: String,
  ledger: store.Store,
  agent: Agent,
  advice: String,
  note: String,
) -> Result(Progress, Refused) {
  let key = #(home, agent.profile)
  let running = case registry.lookup(enquiries(), key) {
    Ok(Enquiry(agent: asked, ..) as enquiry) if asked == agent ->
      case current(enquiry) {
        Asking as progress | SigningIn(_) as progress -> Some(progress)
        Answered(_) | Failed(_) | Cancelled -> None
      }
    _ -> None
  }
  use <- option.lazy_unwrap(option.map(running, Ok))
  cancel(home, agent.profile)
  use <- bool.guard(count_running() >= most_running, Error(Busy))
  let started = process.new_subject()
  let runner =
    process.spawn_unlinked(fn() {
      // Its entry is written before it asks, so what it learns never lands
      // under an entry that is not its own.
      let go = process.new_subject()
      process.send(started, go)
      process.receive_forever(go)
      asked(key, home, ledger, agent, advice, note)
    })
  let go = process.receive_forever(started)
  registry.register(enquiries(), key, Enquiry(agent, runner, Asking))
  process.send(go, Nil)
  Ok(Asking)
}

/// Asks `agent` in the calling runner and records what its enquiry reached.
fn asked(
  key: #(String, String),
  home: String,
  ledger: store.Store,
  agent: Agent,
  advice: String,
  note: String,
) -> Nil {
  let runner = process.self()
  let how =
    sign_in.ThroughAgent(
      advice:,
      patience_ms: sign_in.patience_ms,
      waiting: fn() { reached(key, agent, runner, SigningIn(note)) },
    )
  reached(key, agent, runner, case ask(home, ledger, agent, how) {
    Ok(offers) -> Answered(offers)
    Error(why) -> Failed(why)
  })
}

/// How far the enquiry of `profile` got, when one was begun since the
/// daemon started.
pub fn progress(home: String, profile: String) -> Result(Progress, Nil) {
  registry.lookup(enquiries(), #(home, profile)) |> result.map(current)
}

/// What `enquiry` reached. One whose runner died before it said has failed.
fn current(enquiry: Enquiry) -> Progress {
  case enquiry.progress, process.is_alive(enquiry.runner) {
    Asking, False | SigningIn(_), False ->
      Failed("asking the agent stopped before it answered. Try again")
    progress, _ -> progress
  }
}

/// Gives a running enquiry of `profile` up, ending its agent and with it a
/// sign-in the agent waits for. One that finished stays as it is.
pub fn cancel(home: String, profile: String) -> Nil {
  let key = #(home, profile)
  case registry.lookup(enquiries(), key) {
    Ok(Enquiry(agent:, runner:, progress: Asking))
    | Ok(Enquiry(agent:, runner:, progress: SigningIn(_))) -> {
      // The runner owns the agent's keeper, which ends the agent with it.
      let down = process.monitor(runner)
      albedo_process.unlink_and_kill(runner)
      let _gone =
        process.new_selector()
        |> process.select_specific_monitor(down, fn(_) { Nil })
        |> process.selector_receive(end_wait_ms)
      registry.register(enquiries(), key, Enquiry(agent, runner, Cancelled))
    }
    _ -> Nil
  }
}

/// Records what `runner`'s enquiry reached, unless it was replaced or given
/// up meanwhile.
fn reached(
  key: #(String, String),
  agent: Agent,
  runner: Pid,
  progress: Progress,
) -> Nil {
  case registry.lookup(enquiries(), key) {
    Ok(Enquiry(runner: mine, progress: Asking, ..))
      | Ok(Enquiry(runner: mine, progress: SigningIn(_), ..))
      if mine == runner
    -> registry.register(enquiries(), key, Enquiry(agent, runner, progress))
    _ -> Nil
  }
}

fn count_running() -> Int {
  // Reading a table nobody made yet raises.
  albedo_protect.rescue(fn() { tab2list(table()) })
  |> result.unwrap([])
  |> list.count(fn(row) {
    case current(row.1) {
      Asking | SigningIn(_) -> True
      Answered(_) | Failed(_) | Cancelled -> False
    }
  })
}

@external(erlang, "ets", "tab2list")
fn tab2list(table: Atom) -> List(#(#(String, String), Enquiry))
