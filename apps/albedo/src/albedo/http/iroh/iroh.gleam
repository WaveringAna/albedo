//// Owns the pairing companion's port, ephemeral invitation, browser grants, and
//// the pairing addresses. The decisions about them live in
//// `albedo/http/iroh/pairing`; this actor supplies the clocks and the
//// environment, saves what they return, and runs the companion.
////
//// ## Durability
////
//// The actor holds `grants`, the grants in force, and `unsynced`. The grants
//// file on disk is written by replacing it: a new file is synced, renamed
//// over the old one, and then its directory is synced.
////
//// - After a save that fully succeeds, the file holds `grants` and a crash
////   keeps them. `unsynced` is False.
//// - After a save whose rename succeeded but whose directory sync failed,
////   the file holds `grants`, but a crash could bring back the file before
////   it. The change is in force, so a restart that reads the file sees it,
////   and `unsynced` is True.
//// - After a save that failed before the rename, the file and `grants` keep
////   the grants from before, and the operation is refused.
//// - A restart loads whatever file is there. A file that was loaded counts as
////   unsynced, because the save that put it in place may be the one whose
////   directory sync failed. A missing file needs no sync.
////
//// While `unsynced` is True, every management operation and every redeem
//// first retries the directory sync, and is refused when that fails, even
//// when it would change nothing. So no answer acknowledges a change, or
//// reports one as already done, before a crash can no longer undo it. A
//// local disable is the exception in one way only: it always takes effect
//// and closes the helper, and it still answers with the durability failure.
////
//// ## Relay moves
////
//// A local caller's relay change is saved and takes effect at once: the
//// helper restarts on the new relay. A paired app cannot do that, because
//// its own connection runs through the helper on the old relay, and a lost
//// answer or an unreachable new relay would strand it. Its move is staged:
////
//// 1. Prepare (`PrepareMove`). The actor tells the running helper
////    `move <tag> <relay>`. The helper brings up a second endpoint with the
////    same key on the new relay, beside the one in use, and reports
////    `online <tag>`. The actor then answers the app, over its old
////    connection, with the new relay and a one-time token. Nothing is saved,
////    and other paired apps notice nothing.
//// 2. Prove. The app connects through the new relay with its key, keeping
////    its old connection, and confirms (`ConfirmMove`) over the new one. The
////    helper names the relay of each forwarded request's connection, and the
////    confirmation counts only from the app that asked, with its token,
////    through the new relay.
//// 3. Commit. The actor saves the new relay, tells the helper
////    `commit <tag>`, which closes the old endpoint and every connection
////    through it, and answers. Other paired apps then need an invitation.
////    The open invitation named the old relay, so it is cancelled. The token
////    stays valid for a repeated confirmation while the relay stands, so an
////    app whose answer was lost can ask again through the new relay.
//// 4. Roll back. The actor tells the helper `abort <tag>` and keeps the old
////    relay when the helper reports `offline <tag>`, when it is not online
////    within `online_ms`, when nobody confirms within `move_confirm_ms`,
////    when the app that asked is removed, when pairing is turned off, when
////    any address change is saved, when the same app asks again, or when the
////    save fails before the file is replaced. When the helper exits, the
////    move ends with it.
////
//// The invariants:
////
//// - At most one move is pending. Another app's move is refused with
////   `IrohMovePending`; the same app's second move replaces its first.
//// - A pending move changes nothing on disk, so a daemon restart, which also
////   stops the helper, leaves the old relay in force.
//// - A disable, from either caller, cancels the pending move first. A revoke
////   cancels it when it removes the app that asked. An invitation is issued
////   on the old relay while a move is pending, and the commit cancels it.
////   A local address change cancels the pending move and takes effect at once.
//// - A paired app's plain address change that would move the relay is
////   refused with `IrohMoveRequired`.
////
//// ## The first invitation
////
//// An invitation that turns pairing on with no relay chosen and no app
//// paired (`pairing.measures`) first measures the candidate relays. The
//// actor owns that measurement, so a disable or another invitation always
//// sees it, but never waits on the network itself:
////
//// 1. The actor records the measurement as in flight, starts it in a process
////    of its own, and keeps the invitation waiting, with nothing saved.
//// 2. Another first invitation meanwhile replaces the waiting one, as any
////    newer invitation does, and waits for the same measurement.
//// 3. A disable, even with pairing already off, forgets the measurement and
////    refuses the waiting invitation. Its late result is then dropped.
//// 4. When the result arrives with an invitation still waiting for it,
////    the actor turns pairing on with the measured relay saved as the
////    automatic choice, and the invitation waits for the helper as usual.
////
//// One deadline covers the whole request: the web address check, the
//// measurement, the save, and the helper's start, each within its own limit
//// in `Timing`. Pairing turns on only while the helper's whole start still
//// fits, so an invitation that fails for time saves nothing.

import albedo/http/iroh/browser_access.{type Access}
import albedo/http/iroh/iroh_companion.{
  type Credentials, type GrantsState, GrantsState,
}
import albedo/http/iroh/iroh_relay
import albedo/http/iroh/pairing.{
  type Addresses, type Change, type Endpoint, type Invitation,
}
import albedo/platform/host/optional_service
import albedo/platform/refusal.{type Refusal}
import albedo/records/storage/iroh_grants.{type Browser, type Grants, Grants}
import albedo_bytes/ids
import albedo_clock
import albedo_env/log
import albedo_ports
import albedo_process/actor_call
import albedo_protect
import gleam/bool
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Name, type Selector, type Subject, type Timer}
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

const connection_flush_ms = 60_000

const initial_retry_ms = 2000

/// How long the helper gets to come online on a relay, both when it starts
/// and when a move brings up a second relay. It allows the relay 15 seconds,
/// then reaches our HTTP listener at its start or writes one line on its
/// output for a move. A move's wait stays within the paired app's wait for
/// the answer.
const online_ms = 18_000

/// How long a retiring companion may take to deliver the answer that retired
/// it. It waits up to two seconds for the browser to receive the answer, then
/// acknowledges, so this covers that wait and the acknowledgement's trip.
const delivery_ms = 5000

/// How long saving the grants may take when an invitation turns pairing on.
const save_ms = 1000

/// How much longer than its deadline the caller of an invitation or a move
/// waits for the answer, which the actor sends by that deadline.
const reply_ms = 1000

/// The time limits an invitation's stages run under. Its deadline,
/// `invitation_ms`, is their sum, so an invitation whose stages each finish
/// within their own limit is issued in time:
///
/// - `check_ms`: the helper's check of a web address sent with the request.
/// - `nearest_ms`: measuring the candidate relays, when the invitation turns
///   pairing on with no relay chosen.
/// - `online_ms`: the helper's start on the relay, until it reports ready.
///
/// `timing` gives the daemon's own; tests scale them down.
pub type Timing {
  Timing(check_ms: Int, nearest_ms: Int, online_ms: Int)
}

/// The daemon's time limits. `iroh_relay` owns the first two, which bound
/// the helper's subprocesses.
fn timing() -> Timing {
  Timing(iroh_relay.check_ms, iroh_relay.nearest_ms, online_ms)
}

/// How long an invitation may take from the request's arrival until it is
/// issued, under `timing`. The CLI's wait for the answer
/// (`cli/internal/daemon/extensions.go`) covers this and `reply_ms`.
fn invitation_ms(timing: Timing) -> Int {
  timing.check_ms + timing.nearest_ms + timing.online_ms + save_ms
}

/// `measures` says whether an invitation now would first measure the
/// candidate relays, as `pairing.measures` decides.
pub type Listing {
  Listing(
    enabled: Bool,
    browsers: List(Browser),
    addresses: Addresses,
    measures: Bool,
  )
}

/// Who asked for a pairing management operation.
pub type Caller {
  /// The daemon's own clients, such as the CLI and the gateway, which the
  /// HTTP layer admitted with the daemon token.
  Local
  /// A paired app, through a request `albedo-iroh` forwarded under its
  /// credential. The actor checks both again against its current state before
  /// it applies the operation, because a revoke or a disable can land between
  /// the HTTP layer's check and this message. `stream` names the stream that
  /// carries the request and its answer within that companion, and `relay`
  /// the relay its connection came through.
  Paired(signer: String, credential: String, stream: String, relay: String)
}

/// What a paired app's relay move answers.
pub type Moving {
  /// Nothing had to move, and these addresses are in effect.
  Moved(Addresses)
  /// The helper is online on `relay` beside the relay in use. The app
  /// connects through it and confirms with `token` within `expires_in`
  /// seconds; until then nothing is saved.
  Prepared(token: String, relay: String, expires_in: Int)
}

pub type Message {
  /// `started` is the monotonic time the request arrived. The invitation must
  /// be issued within `invitation_ms` of it. See "The first invitation".
  Invite(
    caller: Caller,
    started: Int,
    name: Option(String),
    reply: Subject(Result(Invitation, Refusal)),
  )
  /// The measurement `probe` found this closest candidate relay, or `None`
  /// when it could not measure.
  Measured(probe: Reference, measured: Option(String))
  /// A paired caller's own connection runs through the companion this
  /// stops, so that companion retires instead of closing at once: the actor
  /// tells it which stream carries the answer, it cancels every other stream
  /// and admits no new work, and the actor closes it after it sends
  /// `Delivered` for that stream, after it exits, or after `delivery_ms`.
  Disable(Caller, Subject(Result(Nil, Refusal)))
  ListBrowsers(Caller, Subject(Result(Listing, Refusal)))
  /// `observed` is the `addresses_tag` the caller edited from. A change made
  /// from older addresses is refused.
  Configure(
    caller: Caller,
    observed: String,
    web_url: Change,
    relay: Change,
    reply: Subject(Result(Addresses, Refusal)),
  )
  /// A paired app asks to move the relay. See "Relay moves".
  PrepareMove(
    caller: Caller,
    observed: String,
    relay: Change,
    reply: Subject(Result(Moving, Refusal)),
  )
  /// The app that asked confirms the pending move through the new relay.
  ConfirmMove(
    caller: Caller,
    token: String,
    reply: Subject(Result(Addresses, Refusal)),
  )
  MoveExpired(Reference)
  Rename(Caller, String, String, Subject(Result(Bool, Refusal)))
  Connected(String, String, Subject(Result(Nil, Refusal)))
  FlushConnections
  Revoke(Caller, String, Subject(Result(Nil, Refusal)))
  Ready(String, Endpoint, Subject(Result(Nil, Refusal)))
  Redeem(String, String, String, String, Subject(Result(Nil, Refusal)))
  Authorize(String, String, Subject(Result(Nil, Refusal)))
  /// The retiring companion with this credential delivered the answer on
  /// this stream.
  Delivered(String, String, Subject(Result(Nil, Refusal)))
  RetireExpired(Reference)
  Boot
  RefreshVisitors
  Retry(Reference)
  Starting(Port)
  InvitationExpired(Reference)
  PortEvent(Port, albedo_ports.Event)
}

type Companion {
  Companion(port: Port, token: String, endpoint: Option(Endpoint))
}

/// A relay move a paired app asked for, which nothing has saved yet.
type Move {
  Move(
    /// Names the move in the helper's commands and reports.
    tag: Int,
    /// The one-time value the app confirms with.
    token: String,
    signer: String,
    change: Change,
    /// The relay the move goes to, as the helper writes it.
    relay: String,
    id: Reference,
    timer: Timer,
    phase: MovePhase,
  )
}

type MovePhase {
  /// The helper is coming online on the new relay, and the app waits for
  /// this answer.
  Coming(reply: Subject(Result(Moving, Refusal)))
  /// The helper is online on both relays, and the app has the token.
  Proving
}

/// What follows a retiring companion.
type Afterwards {
  /// A replacement starts, as when pairing is turned on again meanwhile.
  Replace
  /// Nothing starts, as after pairing was turned off.
  Stop
}

/// A companion taken out of service while it delivers the answer to the
/// paired request that stopped it, which `signer` sent on `stream`.
type Retiring {
  Retiring(
    companion: Companion,
    signer: String,
    stream: String,
    id: Reference,
    timer: Timer,
    afterwards: Afterwards,
  )
}

/// An invitation request that waits for the helper to report ready, or,
/// with `probe`, for that measurement of the candidate relays first.
type WaitingInvitation {
  WaitingInvitation(
    caller: Caller,
    id: Reference,
    timer: Timer,
    name: Option(String),
    deadline: Int,
    probe: Option(Reference),
    reply: Subject(Result(Invitation, Refusal)),
  )
}

/// Where the actor publishes the credentials HTTP ingress may let through to
/// it. The server creates one per daemon home and hands it to both.
pub opaque type Ingress {
  Ingress(key: String)
}

pub fn ingress(home: String) -> Ingress {
  Ingress(home)
}

/// Whether `token` is the running companion's credential, as the actor last
/// published it. A refusal here needs no call to the actor, which may be busy
/// writing the grants file. The actor still checks every call itself.
pub fn current(ingress: Ingress, token: String) -> Bool {
  iroh_companion.current_credential(ingress.key, token)
}

/// Whether `token` is the retiring companion's credential.
pub fn retiring(ingress: Ingress, token: String) -> Bool {
  iroh_companion.retiring_credential(ingress.key, token)
}

/// What the actor does outside itself. `supervise` supplies the real ones;
/// tests supply fakes.
pub type Effects {
  Effects(
    /// The `albedo-iroh` executable, when one is installed.
    find: fn() -> Result(String, Nil),
    /// Starts that executable for `relay`, returning its port and the bearer
    /// credential it was given.
    spawn: fn(String, String) -> Result(#(Port, String), Nil),
    load: fn() -> Result(iroh_grants.Loaded, Nil),
    save: fn(Grants) -> Result(Nil, iroh_grants.SaveError),
    /// Makes the last save durable after it returned `NotDurable`.
    sync: fn() -> Result(Nil, Nil),
    /// Writes one command line to a running companion's input.
    command: fn(Port, String) -> Nil,
    /// How long a retiring companion may take to deliver its last answer.
    delivery_ms: Int,
    /// How long a relay move may take to come online, and then to be
    /// confirmed. See `online_ms` and `move_confirm_ms`.
    move_ms: #(Int, Int),
    /// Measures the candidate relays and returns the closest, or `None` when
    /// it could not. The actor runs it in a process of its own, so it may
    /// wait on the network; it must end within `timing.nearest_ms`.
    nearest: fn() -> Option(String),
    /// Reports a new automatic relay once it is saved. The daemon logs it.
    chose: fn(String) -> Nil,
    timing: Timing,
    /// Monotonic milliseconds, which an invitation's deadline is counted in.
    /// Tests supply a clock they move by hand; timers keep real time.
    now: fn() -> Int,
    ingress: Ingress,
  )
}

type State {
  State(
    effects: Effects,
    owner: Subject(Message),
    subject: Subject(Message),
    /// Durable grants and whether their directory sync is pending.
    /// See "Durability" in the module comment.
    grants_state: GrantsState,
    access: Access,
    companion: Option(Companion),
    retiring: Option(Retiring),
    invite: Option(pairing.Pending),
    waiting: Option(WaitingInvitation),
    retry: Option(Reference),
    retry_ms: Int,
    flush_scheduled: Bool,
    /// What the actor last published for HTTP ingress.
    credentials: Credentials,
    moving: Option(Move),
    /// The measurement of the candidate relays in flight for the first
    /// invitation. See "The first invitation".
    measuring: Option(Reference),
    /// The token and signer of the last move committed, while its relay is
    /// in effect, so a confirmation whose answer was lost can be repeated.
    committed: Option(#(String, String)),
    next_tag: Int,
  )
}

pub fn supervise(
  home: String,
  port: Int,
  name: Name(Message),
  ingress: Ingress,
) -> Nil {
  let effects = companion_effects(home, port, ingress)
  optional_service.supervise("pairing", fn() { start(effects, name) }, fn() {
    iroh_companion.erase_credentials(ingress.key)
  })
}

fn companion_effects(home: String, port: Int, ingress: Ingress) -> Effects {
  Effects(
    find: iroh_relay.executable,
    spawn: fn(binary, relay) { iroh_companion.spawn(binary, home, port, relay) },
    load: fn() { iroh_grants.load(home) },
    save: fn(grants) { iroh_grants.save(home, grants) },
    sync: fn() { iroh_grants.sync(home) },
    command: fn(port, line) { albedo_ports.command(port, <<line:utf8, "\n">>) },
    delivery_ms:,
    move_ms: #(online_ms, move_confirm_ms),
    nearest: fn() { option.from_result(iroh_relay.nearest()) },
    chose: fn(relay) {
      log.warning("pairing: chose the relay " <> relay <> " automatically")
    },
    timing: timing(),
    now: albedo_clock.monotonic_ms,
    ingress:,
  )
}

/// Starts the pairing actor under `name`. `supervise` calls this with the
/// real effects.
pub fn start(effects: Effects, name: Name(Message)) -> actor.StartResult(Nil) {
  actor.new_with_initialiser(1000, fn(owner) {
    // A restarted actor has no companion, so nothing its predecessor
    // published holds any more.
    iroh_companion.erase_credentials(effects.ingress.key)
    let subject = process.new_subject()
    let grants_state = iroh_companion.load_grants(effects.load())
    let state =
      State(
        effects:,
        owner:,
        subject:,
        access: browser_access.new(),
        grants_state:,
        companion: None,
        retiring: None,
        invite: None,
        waiting: None,
        retry: None,
        retry_ms: initial_retry_ms,
        flush_scheduled: False,
        credentials: iroh_companion.no_credentials,
        moving: None,
        measuring: None,
        committed: None,
        next_tag: 1,
      )
    process.send(subject, Boot)
    process.send(subject, RefreshVisitors)
    Ok(actor.initialised(state) |> actor.selecting(selector(state)))
  })
  |> actor.named(name)
  |> actor.on_message(handle)
  |> actor.start
}

pub fn call(
  owner: Subject(Message),
  message: fn(Subject(Result(value, Refusal))) -> Message,
) -> Result(value, Refusal) {
  request(owner, 1500, message)
}

/// Asks for a relay move, which waits for the helper to come online on the
/// new relay.
pub fn prepare_move(
  owner: Subject(Message),
  caller: Caller,
  observed: String,
  relay: Change,
) -> Result(Moving, Refusal) {
  request(owner, online_ms + reply_ms, PrepareMove(caller, observed, relay, _))
}

/// Asks for an invitation for a request that arrived at monotonic time
/// `started`, and waits until the actor's deadline for it has passed.
pub fn invite(
  owner: Subject(Message),
  caller: Caller,
  name: Option(String),
  started: Int,
) -> Result(Invitation, Refusal) {
  let wait =
    started + invitation_ms(timing()) + reply_ms - albedo_clock.monotonic_ms()
  request(owner, int.max(wait, 1), Invite(caller, started, name, _))
}

fn request(
  owner: Subject(Message),
  timeout: Int,
  message: fn(Subject(Result(value, Refusal))) -> Message,
) -> Result(value, Refusal) {
  actor_call.try_call(owner, timeout, message)
  |> result.replace_error(refusal.Unavailable(
    "Pairing is unavailable right now. Try again in a moment.",
  ))
  |> result.flatten
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  let previous = state
  let state = case message {
    Invite(caller, started, name, reply) ->
      handle_invite(state, caller, started, name, reply)
    Measured(probe, measured) -> measured_relays(state, probe, measured)
    // A local disable is how the computer stops pairing now, so it does
    // not wait for an earlier save to become durable. It still answers with
    // the durability failure while one remains.
    Disable(Local, reply) -> disable_locally(state, reply)
    Disable(caller, reply) -> {
      use state <- managed(state, caller, reply)
      disable(state, caller)
    }
    ListBrowsers(caller, reply) -> list_browsers(state, caller, reply)
    Configure(caller, observed, web_url, relay, reply) ->
      configure_addresses(state, caller, observed, web_url, relay, reply)
    PrepareMove(caller, observed, relay, reply) ->
      handle_prepare_move(state, caller, observed, relay, reply)
    ConfirmMove(caller, token, reply) -> {
      use state <- managed(state, caller, reply)
      confirm_move(state, caller, token)
    }
    MoveExpired(id) -> move_expired(state, id)
    Rename(caller, id, name, reply) -> {
      use state <- managed(state, caller, reply)
      rename(state, id, name)
    }
    Connected(token, id, reply) -> browser_connected(state, token, id, reply)
    FlushConnections -> flush_connections(state)
    Revoke(caller, id, reply) -> {
      use state <- managed(state, caller, reply)
      revoke(state, id)
    }
    Ready(token, endpoint, reply) ->
      companion_ready(state, token, endpoint, reply)
    Redeem(token, code, id, name, reply) ->
      handle_redeem(state, token, code, id, name, reply)
    Authorize(token, id, reply) -> {
      process.send(reply, authorize(state, token, id))
      state
    }
    Delivered(token, stream, reply) ->
      acknowledge_delivery(state, token, stream, reply)
    RetireExpired(id) -> retirement_expired(state, id)
    Boot -> boot_enabled(state)
    RefreshVisitors -> {
      let _timer = albedo_clock.send_after(state.subject, 1000, RefreshVisitors)
      refresh_visitors(state)
    }
    Retry(id) -> retry_companion(state, id)
    InvitationExpired(id) -> invitation_expired(state, id)
    Starting(port) -> startup_expired(state, port)
    PortEvent(port, event) -> companion_event(state, port, event)
  }
  let state = publish(previous, state)
  actor.continue(state) |> actor.with_selector(selector(state))
}

fn handle_invite(
  state: State,
  caller: Caller,
  started: Int,
  name: Option(String),
  reply: Subject(Result(Invitation, Refusal)),
) -> State {
  case admitted(state, caller) |> result.try(fn(_) { settled(state) }) {
    Ok(state) -> {
      let deadline = started + invitation_ms(state.effects.timing)
      request_invitation(state, caller, deadline, name, reply)
    }
    Error(reason) -> {
      process.send(reply, Error(reason))
      state
    }
  }
}

fn disable_locally(
  state: State,
  reply: Subject(Result(Nil, Refusal)),
) -> State {
  let state = result.unwrap(settled(state), state)
  let #(state, outcome) = disable(state, Local)
  process.send(reply, acknowledged(state, outcome))
  state
}

fn list_browsers(
  state: State,
  caller: Caller,
  reply: Subject(Result(Listing, Refusal)),
) -> State {
  process.send(
    reply,
    admitted(state, caller)
      |> result.try(fn(_) {
        iroh_companion.browser_listing(
          state.grants_state,
          state.companion != None,
        )
      })
      |> result.map(fn(listing) {
        Listing(listing.0, listing.1, listing.2, listing.3)
      }),
  )
  state
}

fn configure_addresses(
  state: State,
  caller: Caller,
  observed: String,
  web_url: Change,
  relay: Change,
  reply: Subject(Result(Addresses, Refusal)),
) -> State {
  use state <- managed(state, caller, reply)
  case plan(state, observed, web_url, relay) {
    Ok(decision) -> configure(state, caller, decision)
    Error(reason) -> #(state, Error(reason))
  }
}

fn handle_prepare_move(
  state: State,
  caller: Caller,
  observed: String,
  relay: Change,
  reply: Subject(Result(Moving, Refusal)),
) -> State {
  case admitted(state, caller) |> result.try(fn(_) { settled(state) }) {
    Ok(state) -> begin_move(state, caller, observed, relay, reply)
    Error(reason) -> {
      process.send(reply, Error(reason))
      state
    }
  }
}

fn browser_connected(
  state: State,
  token: String,
  id: String,
  reply: Subject(Result(Nil, Refusal)),
) -> State {
  let outcome = authorized_browser(state, token, id)
  process.send(reply, result.replace(outcome, Nil))
  case outcome {
    Ok(grants) -> record_connection(state, grants, id)
    Error(_) -> state
  }
}

fn companion_ready(
  state: State,
  token: String,
  endpoint: Endpoint,
  reply: Subject(Result(Nil, Refusal)),
) -> State {
  case authenticate(state, token) {
    Ok(companion) -> {
      process.send(reply, Ok(Nil))
      let state =
        State(
          ..state,
          companion: Some(Companion(..companion, endpoint: Some(endpoint))),
          retry_ms: initial_retry_ms,
        )
      complete_invitation(state, endpoint)
    }
    Error(reason) -> {
      process.send(reply, Error(reason))
      state
    }
  }
}

fn handle_redeem(
  state: State,
  token: String,
  code: String,
  id: String,
  name: String,
  reply: Subject(Result(Nil, Refusal)),
) -> State {
  let #(state, outcome) = case settled(state) {
    Ok(state) -> redeem(state, token, code, id, name)
    Error(reason) -> #(state, Error(reason))
  }
  process.send(reply, acknowledged(state, outcome))
  state
}

fn acknowledge_delivery(
  state: State,
  token: String,
  stream: String,
  reply: Subject(Result(Nil, Refusal)),
) -> State {
  case delivered(state, token, stream) {
    True -> {
      let state = finish_retiring(state)
      process.send(reply, Ok(Nil))
      state
    }
    False -> {
      process.send(reply, Error(refusal.IrohAuthenticationRequired))
      state
    }
  }
}

fn startup_expired(state: State, port: Port) -> State {
  case state.companion {
    Some(Companion(port: active, endpoint: None, ..)) if active == port -> {
      albedo_ports.close(port)
      reconnect(state)
    }
    _ -> state
  }
}

fn companion_event(
  state: State,
  port: Port,
  event: albedo_ports.Event,
) -> State {
  case event {
    albedo_ports.LineData(line, True) ->
      case state.companion {
        Some(companion) if companion.port == port -> reported(state, line)
        _ -> state
      }
    albedo_ports.Exited(_) ->
      case state.companion, state.retiring {
        Some(companion), _ if companion.port == port ->
          reconnect(abandon_move(state, refusal.IrohRelayUnreachable))
        _, Some(retiring) if retiring.companion.port == port ->
          finish_retiring(state)
        _, _ -> state
      }
    _ -> state
  }
}

fn move_expired(state: State, id: Reference) -> State {
  case state.moving {
    Some(move) if move.id == id ->
      abandon_move(state, refusal.IrohRelayUnreachable)
    _ -> state
  }
}

fn retirement_expired(state: State, id: Reference) -> State {
  case state.retiring {
    Some(retiring) if retiring.id == id -> finish_retiring(state)
    _ -> state
  }
}

fn refresh_visitors(state: State) -> State {
  let access =
    browser_access.refresh(
      state.effects.ingress.key,
      state.access,
      state.grants_state.grants,
    )
  let grants_state =
    iroh_companion.settled_for_mesh(
      access,
      state.grants_state,
      state.effects.sync,
    )
  let state = State(..state, access:, grants_state:)
  let state = case state.moving, state.companion {
    Some(move), Some(helper) ->
      case authorize(state, helper.token, move.signer) {
        Ok(_) -> state
        Error(reason) -> abandon_move(state, reason)
      }
    _, _ -> state
  }
  let action =
    iroh_companion.visitor_action(
      state.grants_state.grants,
      access,
      state.companion != None,
      state.retry != None,
      state.measuring != None,
    )
  case action {
    iroh_companion.StartHelper -> start_companion(state, state.effects.find())
    iroh_companion.StopHelper -> {
      let state = stop_companion(cancel_move(state), Local)
      State(..state, retry: None, retry_ms: initial_retry_ms)
    }
    iroh_companion.KeepHelper -> state
  }
}

fn boot_enabled(state: State) -> State {
  case state.grants_state.grants, state.companion, state.retry {
    Ok(Grants(enabled: True, ..)), None, None ->
      start_companion(state, state.effects.find())
    _, _, _ -> state
  }
}

fn retry_companion(state: State, id: Reference) -> State {
  case state.retry {
    Some(active) if active == id ->
      refresh_visitors(boot_enabled(State(..state, retry: None)))
    _ -> state
  }
}

fn invitation_expired(state: State, id: Reference) -> State {
  case state.waiting {
    Some(waiting) if waiting.id == id ->
      cancel_waiting(state, companion_not_ready())
    _ -> state
  }
}

/// Applies a management operation for `caller` and sends its outcome, or
/// refuses it with nothing changed when the caller is no longer admitted.
fn managed(
  state: State,
  caller: Caller,
  reply: Subject(Result(value, Refusal)),
  apply: fn(State) -> #(State, Result(value, Refusal)),
) -> State {
  let #(state, outcome) = case
    admitted(state, caller) |> result.try(fn(_) { settled(state) })
  {
    Ok(state) -> apply(state)
    Error(reason) -> #(state, Error(reason))
  }
  process.send(reply, acknowledged(state, outcome))
  state
}

/// Whether `caller` may manage pairing now: always for a local caller, and
/// for a paired app only while its helper credential is current and its
/// grant stands.
fn admitted(state: State, caller: Caller) -> Result(Nil, Refusal) {
  case caller {
    Local -> Ok(Nil)
    Paired(signer:, credential:, ..) ->
      authorized_browser(state, credential, signer) |> result.replace(Nil)
  }
}

/// Publishes the credentials HTTP ingress may let through when they changed:
/// a companion started, retired, or stopped.
fn publish(previous: State, state: State) -> State {
  let endpoint =
    option.then(state.companion, fn(companion) { companion.endpoint })
  let access =
    browser_access.publish(
      state.effects.ingress.key,
      state.access,
      iroh_companion.durable(state.grants_state),
      option.map(endpoint, fn(endpoint) { #(endpoint.id, endpoint.relay) }),
      previous.companion != state.companion
        || previous.grants_state != state.grants_state,
    )
  let credentials =
    iroh_companion.sync_credentials(
      state.effects.ingress.key,
      state.credentials,
      option.map(state.companion, fn(companion) { companion.token }),
      option.map(state.retiring, fn(retiring) { retiring.companion.token }),
    )
  State(..state, credentials:, access:)
}

fn selector(state: State) -> Selector(Message) {
  let selector =
    process.new_selector()
    |> process.select(state.owner)
    |> process.select(state.subject)
  let selector = case state.companion {
    Some(companion) -> select_port(selector, companion.port)
    None -> selector
  }
  case state.retiring {
    Some(retiring) -> select_port(selector, retiring.companion.port)
    None -> selector
  }
}

fn select_port(selector: Selector(Message), port: Port) -> Selector(Message) {
  albedo_ports.select(selector, port, PortEvent(port, _))
}

/// Whether `token` and `stream` name the retiring companion and the stream
/// that carried the answer it is delivering.
fn delivered(state: State, token: String, stream: String) -> Bool {
  case state.retiring {
    Some(retiring) ->
      iroh_companion.secure_token_equal(token, retiring.companion.token)
      && retiring.stream == stream
    None -> False
  }
}

/// Takes the running companion out of service. A local caller's companion
/// closes at once. A paired caller's answer travels through that companion,
/// so it retires instead: the actor sends it `retire <stream>`, which names
/// the one answer it still delivers, and it cancels everything else. The
/// signal does not ride on the answer, so it holds whether the operation
/// answers success or a problem.
fn stop_companion(state: State, caller: Caller) -> State {
  let state = drop_retiring(state)
  case state.companion, caller {
    Some(companion), Paired(signer:, stream:, ..) -> {
      state.effects.command(companion.port, "retire " <> stream)
      let id = reference.new()
      let timer =
        process.send_after(
          state.subject,
          state.effects.delivery_ms,
          RetireExpired(id),
        )
      let retiring = Retiring(companion, signer, stream, id, timer, Stop)
      State(..state, companion: None, retiring: Some(retiring))
    }
    Some(companion), Local -> {
      albedo_ports.close(companion.port)
      State(..state, companion: None)
    }
    None, _ -> state
  }
}

fn next_companion(state: State, afterwards: Afterwards) -> State {
  case afterwards {
    Replace -> start_companion(state, state.effects.find())
    Stop -> state
  }
}

/// Closes the retiring companion, if any, without starting what was to
/// follow it.
fn drop_retiring(state: State) -> State {
  case state.retiring {
    None -> state
    Some(retiring) -> {
      let _cancelled = process.cancel_timer(retiring.timer)
      albedo_ports.close(retiring.companion.port)
      State(..state, retiring: None)
    }
  }
}

/// Closes the retiring companion, which delivered its answer, exited, or ran
/// out of time, and starts its replacement when one is due.
fn finish_retiring(state: State) -> State {
  case state.retiring {
    None -> state
    Some(retiring) ->
      next_companion(
        State(..drop_retiring(state), retry: None, retry_ms: initial_retry_ms),
        retiring.afterwards,
      )
  }
}

fn reconnect(state: State) -> State {
  let retry = reference.new()
  let _timer =
    albedo_clock.send_after(state.subject, state.retry_ms, Retry(retry))
  State(
    ..state,
    companion: None,
    invite: None,
    retry: Some(retry),
    retry_ms: int.min(state.retry_ms * 2, 60_000),
  )
}

fn start_companion(state: State, binary: Result(String, Nil)) -> State {
  case state.retiring {
    // The retiring companion still holds the state directory's lock. Start
    // the next one when it is gone.
    Some(retiring) ->
      State(..state, retiring: Some(Retiring(..retiring, afterwards: Replace)))
    None -> launch_companion(state, binary)
  }
}

fn launch_companion(state: State, binary: Result(String, Nil)) -> State {
  let relay = iroh_companion.active_relay(state.grants_state)
  iroh_companion.warn_invalid_relay(relay)
  case result.try(binary, state.effects.spawn(_, relay)) {
    Ok(#(port, token)) -> {
      let companion = Companion(port, token, None)
      let _timer =
        process.send_after(
          state.subject,
          state.effects.timing.online_ms,
          Starting(companion.port),
        )
      State(..state, companion: Some(companion), retry: None)
    }
    Error(_) -> reconnect(state)
  }
}

fn grants(state: State) -> Result(Grants, Refusal) {
  iroh_companion.grants(state.grants_state)
}

fn save(state: State, next: Grants) -> #(State, Result(Nil, Refusal)) {
  let #(grants_state, outcome) =
    iroh_companion.save(
      state.grants_state,
      next,
      state.effects.save,
      state.effects.chose,
    )
  #(State(..state, grants_state:), outcome)
}

fn settled(state: State) -> Result(State, Refusal) {
  iroh_companion.settled(state.grants_state, state.effects.sync)
  |> result.map(fn(grants_state) { State(..state, grants_state:) })
}

fn acknowledged(
  state: State,
  outcome: Result(value, Refusal),
) -> Result(value, Refusal) {
  iroh_companion.acknowledged(state.grants_state, outcome)
}

/// The short host name, when the invitation's reader accepts it: 1 to 32
/// ASCII letters, digits, and hyphens. An address or any other name is left
/// out rather than shown altered.
pub fn computer_name(host: String) -> String {
  iroh_companion.computer_name(host)
}

/// The address change made from the addresses tagged `observed`, decided
/// against the grants, the open invitation, and the environment now.
fn plan(
  state: State,
  observed: String,
  web_url: Change,
  relay: Change,
) -> Result(pairing.Reconfiguration, Refusal) {
  iroh_companion.plan(
    state.grants_state,
    state.companion != None,
    state.invite,
    observed,
    web_url,
    relay,
  )
}

/// Saves a planned address change and restarts the companion on a new relay.
fn configure(
  state: State,
  caller: Caller,
  decision: pairing.Reconfiguration,
) -> #(State, Result(Addresses, Refusal)) {
  let is_paired = case caller {
    Paired(..) -> True
    Local -> False
  }
  case
    iroh_companion.configure(
      state.grants_state,
      is_paired,
      decision,
      state.effects.save,
      state.effects.chose,
    )
  {
    iroh_companion.ConfigureUnchanged(addresses) -> #(state, Ok(addresses))
    iroh_companion.ConfigureRefused(reason) -> #(state, Error(reason))
    iroh_companion.ConfigureSaved(grants_state:, invite:, addresses:, restart:) ->
      apply_saved_configuration(
        State(..state, grants_state:),
        invite,
        addresses,
        restart,
      )
  }
}

fn apply_saved_configuration(
  state: State,
  next_invite: Option(pairing.Pending),
  addresses: Addresses,
  restart: Bool,
) -> #(State, Result(Addresses, Refusal)) {
  let state = cancel_move(state)
  use <- bool.guard(when: !restart, return: #(state, Ok(addresses)))
  let state =
    cancel_waiting(
      state,
      refusal.Unavailable(
        "the pairing relay changed. Create the invitation again",
      ),
    )
  let state =
    State(..state, invite: next_invite, retry: None, retry_ms: initial_retry_ms)
  // Only a local caller restarts the companion: a paired app's
  // relay change is staged instead.
  let state = stop_companion(state, Local)
  #(start_companion(state, state.effects.find()), Ok(addresses))
}

fn enable(
  state: State,
  measured: Option(String),
) -> #(State, Result(Nil, Refusal)) {
  let #(grants_state, started, outcome) =
    iroh_companion.enable(
      state.grants_state,
      measured,
      state.effects.find,
      state.effects.save,
      state.effects.chose,
    )
  let state = State(..state, grants_state:)
  let state = case outcome {
    Ok(_) -> State(..state, access: browser_access.resume(state.access))
    Error(_) -> state
  }
  case started, state.companion, outcome {
    Some(binary), None, _ -> #(start_companion(state, Ok(binary)), outcome)
    None, None, Ok(_) -> #(boot_enabled(state), outcome)
    _, _, _ -> #(state, outcome)
  }
}

fn disable(state: State, caller: Caller) -> #(State, Result(Nil, Refusal)) {
  let state = abandon_move(state, refusal.IrohMoveNotFound)
  // Pairing is still off while the first invitation measures, so nothing
  // below would end its wait. Its late result then turns nothing on.
  let state = case state.measuring {
    None -> state
    Some(_) -> cancel_waiting(State(..state, measuring: None), paused())
  }
  // The computer's own disable closes a helper that is still delivering a
  // paired app's last answer too.
  let state = case caller {
    Local -> drop_retiring(state)
    Paired(..) -> state
  }
  case
    iroh_companion.disable(
      state.grants_state,
      state.invite,
      state.effects.save,
      state.effects.chose,
    )
  {
    iroh_companion.DisableFailed(reason) -> #(state, Error(reason))
    iroh_companion.DisableUnchanged -> #(state, Ok(Nil))
    iroh_companion.DisableSaveFailed(grants_state, reason) -> {
      let state = State(..state, grants_state:)
      case caller {
        // The file still says pairing is on, but the computer asked for the
        // helper to stop, and it stops until the next start or invitation.
        Local -> #(
          cancel_waiting(stop_companion(paused_state(state), Local), reason),
          Error(reason),
        )
        Paired(..) -> #(state, Error(reason))
      }
    }
    iroh_companion.DisableSaved(grants_state:, invite:) -> {
      let state =
        cancel_waiting(State(..paused_state(state), grants_state:), paused())
      #(State(..stop_companion(state, caller), invite:), Ok(Nil))
    }
  }
}

fn paused_state(state: State) -> State {
  State(
    ..state,
    access: browser_access.stop(state.access),
    retry: None,
    retry_ms: initial_retry_ms,
  )
}

fn paused() -> Refusal {
  refusal.Unavailable("Pairing was paused before the invitation was ready.")
}

fn companion_not_ready() -> Refusal {
  refusal.Unavailable(
    "Pairing isn't ready. Check that albedo-iroh is installed and that this computer can reach the relay.",
  )
}

fn request_invitation(
  state: State,
  caller: Caller,
  deadline: Int,
  name: Option(String),
  reply: Subject(Result(Invitation, Refusal)),
) -> State {
  case
    state.companion == None && iroh_companion.should_measure(state.grants_state)
  {
    True -> await_measurement(state, caller, deadline, name, reply)
    False -> turn_on(state, caller, deadline, name, None, reply)
  }
}

/// Waits for the measurement of the candidate relays, which starts now
/// unless one is already in flight: a second first invitation replaces the
/// first's wait, as any newer invitation does, and shares its measurement.
fn await_measurement(
  state: State,
  caller: Caller,
  deadline: Int,
  name: Option(String),
  reply: Subject(Result(Invitation, Refusal)),
) -> State {
  let #(state, probe) = case state.measuring {
    Some(probe) -> #(state, probe)
    None -> {
      let probe = reference.new()
      let subject = state.subject
      let nearest = state.effects.nearest
      process.spawn_unlinked(fn() {
        let measured = albedo_protect.rescue(nearest) |> result.unwrap(None)
        process.send(subject, Measured(probe, measured))
      })
      #(State(..state, measuring: Some(probe)), probe)
    }
  }
  wait_for(state, caller, deadline, name, Some(probe), reply)
}

/// The measurement `probe` ended. The invitation waiting for it turns
/// pairing on with the result. With none waiting, because its deadline
/// passed or a disable cancelled it, the result is dropped and nothing is
/// saved.
fn measured_relays(
  state: State,
  probe: Reference,
  measured: Option(String),
) -> State {
  case state.measuring == Some(probe), state.waiting {
    False, _ -> state
    True, Some(waiting) if waiting.probe == Some(probe) -> {
      let _cancelled = process.cancel_timer(waiting.timer)
      let state = State(..state, measuring: None, waiting: None)
      case
        admitted(state, waiting.caller) |> result.try(fn(_) { settled(state) })
      {
        Ok(state) ->
          turn_on(
            state,
            waiting.caller,
            waiting.deadline,
            waiting.name,
            measured,
            waiting.reply,
          )
        Error(reason) -> {
          process.send(waiting.reply, Error(reason))
          state
        }
      }
    }
    True, _ -> State(..state, measuring: None)
  }
}

/// Turns pairing on, saving `measured` as the automatic choice when
/// `pairing.enable` takes it, and waits for the helper. Pairing is turned on
/// only when the helper's whole start still fits before `deadline`, so an
/// invitation that then fails for time saved nothing.
fn turn_on(
  state: State,
  caller: Caller,
  deadline: Int,
  name: Option(String),
  measured: Option(String),
  reply: Subject(Result(Invitation, Refusal)),
) -> State {
  let remaining = deadline - state.effects.now()
  let needed =
    iroh_companion.needed_start_ms(
      state.grants_state,
      state.effects.timing.online_ms,
    )
  use <- bool.lazy_guard(when: remaining < needed, return: fn() {
    process.send(reply, Error(companion_not_ready()))
    state
  })
  let #(state, outcome) = enable(state, measured)
  case acknowledged(state, outcome) {
    Error(reason) -> {
      process.send(reply, Error(reason))
      state
    }
    Ok(Nil) -> {
      // Someone is waiting now, so do not sit out the rest of a backoff.
      let state = case state.companion, state.retry {
        None, Some(_) ->
          start_companion(
            State(..state, retry: None, retry_ms: initial_retry_ms),
            state.effects.find(),
          )
        _, _ -> state
      }
      await_endpoint(state, caller, deadline, name, reply)
    }
  }
}

fn await_endpoint(
  state: State,
  caller: Caller,
  deadline: Int,
  name: Option(String),
  reply: Subject(Result(Invitation, Refusal)),
) -> State {
  let remaining = deadline - state.effects.now()
  case remaining > 0 {
    False -> {
      process.send(reply, Error(companion_not_ready()))
      state
    }
    True ->
      case state.companion {
        Some(Companion(endpoint: Some(endpoint), ..)) ->
          issue(cancel_waiting(state, replaced()), endpoint, name, reply)
        _ -> wait_for(state, caller, deadline, name, None, reply)
      }
  }
}

fn replaced() -> Refusal {
  refusal.Unavailable("A newer invitation replaced this one.")
}

/// Makes this invitation request the one waiting, until `deadline`. It
/// replaces the request waiting before.
fn wait_for(
  state: State,
  caller: Caller,
  deadline: Int,
  name: Option(String),
  probe: Option(Reference),
  reply: Subject(Result(Invitation, Refusal)),
) -> State {
  let state = cancel_waiting(state, replaced())
  let id = reference.new()
  let remaining = int.max(deadline - state.effects.now(), 0)
  let timer =
    process.send_after(state.subject, remaining, InvitationExpired(id))
  State(
    ..state,
    waiting: Some(WaitingInvitation(
      caller,
      id,
      timer,
      name,
      deadline,
      probe,
      reply,
    )),
  )
}

fn cancel_waiting(state: State, reason: Refusal) -> State {
  case state.waiting {
    None -> state
    Some(waiting) -> {
      let _cancelled = process.cancel_timer(waiting.timer)
      process.send(waiting.reply, Error(reason))
      State(..state, waiting: None)
    }
  }
}

fn complete_invitation(state: State, endpoint: Endpoint) -> State {
  case state.waiting {
    None -> state
    // It waits for the relays to be measured before pairing turns on.
    Some(WaitingInvitation(probe: Some(_), ..)) -> state
    Some(waiting) ->
      case
        state.effects.now() < waiting.deadline,
        admitted(state, waiting.caller)
      {
        False, _ -> cancel_waiting(state, companion_not_ready())
        True, Error(reason) -> cancel_waiting(state, reason)
        True, Ok(Nil) -> {
          let _cancelled = process.cancel_timer(waiting.timer)
          issue(
            State(..state, waiting: None),
            endpoint,
            waiting.name,
            waiting.reply,
          )
        }
      }
  }
}

fn issue(
  state: State,
  endpoint: Endpoint,
  name: Option(String),
  reply: Subject(Result(Invitation, Refusal)),
) -> State {
  let #(invite, pending) =
    iroh_companion.build_invitation(state.grants_state, endpoint, name)
  process.send(reply, Ok(invite))
  State(..state, invite: Some(pending))
}

fn authenticate(state: State, token: String) -> Result(Companion, Refusal) {
  case state.companion {
    Some(companion) ->
      case iroh_companion.secure_token_equal(token, companion.token) {
        True -> Ok(companion)
        False -> Error(refusal.IrohAuthenticationRequired)
      }
    None -> Error(refusal.IrohAuthenticationRequired)
  }
}

fn authorize(state: State, token: String, id: String) -> Result(Nil, Refusal) {
  authorized_browser(state, token, id) |> result.replace(Nil)
}

fn authorized_browser(
  state: State,
  token: String,
  id: String,
) -> Result(Grants, Refusal) {
  iroh_companion.authorized_browser(
    state.grants_state,
    state.access,
    option.map(state.companion, fn(companion) { companion.token }),
    token,
    id,
  )
}

fn redeem(
  state: State,
  token: String,
  code: String,
  id: String,
  name: String,
) -> #(State, Result(Nil, Refusal)) {
  case authenticate(state, token) {
    Error(reason) -> #(state, Error(reason))
    Ok(_) -> {
      let #(grants_state, invite, outcome) =
        iroh_companion.redeem(
          state.grants_state,
          state.invite,
          code,
          id,
          name,
          state.effects.save,
          state.effects.chose,
        )
      #(State(..state, grants_state:, invite:), outcome)
    }
  }
}

// Only a successful connection handshake reaches this path. Membership polls
// and per-request authorization do not change the record.
fn record_connection(state: State, grants: Grants, id: String) -> State {
  case pairing.record_connection(grants, id, albedo_clock.system_seconds()) {
    None -> state
    Some(grants) ->
      schedule_flush(
        State(
          ..state,
          grants_state: GrantsState(..state.grants_state, grants: Ok(grants)),
        ),
      )
  }
}

fn schedule_flush(state: State) -> State {
  use <- bool.guard(when: state.flush_scheduled, return: state)
  let _timer =
    process.send_after(state.subject, connection_flush_ms, FlushConnections)
  State(..state, flush_scheduled: True)
}

fn flush_connections(state: State) -> State {
  let #(grants_state, reschedule) =
    iroh_companion.flush_grants(
      state.grants_state,
      state.effects.save,
      state.effects.chose,
    )
  let state = State(..state, flush_scheduled: False, grants_state:)
  case reschedule {
    True -> schedule_flush(state)
    False -> state
  }
}

fn rename(
  state: State,
  id: String,
  name: String,
) -> #(State, Result(Bool, Refusal)) {
  let #(grants_state, outcome) =
    iroh_companion.rename(
      state.grants_state,
      id,
      name,
      state.effects.save,
      state.effects.chose,
    )
  #(State(..state, grants_state:), outcome)
}

fn revoke(state: State, id: String) -> #(State, Result(Nil, Refusal)) {
  let #(grants_state, was_revoked, outcome) =
    iroh_companion.revoke(
      state.grants_state,
      state.access,
      id,
      state.effects.save,
      state.effects.chose,
    )
  let state = State(..state, grants_state:)
  case was_revoked {
    True -> #(revoked(state, id), outcome)
    False -> #(state, outcome)
  }
}

/// Stops what still serves `id` once its revoke is in force: a helper that
/// is delivering its last answer to it, and a relay move it asked for.
fn revoked(state: State, id: String) -> State {
  let state = case state.moving {
    Some(move) if move.signer == id ->
      abandon_move(state, refusal.IrohBrowserForbidden)
    _ -> state
  }
  case state.retiring {
    Some(retiring) if retiring.signer == id -> finish_retiring(state)
    _ -> state
  }
}

/// The time a paired app gets, once the helper is online on the new relay,
/// to connect through it and confirm. A browser's connect attempt allows 20
/// seconds, so this covers its first attempt, a retry after a backoff, and
/// the confirmation's trip.
const move_confirm_ms = 60_000

fn begin_move(
  state: State,
  caller: Caller,
  observed: String,
  relay: Change,
  reply: Subject(Result(Moving, Refusal)),
) -> State {
  let decided = {
    use signer <- result.try(case caller {
      Paired(signer:, ..) -> Ok(signer)
      Local -> Error(refusal.IrohBrowserForbidden)
    })
    use decision <- result.map(plan(state, observed, pairing.Keep, relay))
    #(signer, decision)
  }
  case decided, state.moving, state.companion {
    Error(reason), _, _ -> answer_move(state, reply, Error(reason))
    // Nothing moves: the effective relay stays the same.
    Ok(#(_, pairing.Reconfiguration(restart: False, ..) as decision)), _, _ -> {
      let #(state, outcome) = configure(state, caller, decision)
      answer_move(state, reply, result.map(outcome, Moved))
    }
    Ok(#(signer, _)), Some(move), _ if move.signer != signer ->
      answer_move(state, reply, Error(refusal.IrohMovePending))
    Ok(#(signer, pairing.Reconfiguration(addresses:, ..))),
      _,
      Some(Companion(port:, endpoint: Some(_), ..))
    -> {
      // The same app asking again replaces its own move.
      let state = cancel_move(state)
      let tag = state.next_tag
      state.effects.command(
        port,
        "move " <> int.to_string(tag) <> " " <> addresses.relay,
      )
      let id = reference.new()
      let timer =
        process.send_after(
          state.subject,
          state.effects.move_ms.0,
          MoveExpired(id),
        )
      let move =
        Move(
          tag:,
          token: ids.random_url(32),
          signer:,
          change: relay,
          relay: addresses.relay,
          id:,
          timer:,
          phase: Coming(reply),
        )
      State(..state, moving: Some(move), next_tag: tag + 1)
    }
    Ok(_), _, _ -> answer_move(state, reply, Error(companion_not_ready()))
  }
}

fn answer_move(
  state: State,
  reply: Subject(Result(Moving, Refusal)),
  outcome: Result(Moving, Refusal),
) -> State {
  process.send(reply, acknowledged(state, outcome))
  state
}

/// A line the running helper wrote: `online <tag>` once it serves the new
/// relay of move `tag` too, or `offline <tag>` when it could not.
fn reported(state: State, line: BitArray) -> State {
  case state.moving {
    Some(move) ->
      case iroh_companion.parse_move_report(line, move.tag), move.phase {
        iroh_companion.MoveOnline, Coming(reply) -> {
          let _cancelled = process.cancel_timer(move.timer)
          let id = reference.new()
          let confirm_ms = state.effects.move_ms.1
          let timer =
            process.send_after(state.subject, confirm_ms, MoveExpired(id))
          process.send(
            reply,
            Ok(Prepared(move.token, move.relay, int.max(1, confirm_ms / 1000))),
          )
          State(
            ..state,
            moving: Some(Move(..move, id:, timer:, phase: Proving)),
          )
        }
        iroh_companion.MoveOffline, _ ->
          abandon_move(state, refusal.IrohRelayUnreachable)
        _, _ -> state
      }
    None -> state
  }
}

fn confirm_move(
  state: State,
  caller: Caller,
  token: String,
) -> #(State, Result(Addresses, Refusal)) {
  let #(signer, via) = case caller {
    Paired(signer:, relay:, ..) -> #(signer, relay)
    Local -> #("", "")
  }
  // A move is pending only while the ready companion that staged it runs:
  // every path that stops that companion drops the move first.
  case state.moving, state.committed, state.companion {
    Some(Move(phase: Proving, ..) as move), _, _
      if move.signer == signer && via != move.relay
    -> #(state, Error(refusal.IrohMoveUnproven))
    Some(Move(phase: Proving, ..) as move),
      _,
      Some(Companion(endpoint: Some(endpoint), ..) as companion)
      if move.signer == signer
    -> confirm_proving_move(state, signer, token, move, companion, endpoint)
    _, Some(#(committed, by)), _ if by == signer ->
      confirm_committed_move(state, signer, token, committed)
    _, _, _ -> #(state, Error(refusal.IrohMoveNotFound))
  }
}

fn confirm_proving_move(
  state: State,
  signer: String,
  token: String,
  move: Move,
  companion: Companion,
  endpoint: Endpoint,
) -> #(State, Result(Addresses, Refusal)) {
  use <- bool.guard(!iroh_companion.token_matches(signer, token, move.token), #(
    state,
    Error(refusal.IrohMoveNotFound),
  ))
  commit_move(state, move, companion, endpoint)
}

fn confirm_committed_move(
  state: State,
  signer: String,
  token: String,
  committed: String,
) -> #(State, Result(Addresses, Refusal)) {
  case iroh_companion.token_matches(signer, token, committed), grants(state) {
    True, Ok(grants) -> #(state, Ok(iroh_companion.addresses(grants)))
    _, _ -> #(state, Error(refusal.IrohMoveNotFound))
  }
}

/// Saves the move the app proved, and closes the helper's endpoint on the
/// old relay. Paired apps that still use the old relay need an invitation.
fn commit_move(
  state: State,
  move: Move,
  companion: Companion,
  endpoint: Endpoint,
) -> #(State, Result(Addresses, Refusal)) {
  // The relay may have changed since the move was prepared, so the change
  // is planned again against the addresses in effect now.
  let decided = {
    use grants <- result.try(grants(state))
    plan(
      state,
      pairing.addresses_tag(iroh_companion.addresses(grants)),
      pairing.Keep,
      move.change,
    )
  }
  case decided {
    Error(reason) -> #(abandon_move(state, reason), Error(reason))
    Ok(pairing.Reconfiguration(state: next, addresses:, ..)) ->
      case save(state, next.grants) {
        #(_, Error(reason)) -> #(abandon_move(state, reason), Error(reason))
        #(state, Ok(Nil)) -> {
          let _cancelled = process.cancel_timer(move.timer)
          let state =
            cancel_waiting(
              state,
              refusal.Unavailable(
                "the pairing relay changed. Create the invitation again",
              ),
            )
          state.effects.command(
            companion.port,
            "commit " <> int.to_string(move.tag),
          )
          let endpoint = pairing.Endpoint(..endpoint, relay: move.relay)
          #(
            State(
              ..state,
              companion: Some(Companion(..companion, endpoint: Some(endpoint))),
              invite: next.invitation,
              moving: None,
              committed: Some(#(move.token, move.signer)),
            ),
            Ok(addresses),
          )
        }
      }
  }
}

/// `abandon_move` once an address change is saved, which also ends a
/// committed move's replay.
fn cancel_move(state: State) -> State {
  State(..abandon_move(state, refusal.IrohMoveNotFound), committed: None)
}

/// Stops the pending move, if any, and keeps the relay in use. A waiting
/// app hears `reason`.
fn abandon_move(state: State, reason: Refusal) -> State {
  case state.moving {
    None -> state
    Some(move) -> {
      let _cancelled = process.cancel_timer(move.timer)
      case state.companion {
        Some(companion) ->
          state.effects.command(
            companion.port,
            "abort " <> int.to_string(move.tag),
          )
        None -> Nil
      }
      case move.phase {
        Coming(reply) -> process.send(reply, Error(reason))
        Proving -> Nil
      }
      State(..state, moving: None)
    }
  }
}
