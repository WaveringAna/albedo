//// The daemon's Discord gateway owner: one bot process per enabled bot while
//// the discord extension is deliverable for its session. It keeps each bot's
//// live state, restarts a crashed process with backoff, kills and restarts
//// one that stops writing the lines it promised, never restarts one that
//// reported a fatal failure until its token or enabled flag changes, and
//// turns the messages a process reports into letters.
////
//// Startup creates the `Manager` handle and passes it to the routes, service,
//// and transfer adapter it returns. The handle names the actor with a name made
//// fresh at startup, so a restarted manager answers the same handle and no
//// other code can find it.

import albedo_bytes/scalars
import albedo_clock
import albedo_ext_discord/actions/interactions
import albedo_ext_discord/gateway/config
import albedo_ext_discord/gateway/port
import albedo_ext_discord/gateway/typing
import albedo_ext_discord/ledger
import albedo_ext_discord/messages/ingest
import albedo_ext_discord/messages/memory
import albedo_ext_discord/messages/outbound
import albedo_ext_discord/messages/refs
import albedo_http/route
import albedo_process/actor_call
import albedo_questions/ledger as questions
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/input
import albedo_sdk/log
import albedo_sdk/network
import albedo_sdk/network_context
import albedo_sdk/peers
import albedo_sdk/session_info
import albedo_sdk/settings
import albedo_sdk/storage
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/set.{type Set}
import gleam/string

/// Announces committed bot changes to clients. The manager holds
/// `extension.Startup.invalidate`, and the service uses
/// `extension.Daemon.invalidate`.
pub type Invalidate =
  fn(List(String), List(String), Bool) -> Nil

pub type User {
  User(id: String, username: String)
}

pub type Status {
  Status(
    state: String,
    detail: Option(String),
    user: Option(User),
    application_id: Option(String),
  )
}

/// The running manager, for the extension's routes, service, and transfer
/// adapter. Startup creates it, so it belongs to one store.
pub opaque type Manager {
  Manager(name: process.Name(Message))
}

pub opaque type Message {
  /// `fired` is when the timer was due, on the monotonic clock.
  Tick(fired: Int)
  Reconcile(reply: Subject(Nil))
  /// `at` is when the line arrived from the process.
  Line(bot: String, generation: Int, line: String, at: Int)
  Down(process.Down)
  MemoryReply(
    session: String,
    bot: String,
    channel: String,
    message: String,
    reply: Subject(Result(port.Bot, String)),
  )
  Lookup(bot: String, reply: Subject(#(Option(port.Bot), Status)))
  Snapshot(reply: Subject(Dict(String, Status)))
  Retype(Retyping)
  TurnFailed(session: String, reason: String)
  NoticeCount(reply: Subject(Int))
}

/// What changes where a bot shows itself typing.
type Retyping {
  TurnStarted(session: String)
  Responding(session: String)
  Writing(session: String, code: String)
  Called(session: String)
  TurnEnded(session: String, cancelled: Bool)
  Sent(bot: String, channel: String)
}

type Notice {
  Notice(told: Set(String), failed: Bool)
}

type Live {
  Live(
    token: String,
    route: Result(route.Route, String),
    bot: Option(port.Bot),
    generation: Int,
    status: Status,
    failures: Int,
    retry_at: Int,
    fatal: Bool,
    session: String,
    typing: typing.Typing,
    /// When the process last wrote a line.
    heard_at: Int,
    /// How often the process promised to write, once it has said.
    alive_every: Option(Int),
  )
}

type State {
  State(
    db: storage.Storage,
    home: String,
    /// Where ingested messages and reactions are posted.
    inbox: input.Inbox,
    /// Announces committed bot changes to clients.
    invalidate: Invalidate,
    /// Whether the discord extension may deliver for `session`.
    deliverable: fn(String) -> Bool,
    debounce_ms: Int,
    typing_mode: String,
    /// Starts a bot process: `port.open` outside tests.
    open: port.Opener,
    memory: Option(memory.Hooks),
    self: Subject(Message),
    bots: Dict(String, Live),
    notices: Dict(String, Notice),
    generation: Int,
  )
}

/// How often the manager rereads bots and selection.
const tick_ms = 2000

/// How many of its promised lines a bot process may miss before the manager
/// takes it for stuck and restarts it.
const silent_intervals = 8

/// The longest restart pause after repeated crashes.
const backoff_limit_ms = 60_000

/// How long a request to a bot process may wait for its reply.
const request_timeout = 15_000

const catch_up_timeout = 60_000

/// A handle for a manager that `start` has yet to run.
pub fn new() -> Manager {
  Manager(process.new_name("albedo_discord_manager"))
}

/// The manager's current process, while one runs.
pub fn pid(manager: Manager) -> Result(Pid, Nil) {
  process.named(manager.name)
}

/// Starts the manager under `manager`'s name, as its supervisor does again
/// after a crash.
pub fn start(
  manager: Manager,
  db: storage.Storage,
  inbox: input.Inbox,
  invalidate: Invalidate,
  deliverable: fn(String) -> Bool,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  start_with_memory(manager, db, inbox, invalidate, deliverable, None)
}

/// Starts the gateway with a consumer for approved external messages.
fn start_with_memory(
  manager: Manager,
  db: storage.Storage,
  inbox: input.Inbox,
  invalidate: Invalidate,
  deliverable: fn(String) -> Bool,
  memory: Option(memory.Hooks),
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  start_with(
    manager,
    db,
    settings.home(),
    inbox,
    invalidate,
    deliverable,
    port.open,
    memory,
  )
}

/// `start_with_memory`, reading credentials under `home` and starting bot
/// processes with `open`.
pub fn start_with(
  manager: Manager,
  db: storage.Storage,
  home: String,
  inbox: input.Inbox,
  invalidate: Invalidate,
  deliverable: fn(String) -> Bool,
  open: port.Opener,
  memory: Option(memory.Hooks),
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  actor.new_with_initialiser(5000, fn(self) {
    process.send(self, Tick(albedo_clock.monotonic_ms()))
    Ok(
      actor.initialised(State(
        db,
        home,
        inbox,
        invalidate,
        deliverable,
        // The queued reconciliation reads settings before launching any bot.
        config.default_debounce,
        "thinking",
        open,
        memory,
        self,
        dict.new(),
        dict.new(),
        0,
      ))
      |> actor.returning(self)
      |> actor.selecting(
        process.new_selector()
        |> process.select(self)
        |> process.select_monitors(Down),
      ),
    )
  })
  |> actor.on_message(handle)
  |> actor.named(manager.name)
  |> actor.start
}

fn subject(manager: Manager) -> Subject(Message) {
  process.named_subject(manager.name)
}

/// Rereads the bots now, after a change the caller made.
pub fn reconcile(manager: Manager) -> Nil {
  let _reconciled =
    actor_call.try_call(subject(manager), request_timeout, Reconcile)
  Nil
}

pub fn status(manager: Manager, bot: String) -> Status {
  lookup(manager, bot).1
}

pub fn statuses(manager: Manager) -> Dict(String, Status) {
  actor_call.try_call(subject(manager), request_timeout, Snapshot)
  |> result.unwrap(dict.new())
}

/// The status of a bot the manager has not reported on.
pub fn unknown() -> Status {
  Status("disabled", Some("the discord manager is not running"), None, None)
}

fn lookup(manager: Manager, bot: String) -> #(Option(port.Bot), Status) {
  actor_call.try_call(subject(manager), request_timeout, Lookup(bot, _))
  |> result.unwrap(#(None, unknown()))
}

/// One request of `fields` to the bot's process; the reply's `result`.
pub fn request(
  manager: Manager,
  bot: String,
  fields: List(#(String, json.Json)),
) -> Result(Dynamic, String) {
  case lookup(manager, bot) {
    #(Some(helper), Status(state: "online", ..)) ->
      port.call(helper, fields, request_timeout)
    #(_, status) ->
      Error(
        "the bot is not online ("
        <> status.state
        <> option.map(status.detail, fn(detail) { ": " <> detail })
        |> option.unwrap("")
        <> ")",
      )
  }
}

/// Tells the manager how a session's turn goes, so its bot shows itself
/// typing where the turn's messages came from, as its typing setting says.
pub fn observe(
  manager: Manager,
  session: String,
  event: extension.SessionEvent,
) -> Nil {
  case event {
    extension.TurnStarted(_) ->
      actor_call.try_send(subject(manager), Retype(TurnStarted(session)))
    extension.Responding ->
      actor_call.try_send(subject(manager), Retype(Responding(session)))
    extension.CallWriting(_, code) ->
      actor_call.try_send(subject(manager), Retype(Writing(session, code)))
    extension.CallSent(_) ->
      actor_call.try_send(subject(manager), Retype(Called(session)))
    extension.TurnFailed(reason) ->
      actor_call.try_send(subject(manager), TurnFailed(session, reason))
    extension.TurnEnded(cancelled) ->
      actor_call.try_send(
        subject(manager),
        Retype(TurnEnded(session, cancelled)),
      )
    _ -> Nil
  }
}

/// How many sessions have an active failure notice; for tests.
@internal
pub fn notice_count(manager: Manager) -> Int {
  actor_call.try_call(subject(manager), request_timeout, NoticeCount)
  |> result.unwrap(0)
}

/// The bot sent in `channel`, which clears its typing indicator there.
pub fn sent(manager: Manager, bot: String, channel: String) -> Nil {
  actor_call.try_send(subject(manager), Retype(Sent(bot, channel)))
}

/// Resolve the live helper only after confirming this reply is still allowed.
pub fn memory_reply(
  manager: Manager,
  session: String,
  bot: String,
  channel: String,
  message: String,
  answer: String,
) -> Result(Nil, peers.ReplyFailure) {
  scalars.chunks(answer, 2000)
  |> list.index_map(fn(part, index) { #(index, part) })
  |> list.try_each(fn(entry) {
    let #(index, part) = entry
    // Once a part went out, Discord has published some of the answer.
    let refused = case index {
      0 -> peers.NotSent
      _ -> peers.MaybeSent
    }
    use helper <- result.try(
      actor_call.try_call(subject(manager), request_timeout, MemoryReply(
        session,
        bot,
        channel,
        message,
        _,
      ))
      |> result.replace_error("Discord manager is unavailable")
      |> result.flatten
      |> result.map_error(refused),
    )
    port.call(
      helper,
      [
        #("op", json.string("send")),
        #("channel_id", json.string(channel)),
        #("content", json.string(part)),
        #("reply_to", json.string(message)),
        #("require_reply", json.bool(True)),
        #("files", json.array([], json.string)),
      ],
      request_timeout,
    )
    |> result.replace(Nil)
    |> result.map_error(peers.MaybeSent)
  })
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  case message {
    Tick(fired) -> {
      albedo_clock.send_after(
        state.self,
        tick_ms,
        Tick(albedo_clock.monotonic_ms() + tick_ms),
      )
      let state = reconciled(restart_silent(state, fired))
      sweep_cards(state)
      actor.continue(dict.fold(state.bots, state, show_typing))
    }
    Retype(retyping) -> actor.continue(retype(state, retyping))
    TurnFailed(session, reason) ->
      actor.continue(failed_turn(state, session, reason))
    NoticeCount(reply) -> {
      process.send(reply, dict.size(state.notices))
      actor.continue(state)
    }
    Reconcile(reply) -> {
      let state = reconciled(state)
      process.send(reply, Nil)
      actor.continue(state)
    }
    Lookup(bot, reply) -> lookup_live_bot(state, bot, reply)
    MemoryReply(session, bot, channel, msg, reply) -> {
      process.send(
        reply,
        permit_memory_reply(state, session, bot, channel, msg),
      )
      actor.continue(state)
    }
    Snapshot(reply) -> {
      process.send(
        reply,
        dict.map_values(state.bots, fn(_, live) { live.status }),
      )
      actor.continue(state)
    }
    Line(bot, generation, line, at) ->
      actor.continue(bot_line(state, bot, generation, line, at))
    Down(process.ProcessDown(pid: pid, ..)) -> bot_process_down(state, pid)
    Down(process.PortDown(..)) -> actor.continue(state)
  }
}

fn bot_process_down(
  state: State,
  pid: process.Pid,
) -> actor.Next(State, Message) {
  let crashed =
    dict.to_list(state.bots)
    |> list.find(fn(entry) {
      option.map({ entry.1 }.bot, port.pid) == Some(pid)
    })
  case crashed {
    Ok(#(bot, live)) ->
      actor.continue(put(
        state,
        bot,
        failed(live, "the bot process stopped unexpectedly"),
      ))
    Error(_) -> actor.continue(state)
  }
}

fn lookup_live_bot(
  state: State,
  bot: String,
  reply: Subject(#(Option(port.Bot), Status)),
) -> actor.Next(State, Message) {
  process.send(reply, case dict.get(state.bots, bot) {
    Ok(live) -> #(live.bot, live.status)
    Error(_) -> #(None, unknown())
  })
  actor.continue(state)
}

fn permit_memory_reply(
  state: State,
  session: String,
  bot: String,
  channel: String,
  msg: String,
) -> Result(port.Bot, String) {
  case dict.get(state.bots, bot), state.deliverable(session) {
    Ok(Live(
      bot: Some(helper),
      token: token,
      status: Status(state: "online", ..),
      ..,
    )),
      True
    -> {
      use current <- result.try(memory.reply_token(
        state.db,
        state.home,
        session,
        bot,
        channel,
        msg,
      ))
      use <- bool.guard(
        when: current != token,
        return: Error("Discord bot credentials changed"),
      )
      Ok(helper)
    }
    _, _ -> Error("Discord bot is unavailable")
  }
}

/// A line from the bot's current process; one from a stopped one is dropped.
fn bot_line(
  state: State,
  bot: String,
  generation: Int,
  line: String,
  at: Int,
) -> State {
  case dict.get(state.bots, bot) {
    Ok(live) if live.generation == generation -> {
      let live = Live(..live, heard_at: at)
      line_from(
        State(..state, bots: dict.insert(state.bots, bot, live)),
        bot,
        live,
        line,
      )
    }
    _ -> state
  }
}

/// Kills each bot process that promised a line every `alive_every` ms and
/// sent none for `silent_intervals` of them by `fired`, and restarts it after
/// the crash pause. The lines that arrived before the tick are handled before
/// it, so a manager held up by its store does not take a healthy process for
/// a stuck one.
fn restart_silent(state: State, fired: Int) -> State {
  dict.fold(state.bots, state, fn(state, bot, live) {
    case live.bot, live.alive_every {
      Some(helper), Some(every) -> {
        let silent = fired - live.heard_at
        use <- bool.guard(silent <= every * silent_intervals, state)
        let reason =
          "the bot process sent nothing for "
          <> int.to_string(silent / 1000)
          <> "s"
        log.warning("discord: bot " <> bot <> ": " <> reason <> "; killing it")
        port.kill(helper)
        put(state, bot, failed(Live(..live, generation: 0), reason))
      }
      _, _ -> state
    }
  })
}

fn retype(state: State, retyping: Retyping) -> State {
  case retyping {
    TurnStarted(session) -> turned(state, session, typing.started)
    Responding(session) -> respond(state, session)
    Writing(session, code) -> writing(state, session, code)
    Called(session) -> called(state, session)
    TurnEnded(session, cancelled) ->
      turned(finish_notice(state, session, cancelled), session, typing.ended(
        _,
        waiting(state, session),
      ))
    Sent(bot, channel) -> retyped(state, bot, typing.sent(_, channel))
  }
}

fn respond(state: State, session: String) -> State {
  case state.typing_mode {
    "thinking" -> turned(state, session, typing.responding)
    _ -> state
  }
}

fn writing(state: State, session: String, code: String) -> State {
  case state.typing_mode {
    "tool" -> turned(state, session, typing.responding)
    "send" ->
      case string.contains(code, "discord.send(") {
        True -> turned(state, session, typing.responding)
        False -> state
      }
    _ -> state
  }
}

fn called(state: State, session: String) -> State {
  case state.typing_mode {
    "thinking" -> state
    _ -> turned(state, session, typing.called)
  }
}

type Target {
  Channel(channel: String)
  OwnerDm(user: String)
  Nowhere
}

fn notice_of(state: State, session: String) -> Notice {
  dict.get(state.notices, session)
  |> result.unwrap(Notice(set.new(), False))
}

fn finish_notice(state: State, session: String, cancelled: Bool) -> State {
  case dict.get(state.notices, session) {
    Error(_) -> state
    Ok(notice) ->
      case cancelled, notice.failed {
        False, False ->
          State(..state, notices: dict.delete(state.notices, session))
        _, _ ->
          State(
            ..state,
            notices: dict.insert(
              state.notices,
              session,
              Notice(notice.told, False),
            ),
          )
      }
  }
}

fn failed_turn(state: State, session: String, reason: String) -> State {
  case ledger.for_session_at(state.db, state.home, session) {
    Error(_) -> state
    Ok(bot) -> {
      let notice = notice_of(state, session)
      let #(target, author) = failure_target(state, session, bot)
      let state =
        State(
          ..state,
          notices: dict.insert(
            state.notices,
            session,
            Notice(notice.told, True),
          ),
        )
      case set.contains(notice.told, author) {
        True -> state
        False -> {
          let told = set.insert(notice.told, author)
          let state =
            State(
              ..state,
              notices: dict.insert(state.notices, session, Notice(told, True)),
            )
          send_failure(state, bot, target, reason)
        }
      }
    }
  }
}

fn failure_target(
  state: State,
  session: String,
  bot: ledger.Bot,
) -> #(Target, String) {
  case storage.snapshot(state.db, refs.last_person_message(_, bot.id)) {
    Ok(Some(message)) -> {
      let target = case
        message.author == bot.owner_id && bot.owner_id != "" && !message.named
      {
        True -> OwnerDm(bot.owner_id)
        False -> Channel(message.channel)
      }
      #(target, message.author)
    }
    Ok(None) -> owner_target(bot)
    Error(why) -> {
      log.warning(
        "discord: turn failed notice for session "
        <> session
        <> ": cannot find the last message: "
        <> why,
      )
      owner_target(bot)
    }
  }
}

fn owner_target(bot: ledger.Bot) -> #(Target, String) {
  case bot.owner_id {
    "" -> #(Nowhere, "")
    owner -> #(OwnerDm(owner), owner)
  }
}

fn send_failure(
  state: State,
  bot: ledger.Bot,
  target: Target,
  reason: String,
) -> State {
  case target {
    Nowhere -> state
    Channel(channel) -> {
      let text = failure_text(False, reason)
      deliver_failure(
        state,
        bot,
        [
          #("op", json.string("send")),
          #("channel_id", json.string(channel)),
          #("content", json.string(text)),
          #("reply_to", json.null()),
          #("files", json.array([], json.string)),
        ],
        text,
      )
    }
    OwnerDm(user) -> {
      let text = failure_text(True, reason)
      deliver_failure(
        state,
        bot,
        [
          #("op", json.string("dm")),
          #("user_id", json.string(user)),
          #("content", json.string(text)),
          #("files", json.array([], json.string)),
        ],
        text,
      )
    }
  }
}

fn deliver_failure(
  state: State,
  bot: ledger.Bot,
  request: List(#(String, json.Json)),
  content: String,
) -> State {
  case dict.get(state.bots, bot.id) {
    Error(_) -> offline_failure(state, bot, "bot is offline")
    Ok(live) ->
      case live.bot, live.status.state {
        Some(helper), "online" ->
          send_failure_to_bot(state, bot, helper, request, content)
        _, _ -> offline_failure(state, bot, "bot is " <> live.status.state)
      }
  }
}

fn offline_failure(state: State, bot: ledger.Bot, why: String) -> State {
  log.warning(
    "discord: turn failed notice not sent for session "
    <> bot.session
    <> ": "
    <> why,
  )
  state
}

fn send_failure_to_bot(
  state: State,
  bot: ledger.Bot,
  helper: port.Bot,
  request: List(#(String, json.Json)),
  content: String,
) -> State {
  let db = state.db
  let self = state.self
  network_context.spawn_unlinked(fn() {
    let asked =
      outbound.send(db, bot, request, content, fn(fields) {
        port.call(helper, fields, request_timeout)
      })
    case asked {
      Ok(sent) -> process.send(self, Retype(Sent(bot.id, sent.channel)))
      Error(error) ->
        log.warning(
          "discord: turn failed notice failed for session "
          <> bot.session
          <> ": "
          <> outbound.describe(error),
        )
    }
  })
  state
}

const failure_reason_limit = 300

fn failure_text(owner_dm: Bool, reason: String) -> String {
  use <- bool.guard(
    when: !owner_dm,
    return: "-# the turn failed, the reason is in albedo",
  )
  let line =
    reason
    |> string.replace("\n", " ")
    |> string.replace("\r", " ")
    |> string.replace("\t", " ")
    |> string.split(" ")
    |> list.filter(fn(word) { word != "" })
    |> string.join(" ")
    |> scalars.take(failure_reason_limit)
  "-# the turn failed: " <> line
}

/// Changes the typing state of the bot serving `session`, then shows it.
fn turned(
  state: State,
  session: String,
  change: fn(typing.Typing) -> typing.Typing,
) -> State {
  dict.fold(state.bots, state, fn(state, bot, live) {
    case live.session == session {
      True -> {
        let live = Live(..live, typing: change(live.typing))
        show_typing(
          State(..state, bots: dict.insert(state.bots, bot, live)),
          bot,
          live,
        )
      }
      False -> state
    }
  })
}

fn retyped(
  state: State,
  bot: String,
  change: fn(typing.Typing) -> typing.Typing,
) -> State {
  case dict.get(state.bots, bot) {
    Ok(live) ->
      State(
        ..state,
        bots: dict.insert(
          state.bots,
          bot,
          Live(..live, typing: change(live.typing)),
        ),
      )
    Error(Nil) -> state
  }
}

/// Asks Discord to show the bot typing in each channel whose indicator is
/// due, away from the manager.
fn show_typing(state: State, bot: String, live: Live) -> State {
  case live.bot, live.status.state {
    Some(helper), "online" -> {
      let #(next, channels) =
        typing.due(
          live.typing,
          waiting(state, live.session),
          albedo_clock.monotonic_ms(),
        )
      list.each(channels, ask_typing(helper, _))
      State(
        ..state,
        bots: dict.insert(state.bots, bot, Live(..live, typing: next)),
      )
    }
    _, _ -> state
  }
}

/// Which of `letters` still wait in the session's inbox; all of them when the
/// inbox cannot say.
fn waiting(state: State, session: String) -> fn(List(String)) -> List(String) {
  fn(letters) {
    state.inbox.waiting(state.db, session, letters)
    |> result.unwrap(letters)
  }
}

fn ask_typing(helper: port.Bot, channel: String) -> Nil {
  network_context.spawn_unlinked(fn() {
    let asked =
      port.call(
        helper,
        [#("op", json.string("typing")), #("channel_id", json.string(channel))],
        request_timeout,
      )
    case asked {
      Ok(_) -> Nil
      Error(reason) -> log.warning("discord: typing: " <> reason)
    }
  })
  Nil
}

fn put(state: State, bot: String, live: Live) -> State {
  case dict.get(state.bots, bot) {
    Ok(old) if old.status == live.status -> Nil
    _ -> changed(state.invalidate, bot)
  }
  State(..state, bots: dict.insert(state.bots, bot, live))
}

/// Tells clients the bot list and this bot changed. Call it after the change
/// commits.
pub fn changed(invalidate: Invalidate, bot: String) -> Nil {
  invalidate(
    ["/extensions/discord/bots", "/extensions/discord/bots/" <> bot],
    [],
    False,
  )
}

/// A failed read keeps every bot as it is until the next tick, and so does a
/// memory peer that has yet to settle: a bot started before then could deliver
/// a message the peer never captures.
fn reconciled(state: State) -> State {
  let state =
    State(
      ..state,
      debounce_ms: config.debounce_ms(),
      typing_mode: config.typing_mode(),
    )
  let settled = case state.memory {
    Some(hooks) -> hooks.settled()
    None -> True
  }
  use <- bool.guard(!settled, state)
  case ledger.runnable_at(state.db, state.home) {
    Error(_) -> state
    Ok(rows) -> {
      let wanted = list.map(rows, fn(row) { row.id })
      let state = stop_removed_bots(state, wanted)
      let route = network.resolve(network.Discord)
      list.fold(rows, state, fn(state, row) { reconcile_bot(state, route, row) })
    }
  }
}

fn stop_removed_bots(state: State, wanted: List(String)) -> State {
  dict.fold(state.bots, state, fn(acc, bot, live) {
    use <- bool.guard(when: list.contains(wanted, bot), return: acc)
    let _stopped = stop(live)
    changed(acc.invalidate, bot)
    State(
      ..acc,
      bots: dict.delete(acc.bots, bot),
      notices: dict.delete(acc.notices, live.session),
    )
  })
}

/// A bot whose token could not be read keeps the one it runs with, so its
/// enabled flag and standing still apply; one that is not running stays
/// down with the reason until the token reads again.
fn reconcile_bot(
  state: State,
  route: Result(route.Route, String),
  row: ledger.Runnable,
) -> State {
  let current = dict.get(state.bots, row.id)
  case row.token, current {
    Ok(token), _ -> reconcile_with(state, route, row, token)
    Error(_), Ok(Live(bot: Some(_), token:, ..)) ->
      reconcile_with(state, route, row, token)
    Error(reason), _ ->
      case state.deliverable(row.session) && row.enabled {
        False -> reconcile_with(state, route, row, "")
        True -> {
          let live = case current {
            Ok(live) -> stop(live)
            Error(Nil) -> fresh("", route, typing.new())
          }
          put(
            state,
            row.id,
            disabled(live, "bot token could not be read: " <> reason),
          )
        }
      }
  }
}

fn reconcile_with(
  state: State,
  route: Result(route.Route, String),
  row: ledger.Runnable,
  token: String,
) -> State {
  let live = case dict.get(state.bots, row.id) {
    Ok(live) if live.token == token && live.route == route -> live
    Ok(live) -> {
      let _stopped = stop(live)
      fresh(token, route, typing_for(state, row.session))
    }
    Error(_) -> fresh(token, route, typing_for(state, row.session))
  }
  let live = Live(..live, session: row.session)
  case state.deliverable(row.session), row.enabled, token {
    False, _, _ ->
      put(
        state,
        row.id,
        disabled(
          stop(live),
          "the discord extension is disabled for this session; enable it in /extensions",
        ),
      )
    True, False, _ ->
      put(
        state,
        row.id,
        disabled(
          Live(
            ..stop(live),
            fatal: False,
            failures: 0,
            retry_at: albedo_clock.monotonic_ms(),
          ),
          "bot is disabled",
        ),
      )
    True, True, "" ->
      put(
        state,
        row.id,
        Live(
          ..stop(live),
          fatal: False,
          failures: 0,
          retry_at: albedo_clock.monotonic_ms(),
          status: Status(
            "disabled",
            Some("bot token missing; edit the bot to add a token"),
            None,
            None,
          ),
        ),
      )
    True, True, _ ->
      case live.route {
        Error(reason) -> put(state, row.id, disabled(stop(live), reason))
        Ok(route) ->
          case
            live.bot,
            live.fatal,
            albedo_clock.monotonic_ms() >= live.retry_at
          {
            Some(_), _, _ | None, True, _ | None, False, False ->
              put(state, row.id, live)
            None, False, True -> launch(state, row.id, live, route)
          }
      }
  }
}

fn fresh(
  token: String,
  route: Result(route.Route, String),
  typing: typing.Typing,
) -> Live {
  let now = albedo_clock.monotonic_ms()
  Live(
    token,
    route,
    None,
    0,
    Status("connecting", None, None, None),
    0,
    now,
    False,
    "",
    typing,
    now,
    None,
  )
}

/// A bot whose session's turn is already running starts preparing, as if it
/// heard `TurnStarted`, so the turn's later `Responding` is not dropped.
fn typing_for(state: State, session: String) -> typing.Typing {
  case turn_running(state.db, session) {
    True -> typing.started(typing.new())
    False -> typing.new()
  }
}

/// Whether the session's last committed turn stage says a turn is running:
/// `model` or `tool`; `idle` and `interrupted` say none is.
fn turn_running(db: storage.Storage, session: String) -> Bool {
  case history.sessions(db, "", False, False) {
    Ok(sessions) ->
      list.any(sessions, fn(entry) {
        let info = entry.0
        info.id == session
        && {
          case info.stage {
            session_info.Model | session_info.Tool -> True
            _ -> False
          }
        }
      })
    Error(_) -> False
  }
}

fn disabled(live: Live, detail: String) -> Live {
  Live(
    ..live,
    status: Status(..live.status, state: "disabled", detail: Some(detail)),
  )
}

/// Closes the process and drops its lines still in flight: launched
/// generations start at 1, so none matches 0.
fn stop(live: Live) -> Live {
  case live.bot {
    Some(helper) -> port.close(helper)
    None -> Nil
  }
  Live(..live, bot: None, generation: 0)
}

fn launch(state: State, bot: String, live: Live, route: route.Route) -> State {
  let generation = state.generation + 1
  let self = state.self
  let state = State(..state, generation: generation)
  case
    state.open(
      [
        #("ALBEDO_DISCORD_TOKEN", live.token),
        #("ALBEDO_OUTBOUND_PROXY", json.to_string(network.encode(route))),
      ],
      fn(line) {
        process.send(
          self,
          Line(bot, generation, line, albedo_clock.monotonic_ms()),
        )
      },
    )
  {
    Ok(helper) -> {
      let _monitor = process.monitor(port.pid(helper))
      put(
        state,
        bot,
        Live(
          ..live,
          bot: Some(helper),
          generation: generation,
          status: Status(..live.status, state: "connecting", detail: None),
          heard_at: albedo_clock.monotonic_ms(),
          alive_every: None,
        ),
      )
    }
    Error(reason) ->
      put(state, bot, failed(Live(..live, generation: generation), reason))
  }
}

/// A process that died on its own comes back after a doubling pause.
fn failed(live: Live, reason: String) -> Live {
  let failures = live.failures + 1
  let pause =
    int.min(
      backoff_limit_ms,
      1000 * int.bitwise_shift_left(1, int.min(failures - 1, 6)),
    )
  Live(
    ..live,
    bot: None,
    failures: failures,
    retry_at: albedo_clock.monotonic_ms() + pause,
    status: Status(
      ..live.status,
      state: "reconnecting",
      detail: Some(
        reason <> "; restarting in " <> int.to_string(pause / 1000) <> "s",
      ),
    ),
  )
}

type Event {
  Reported(Status)
  Interacted(interactions.Interaction)
  Fatal(String)
  Seen(ingest.Message)
  Typing(channel: String, author: String)
  Reacted(ingest.Reaction)
  Exited(Int)
  Alive(every_ms: Int)
}

fn event_decoder() -> decode.Decoder(Event) {
  use kind <- decode.field("type", decode.string)
  case kind {
    "status" -> {
      use state <- decode.field("state", decode.string)
      use detail <- decode.optional_field(
        "detail",
        None,
        decode.optional(decode.string),
      )
      use user <- decode.optional_field(
        "user",
        None,
        decode.optional({
          use id <- decode.field("id", decode.string)
          use username <- decode.optional_field("username", "", decode.string)
          decode.success(User(id, username))
        }),
      )
      use application <- decode.optional_field(
        "application_id",
        None,
        decode.optional(decode.string),
      )
      decode.success(Reported(Status(state, detail, user, application)))
    }
    "fatal" -> {
      use detail <- decode.field("detail", decode.string)
      decode.success(Fatal(detail))
    }
    "message" -> {
      use message <- decode.field("message", ingest.decoder())
      decode.success(Seen(message))
    }
    "interaction" -> {
      use interaction <- decode.field("interaction", interactions.decoder())
      decode.success(Interacted(interaction))
    }
    "typing" -> {
      use channel <- decode.field("channel_id", decode.string)
      use author <- decode.field("user_id", decode.string)
      decode.success(Typing(channel, author))
    }
    "reaction" -> {
      use reaction <- decode.field("reaction", ingest.reaction_decoder())
      decode.success(Reacted(reaction))
    }
    "exited" -> {
      use status <- decode.field("status", decode.int)
      decode.success(Exited(status))
    }
    "alive" -> {
      use every <- decode.field("every_ms", decode.int)
      decode.success(Alive(every))
    }
    _ -> decode.failure(Exited(-1), "event")
  }
}

fn line_from(state: State, bot: String, live: Live, line: String) -> State {
  case json.parse(line, event_decoder()) {
    Error(_) -> state
    Ok(Reported(reported)) -> reported_status(state, bot, live, reported)
    Ok(Fatal(detail)) ->
      put(
        state,
        bot,
        Live(
          ..live,
          fatal: True,
          status: Status(..live.status, state: "failed", detail: Some(detail)),
        ),
      )
    Ok(Exited(code)) -> put(state, bot, exited(live, code))
    Ok(Seen(message)) -> ingest_message(state, bot, live, message)
    Ok(Interacted(interaction)) -> {
      case live.bot {
        Some(helper) -> interacted(state, bot, helper, interaction)
        None -> Nil
      }
      state
    }
    Ok(Typing(channel, author)) ->
      ingest_typing(state, bot, live, channel, author)
    Ok(Reacted(reaction)) -> record_reaction(state, bot, live, reaction)
    Ok(Alive(every)) -> put(state, bot, Live(..live, alive_every: Some(every)))
  }
}

/// A process that exited after reporting a fatal failure stays down; any
/// other comes back after the crash pause.
fn exited(live: Live, code: Int) -> Live {
  case live.fatal {
    True -> Live(..live, bot: None)
    False ->
      failed(live, "the bot process exited with status " <> int.to_string(code))
  }
}

fn reported_status(
  state: State,
  bot: String,
  live: Live,
  reported: Status,
) -> State {
  let status =
    Status(
      ..reported,
      user: option.or(reported.user, live.status.user),
      application_id: option.or(
        reported.application_id,
        live.status.application_id,
      ),
    )
  let live = case reported.state {
    "online" -> {
      online(state.db, bot, live, status)
      Live(..live, failures: 0)
    }
    _ -> live
  }
  put(state, bot, Live(..live, status: status))
}

fn ingest_message(
  state: State,
  bot: String,
  live: Live,
  message: ingest.Message,
) -> State {
  let self_id = option.map(live.status.user, fn(user) { user.id })
  case
    ingest.with_memory_at(
      state.db,
      state.home,
      state.inbox,
      bot,
      self_id,
      message,
      state.debounce_ms,
      state.memory,
      Some(live.token),
    )
  {
    Ok(True) ->
      retyped(state, bot, typing.posted(
        _,
        ingest.letter_id(bot, message.id),
        message.channel_id,
      ))
    Ok(False) -> {
      case message.is_dm {
        True -> changed(state.invalidate, bot)
        False -> Nil
      }
      state
    }
    Error(reason) -> {
      log.warning("discord: message " <> message.id <> ": " <> reason)
      state
    }
  }
}

fn ingest_typing(
  state: State,
  bot: String,
  live: Live,
  channel: String,
  author: String,
) -> State {
  let self_id = option.map(live.status.user, fn(user) { user.id })
  case state.debounce_ms > 0 {
    True ->
      case ingest.typing(state.db, state.inbox, bot, self_id, channel, author) {
        Ok(Nil) -> Nil
        Error(reason) -> log.warning("discord: typing: " <> reason)
      }
    False -> Nil
  }
  state
}

fn record_reaction(
  state: State,
  bot: String,
  live: Live,
  reaction: ingest.Reaction,
) -> State {
  let self_id = option.map(live.status.user, fn(user) { user.id })
  case ingest.ingest_reaction(state.db, state.inbox, bot, self_id, reaction) {
    Ok(_) -> Nil
    Error(reason) ->
      log.warning("discord: reaction " <> reaction.id <> ": " <> reason)
  }
  state
}

/// Answers a click on a question card away from the manager, which Discord
/// gives three seconds: the ledger work and the reply both leave this actor.
fn interacted(
  state: State,
  bot: String,
  helper: port.Bot,
  interaction: interactions.Interaction,
) -> Nil {
  let State(db:, inbox:, invalidate:, ..) = state
  network_context.spawn_unlinked(fn() {
    let interactions.Response(body, changed) =
      interactions.respond(db, inbox, bot, interaction)
    case changed {
      Some(session) ->
        invalidate([questions.session_url(session)], [session], False)
      None -> Nil
    }
    case
      port.call(
        helper,
        [
          #("op", json.string("interaction_reply")),
          #("interaction_id", json.string(interaction.id)),
          #("token", json.string(interaction.token)),
          #("response", body),
        ],
        request_timeout,
      )
    {
      Ok(_) -> Nil
      Error(reason) -> log.warning("discord: interaction: " <> reason)
    }
  })
  Nil
}

/// Redraws the cards whose sets settled somewhere else. Each edit runs away
/// from the manager, and a card is closed once Discord has taken its edit or
/// said the message is gone.
fn sweep_cards(state: State) -> Nil {
  use stale <- list.each(interactions.sweep(state.db))
  case dict.get(state.bots, stale.bot) {
    Ok(Live(bot: Some(helper), status: Status(state: "online", ..), ..)) -> {
      let db = state.db
      network_context.spawn_unlinked(fn() {
        case
          port.call(
            helper,
            [
              #("op", json.string("edit_card")),
              #("channel_id", json.string(stale.channel)),
              #("message_id", json.string(stale.message)),
              #("components", stale.components),
            ],
            request_timeout,
          )
        {
          Ok(_) -> interactions.swept(db, stale)
          Error(reason) -> log.warning("discord: card: " <> reason)
        }
      })
      Nil
    }
    _ -> Nil
  }
}

/// READY or RESUMED: record who the bot is, then ask for what it missed.
/// The manager handles a generation's lines in order, so the cursors read
/// here are the ones saved before any live event that follows READY; a
/// catch-up that read them later could start after such an event and skip
/// the messages sent before it.
fn online(db: storage.Storage, bot: String, live: Live, status: Status) -> Nil {
  case status.user {
    Some(user) -> {
      let _recorded =
        ledger.record_identity(
          db,
          bot,
          user.id,
          user.username,
          status.application_id,
        )
      Nil
    }
    None -> Nil
  }
  case live.bot {
    Some(helper) ->
      case ledger.cursors(db, bot) {
        Ok([_, ..] as cursors) -> {
          network_context.spawn_unlinked(fn() { catch_up(helper, cursors) })
          Nil
        }
        _ -> Nil
      }
    None -> Nil
  }
}

/// Asks the bot for each channel's messages after its saved cursor.
fn catch_up(helper: port.Bot, cursors: List(#(String, String))) -> Nil {
  let request = [
    #("op", json.string("catch_up")),
    #(
      "channels",
      json.array(cursors, fn(cursor) {
        json.object([
          #("channel_id", json.string(cursor.0)),
          #("after", json.string(cursor.1)),
        ])
      }),
    ),
  ]
  let _caught_up = port.call(helper, request, catch_up_timeout)
  Nil
}
