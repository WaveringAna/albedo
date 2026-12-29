//// The pairing actor applies a management operation from a paired app only
//// while that app is still paired and its helper credential is still
//// current. The HTTP layer checks both when the request arrives, but a revoke
//// or a disable can land in the actor's mailbox before the operation does,
//// and an invitation request can wait for the helper to become ready. These
//// cases drive the real actor with a stand-in helper: `cat`, which runs until
//// its input closes, under credentials the test reads back.
////
//// A disable asked for by a paired app stops the helper that carries the
//// app's own connection. That helper retires: it admits no new work, and the
//// actor closes it only once it confirms it delivered the answer, or after a
//// deadline. A local caller's helper closes at once.
////
//// A relay move asked for by a paired app is staged: the helper comes online
//// on the new relay beside the old one, the app confirms through the new
//// relay, and only then is the move saved. The stand-in helper's reports are
//// sent to the actor as the lines the real helper writes.
////
//// A revoke or a disable must also survive a crash once it is acknowledged.
//// A stand-in grants file lets a test fail the directory sync after the new
//// file is in place.
////
//// The first invitation measures the candidate relays in a process the actor
//// starts, and a stand-in measurement lets a test hold it. The actor saves
//// the measured relay when pairing first turns on, the built-in relay when
//// measuring failed, and a new measurement only on a relay reset, which the
//// request measures and which restarts the helper like any other relay
//// change. Nothing else replaces the choice. A disable or a second
//// invitation during the measurement must see it: the disable leaves
//// pairing off, and the second invitation shares it. One deadline covers the
//// invitation's stages, and pairing turns on only when the helper's start
//// still fits.

import albedo/http/http_iroh
import albedo/http/iroh/iroh.{type Caller, type Message, Local, Paired}
import albedo/http/iroh/pairing
import albedo/platform/refusal.{type Refusal}
import albedo/records/storage/iroh_grants.{type Grants, Grants}
import albedo/support/scratch
import albedo_bytes/ids
import albedo_clock
import albedo_file
import albedo_ports
import albedo_process/atomic
import albedo_property/poll
import albedo_protect
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Subject}
import gleam/http
import gleam/http/request
import gleam/json

import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

const phone = "aaaaaaaa00000000000000000000000000000000000000000000000000000000"

const laptop = "bbbbbbbb11111111111111111111111111111111111111111111111111111111"

const endpoint_id =
  "cccccccc22222222222222222222222222222222222222222222222222222222"

const relay = "https://relay.example/"

/// How long a test waits for something the actor is expected to do. The wait
/// ends as soon as it happens. Starting the stand-in helper took more than a
/// second once, while the full gate loaded every core.
const wait_ms = 15_000

type Harness {
  Harness(
    name: process.Name(Message),
    owner: Subject(Message),
    ingress: iroh.Ingress,
    started: Subject(Helper),
    disk: Subject(Disk),
    /// Each command line the actor wrote to a helper, with its port.
    commands: Subject(#(Port, String)),
    /// One subject for each measurement of the candidate relays. A held
    /// measurement answers what the test sends to it.
    probes: Subject(Subject(Option(String))),
    /// Each automatic relay the actor reported saving.
    chosen: Subject(String),
    /// The clock the actor counts an invitation's deadline in.
    now: fn() -> Int,
  )
}

/// What the stand-in measurement of the candidate relays answers: this, at
/// once, or, when `Held`, what the test sends to the subject in `probes`.
type Probe {
  Answer(Option(String))
  Held
}

/// A stand-in helper the actor started.
type Helper {
  Helper(port: Port, credential: String, relay: String)
}

/// The stand-in grants file: what a reader sees, and whether a directory
/// sync fails.
type Disk {
  Save(Grants, Subject(Result(Nil, iroh_grants.SaveError)))
  Sync(Subject(Result(Nil, Nil)))
  FailSync(Bool)
  /// Makes each save fail before the file is replaced.
  FailSave(Bool)
  Visible(Subject(Grants))
  /// Makes the next save wait until the answered subject gets a message.
  /// The save sends to `entered` once it is waiting.
  Hold(entered: Subject(Nil), reply: Subject(Subject(Nil)))
}

type File {
  File(
    visible: Grants,
    fail_sync: Bool,
    fail_save: Bool,
    hold: Option(#(Subject(Nil), Subject(Nil))),
  )
}

fn disk() -> Subject(Disk) {
  let assert Ok(started) =
    actor.new(File(
      Grants(False, dict.new(), [], None, None, None, False),
      False,
      False,
      None,
    ))
    |> actor.on_message(fn(file: File, message) {
      case message {
        Save(grants, reply) -> save_grants(file, grants, reply)
        Hold(entered, reply) -> {
          let release = process.new_subject()
          process.send(reply, release)
          actor.continue(File(..file, hold: Some(#(entered, release))))
        }
        Sync(reply) -> {
          process.send(reply, case file.fail_sync {
            True -> Error(Nil)
            False -> Ok(Nil)
          })
          actor.continue(file)
        }
        FailSync(fail) -> actor.continue(File(..file, fail_sync: fail))
        FailSave(fail) -> actor.continue(File(..file, fail_save: fail))
        Visible(reply) -> {
          process.send(reply, file.visible)
          actor.continue(file)
        }
      }
    })
    |> actor.start
  started.data
}

fn harness() -> Harness {
  harness_with(5000)
}

fn harness_with(delivery_ms: Int) -> Harness {
  harness_loading(delivery_ms, empty())
}

fn empty() -> iroh_grants.Loaded {
  iroh_grants.Loaded(
    Grants(False, dict.new(), [], None, None, None, False),
    True,
  )
}

fn harness_loading(delivery_ms: Int, loaded: iroh_grants.Loaded) -> Harness {
  // Longer than any wait here, so a bound never stands in for the cause a
  // test names.
  harness_moving(delivery_ms, loaded, #(10 * wait_ms, 10 * wait_ms))
}

fn harness_moving(
  delivery_ms: Int,
  loaded: iroh_grants.Loaded,
  move_ms: #(Int, Int),
) -> Harness {
  harness_timed(
    delivery_ms,
    loaded,
    move_ms,
    Answer(None),
    long(),
    albedo_clock.monotonic_ms,
  )
}

/// Time limits longer than any wait here, as `harness_loading` sets.
fn long() -> iroh.Timing {
  iroh.Timing(check_ms: 0, nearest_ms: 10 * wait_ms, online_ms: 10 * wait_ms)
}

fn harness_probing(probe: Probe) -> Harness {
  harness_timed(
    5000,
    empty(),
    #(10 * wait_ms, 10 * wait_ms),
    probe,
    long(),
    albedo_clock.monotonic_ms,
  )
}

/// A harness whose measurement the test ends, with the invitation's time
/// limits and the clock its deadline is counted in.
fn harness_held(timing: iroh.Timing, now: fn() -> Int) -> Harness {
  let move_ms = #(10 * wait_ms, 10 * wait_ms)
  harness_timed(5000, empty(), move_ms, Held, timing, now)
}

fn harness_timed(
  delivery_ms: Int,
  loaded: iroh_grants.Loaded,
  move_ms: #(Int, Int),
  probe: Probe,
  timing: iroh.Timing,
  now: fn() -> Int,
) -> Harness {
  harness_at(
    "iroh_actor_test-" <> ids.random_url(8),
    delivery_ms,
    loaded,
    move_ms,
    probe,
    timing,
    now,
  )
}

fn harness_at(
  home: String,
  delivery_ms: Int,
  loaded: iroh_grants.Loaded,
  move_ms: #(Int, Int),
  probe: Probe,
  timing: iroh.Timing,
  now: fn() -> Int,
) -> Harness {
  let ingress = iroh.ingress(home)
  let started = process.new_subject()
  let commands = process.new_subject()
  let probes = process.new_subject()
  let chosen = process.new_subject()
  let disk = disk()
  let effects =
    iroh.Effects(
      find: fn() { albedo_ports.find_executable("cat") },
      spawn: fn(binary, relay) {
        let credential = "helper-" <> ids.random_url(8)
        use port <- result.map(
          albedo_ports.start(binary, [
            albedo_ports.UseStdio,
            albedo_ports.ExitStatus,
          ])
          |> result.replace_error(Nil),
        )
        process.send(started, Helper(port, credential, relay))
        #(port, credential)
      },
      load: fn() { Ok(loaded) },
      save: fn(grants) { process.call(disk, 15_000, Save(grants, _)) },
      sync: fn() { process.call(disk, wait_ms, Sync) },
      command: fn(port, line) { process.send(commands, #(port, line)) },
      delivery_ms:,
      move_ms:,
      nearest: fn() {
        let answer = process.new_subject()
        process.send(probes, answer)
        case probe {
          Answer(measured) -> measured
          Held -> process.receive(answer, 10 * wait_ms) |> result.unwrap(None)
        }
      },
      chose: fn(relay) { process.send(chosen, relay) },
      timing:,
      now:,
      ingress:,
    )
  let name = process.new_name("iroh_actor_test")
  let assert Ok(_) = iroh.start(effects, name)
  Harness(
    name,
    process.named_subject(name),
    ingress,
    started,
    disk,
    commands,
    probes,
    chosen,
    now,
  )
}

/// The credential of the helper the actor started next.
fn next_helper(harness: Harness) -> String {
  started(harness).credential
}

/// The helper the actor started next, once the actor has also published its
/// credential: the stand-in reports the start before the actor publishes.
fn started(harness: Harness) -> Helper {
  let assert Ok(helper) = process.receive(harness.started, wait_ms)
  settle(harness)
  helper
}

/// Runs `body` with `harness`, then stops the actor, which closes the
/// stand-in helpers it owns, and the stand-in disk. A failing test stops
/// them too, because both are linked to the test process.
fn with(harness: Harness, body: fn(Harness) -> Nil) -> Nil {
  body(harness)
  stop(harness)
  let assert Ok(disk) = process.subject_owner(harness.disk)
  process.unlink(disk)
  process.kill(disk)
}

/// Stops the actor, as a daemon restart does, and leaves its disk.
fn stop(harness: Harness) -> Nil {
  let assert Ok(actor) = process.named(harness.name)
  process.unlink(actor)
  process.kill(actor)
}

/// Whether the helper behind `port` still runs: the actor closes its input
/// to stop it.
fn running(port: Port) -> Bool {
  port_info(port) != atom.to_dynamic(atom.create("undefined"))
}

@external(erlang, "erlang", "port_info")
fn port_info(port: Port) -> Dynamic

fn send_invite(
  harness: Harness,
  caller: Caller,
) -> Subject(Result(pairing.Invitation, Refusal)) {
  let reply = process.new_subject()
  process.send(harness.owner, iroh.Invite(caller, harness.now(), None, reply))
  reply
}

fn ready(harness: Harness, credential: String) -> Nil {
  let assert Ok(Nil) =
    iroh.call(harness.owner, iroh.Ready(
      credential,
      pairing.Endpoint(endpoint_id, relay),
      _,
    ))
  Nil
}

fn answer(
  reply: Subject(Result(pairing.Invitation, Refusal)),
) -> Result(pairing.Invitation, Refusal) {
  let assert Ok(outcome) = process.receive(reply, wait_ms)
  outcome
}

/// Pairs `signer` through a local invitation and returns the helper that is
/// now ready, with the invitation's code.
fn paired(harness: Harness, signer: String) -> #(Helper, String) {
  let reply = send_invite(harness, Local)
  let helper = started(harness)
  let credential = helper.credential
  ready(harness, credential)
  let assert Ok(invitation) = answer(reply)
  let assert Ok(Nil) =
    iroh.call(harness.owner, iroh.Redeem(
      credential,
      invitation.code,
      signer,
      "phone",
      _,
    ))
  #(helper, invitation.code)
}

/// Waits until the actor has handled everything sent before.
fn settle(harness: Harness) -> Nil {
  let _ = iroh.call(harness.owner, iroh.ListBrowsers(Local, _))
  Nil
}

fn move_relay(harness: Harness, caller: Caller) -> pairing.Addresses {
  let assert Ok(listing) = iroh.call(harness.owner, iroh.ListBrowsers(Local, _))
  let assert Ok(configured) =
    iroh.call(harness.owner, iroh.Configure(
      caller,
      pairing.addresses_tag(listing.addresses),
      pairing.Keep,
      pairing.Set(moved),
      _,
    ))
  configured
}

const moved = "https://moved.example/"

fn enabled(harness: Harness) -> Bool {
  let assert Ok(listing) = iroh.call(harness.owner, iroh.ListBrowsers(Local, _))
  listing.enabled
}

fn code(outcome: Result(value, Refusal)) -> Option(String) {
  case outcome {
    Ok(_) -> None
    Error(reason) -> option.Some(refusal.failure(reason).code)
  }
}

pub fn a_paired_operation_admitted_before_a_revoke_is_refused_test() -> Nil {
  use harness <- with(harness())
  let #(Helper(credential:, ..), used) = paired(harness, phone)
  let caller = Paired(phone, credential, "7", relay)
  // While paired, the app can manage pairing.
  assert iroh.call(harness.owner, iroh.Rename(caller, phone, "mine", _))
    == Ok(True)
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Revoke(Local, phone, _))
  // The request the HTTP layer already admitted now arrives.
  assert code(answer(send_invite(harness, caller)))
    == option.Some("iroh_browser_forbidden")
  assert code(iroh.call(harness.owner, iroh.Disable(caller, _)))
    == option.Some("iroh_browser_forbidden")
  assert enabled(harness)
  assert code(iroh.call(harness.owner, iroh.Rename(caller, laptop, "x", _)))
    == option.Some("iroh_browser_forbidden")
  // The used invitation is still the open one: no new invitation replaced it.
  assert iroh.call(harness.owner, iroh.Redeem(credential, used, laptop, "x", _))
    == Error(refusal.IrohInvitationUsed)
}

pub fn a_paired_invitation_after_a_disable_leaves_pairing_off_test() -> Nil {
  use harness <- with(harness())
  let #(Helper(credential:, ..), _) = paired(harness, phone)
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Disable(Local, _))
  assert !enabled(harness)
  assert code(
      answer(send_invite(harness, Paired(phone, credential, "7", relay))),
    )
    == option.Some("authentication_required")
  assert !enabled(harness)
  // No helper started for the refused request.
  assert process.receive(harness.started, 100) == Error(Nil)
  // The computer can still turn pairing back on.
  let reply = send_invite(harness, Local)
  let credential = next_helper(harness)
  ready(harness, credential)
  let assert Ok(_) = answer(reply)
  assert enabled(harness)
}

pub fn a_revoke_while_an_invitation_waits_for_the_helper_refuses_it_test() -> Nil {
  use harness <- with(harness())
  let _ = paired(harness, phone)
  // A relay move restarts the helper, so the next invitation has to wait.
  let _ = move_relay(harness, Local)
  let credential = next_helper(harness)
  let reply = send_invite(harness, Paired(phone, credential, "7", relay))
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Revoke(Local, phone, _))
  ready(harness, credential)
  assert code(answer(reply)) == option.Some("iroh_browser_forbidden")
}

pub fn a_revoke_whose_directory_sync_fails_stays_in_force_test() -> Nil {
  use harness <- with(harness())
  let #(Helper(credential:, ..), _) = paired(harness, phone)
  process.send(harness.disk, FailSync(True))
  assert code(iroh.call(harness.owner, iroh.Revoke(Local, phone, _)))
    == option.Some("request_unavailable")
  // The new file is in place, and the revoke is in force now.
  let visible = process.call(harness.disk, 1000, Visible)
  assert !dict.has_key(visible.browsers, phone)
  assert visible.revoked == [phone]
  assert iroh.call(harness.owner, iroh.Authorize(credential, phone, _))
    == Error(refusal.IrohBrowserForbidden)
  // Nothing is acknowledged while the sync keeps failing, not even a retry
  // that finds the app already removed.
  assert code(iroh.call(harness.owner, iroh.Revoke(Local, phone, _)))
    == option.Some("request_unavailable")
  assert code(iroh.call(harness.owner, iroh.Rename(Local, laptop, "x", _)))
    == option.Some("request_unavailable")
  process.send(harness.disk, FailSync(False))
  assert iroh.call(harness.owner, iroh.Revoke(Local, phone, _)) == Ok(Nil)
  assert iroh.call(harness.owner, iroh.Authorize(credential, phone, _))
    == Error(refusal.IrohBrowserForbidden)
}

/// A grants file from before a restart, which already records `phone` as
/// removed. The save that wrote it may never have synced its directory.
fn loaded_after_a_revoke() -> iroh_grants.Loaded {
  iroh_grants.Loaded(
    Grants(
      True,
      dict.new(),
      [phone],
      None,
      None,
      Some(pairing.default_relay),
      False,
    ),
    False,
  )
}

pub fn a_retried_revoke_after_a_restart_waits_for_the_directory_sync_test() -> Nil {
  use harness <- with(harness_loading(5000, loaded_after_a_revoke()))
  let _ = started(harness)
  process.send(harness.disk, FailSync(True))
  // The file already records the revoke, but nothing has synced its
  // directory since the restart, so the retry is not acknowledged.
  assert code(iroh.call(harness.owner, iroh.Revoke(Local, phone, _)))
    == option.Some("request_unavailable")
  process.send(harness.disk, FailSync(False))
  assert iroh.call(harness.owner, iroh.Revoke(Local, phone, _)) == Ok(Nil)
}

pub fn a_local_disable_closes_the_helper_while_the_sync_fails_test() -> Nil {
  use harness <- with(harness_loading(5000, loaded_after_a_revoke()))
  let helper = started(harness)
  process.send(harness.disk, FailSync(True))
  assert code(iroh.call(harness.owner, iroh.Disable(Local, _)))
    == option.Some("request_unavailable")
  assert !running(helper.port)
  assert !process.call(harness.disk, 1000, Visible).enabled
}

pub fn a_disable_whose_directory_sync_fails_stays_in_force_test() -> Nil {
  use harness <- with(harness())
  let #(Helper(credential:, ..), _) = paired(harness, phone)
  process.send(harness.disk, FailSync(True))
  assert code(iroh.call(harness.owner, iroh.Disable(Local, _)))
    == option.Some("request_unavailable")
  assert !process.call(harness.disk, 1000, Visible).enabled
  assert iroh.call(harness.owner, iroh.Authorize(credential, phone, _))
    == Error(refusal.IrohAuthenticationRequired)
  process.send(harness.disk, FailSync(False))
  assert iroh.call(harness.owner, iroh.Disable(Local, _)) == Ok(Nil)
  assert !enabled(harness)
}

pub fn a_paired_disable_keeps_the_helper_until_it_delivers_the_answer_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let credential = helper.credential
  assert iroh.call(harness.owner, iroh.Disable(
      Paired(phone, credential, "7", relay),
      _,
    ))
    == Ok(Nil)
  // The helper heard which answer to deliver before the actor answered.
  assert process.receive(harness.commands, 0) == Ok(#(helper.port, "retire 7"))
  // `enabled` waits until the actor has published too.
  assert !enabled(harness)
  // The old credential admits no new work while the answer is delivered.
  assert iroh.call(harness.owner, iroh.Authorize(credential, phone, _))
    == Error(refusal.IrohAuthenticationRequired)
  assert !iroh.current(harness.ingress, credential)
  assert iroh.retiring(harness.ingress, credential)
  assert running(helper.port)
  // Only the retiring helper can confirm, and only for the request's stream.
  assert iroh.call(harness.owner, iroh.Delivered(credential, "8", _))
    == Error(refusal.IrohAuthenticationRequired)
  assert iroh.call(harness.owner, iroh.Delivered("helper-other", "7", _))
    == Error(refusal.IrohAuthenticationRequired)
  assert running(helper.port)
  // The computer turns pairing back on meanwhile. The next helper waits for
  // the retiring one, which still holds the state directory.
  let reply = send_invite(harness, Local)
  settle(harness)
  assert process.receive(harness.started, 100) == Error(Nil)
  assert iroh.call(harness.owner, iroh.Delivered(credential, "7", _)) == Ok(Nil)
  assert !running(helper.port)
  // The actor publishes after it answers.
  settle(harness)
  assert !iroh.retiring(harness.ingress, credential)
  assert iroh.call(harness.owner, iroh.Delivered(credential, "7", _))
    == Error(refusal.IrohAuthenticationRequired)
  let next = started(harness)
  ready(harness, next.credential)
  let assert Ok(_) = answer(reply)
  assert enabled(harness)
}

pub fn a_retiring_helper_that_never_confirms_closes_at_the_deadline_test() -> Nil {
  use harness <- with(harness_with(100))
  let #(helper, _) = paired(harness, phone)
  let paired_disable = iroh.Disable(
    Paired(phone, helper.credential, "3", relay),
    _,
  )
  assert iroh.call(harness.owner, paired_disable) == Ok(Nil)
  settle_until(fn() { !running(helper.port) })
}

pub fn a_local_caller_closes_the_helper_at_once_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let _ = move_relay(harness, Local)
  let next = started(harness)
  assert !running(helper.port)
  assert process.receive(harness.commands, 0) == Error(Nil)
  assert iroh.call(harness.owner, iroh.Disable(Local, _)) == Ok(Nil)
  assert !running(next.port)
}

pub fn a_local_disable_closes_a_helper_still_delivering_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let paired_disable = iroh.Disable(
    Paired(phone, helper.credential, "7", relay),
    _,
  )
  assert iroh.call(harness.owner, paired_disable) == Ok(Nil)
  assert running(helper.port)
  // Pairing is already off, and the computer's disable still stops the
  // helper that is delivering the paired app's answer.
  assert iroh.call(harness.owner, iroh.Disable(Local, _)) == Ok(Nil)
  assert !running(helper.port)
  settle(harness)
  assert !iroh.retiring(harness.ingress, helper.credential)
}

pub fn revoking_the_app_a_helper_delivers_to_closes_it_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let paired_disable = iroh.Disable(
    Paired(phone, helper.credential, "7", relay),
    _,
  )
  assert iroh.call(harness.owner, paired_disable) == Ok(Nil)
  // Removing another app leaves the delivery alone.
  assert iroh.call(harness.owner, iroh.Revoke(Local, laptop, _)) == Ok(Nil)
  assert running(helper.port)
  assert iroh.call(harness.owner, iroh.Revoke(Local, phone, _)) == Ok(Nil)
  assert !running(helper.port)
}

/// The number of messages waiting for the actor.
fn queued(harness: Harness) -> Int {
  let assert Ok(pid) = process.named(harness.name)
  let assert Ok(length) =
    decode.run(
      message_queue_len(pid, atom.create("message_queue_len")),
      decode.at([1], decode.int),
    )
  length
}

@external(erlang, "erlang", "process_info")
fn message_queue_len(pid: process.Pid, item: atom.Atom) -> Dynamic

fn forwarded_with(harness: Harness, credential: String) -> Result(Caller, Int) {
  request.new()
  |> request.set_header("authorization", "Bearer " <> credential)
  |> http_iroh.forwarded(harness.owner, harness.ingress, _, ["sessions"], phone)
  |> result.map_error(fn(reply) { reply.status })
}

pub fn mesh_setup_requires_a_current_browser_grant_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let invite = fn(token) {
    request.new()
    |> request.set_method(http.Post)
    |> request.set_header("authorization", "Bearer " <> token)
    |> http_iroh.forwarded(
      harness.owner,
      harness.ingress,
      _,
      ["server", "mesh", "membership", "invitations"],
      phone,
    )
    |> result.map_error(fn(reply) { reply.status })
  }
  let assert Ok(Paired(signer:, ..)) = invite(helper.credential)
  assert signer == phone
  assert invite("wrong") == Error(401)
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Revoke(Local, phone, _))
  assert invite(helper.credential) == Error(403)
}

pub fn a_wrong_credential_is_refused_without_waiting_for_a_busy_actor_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  assert iroh.current(harness.ingress, helper.credential)
  // The actor is busy in a grants write it cannot finish yet.
  let entered = process.new_subject()
  let release = process.call(harness.disk, 1000, Hold(entered, _))
  process.send(
    harness.owner,
    iroh.Rename(Local, phone, "held", process.new_subject()),
  )
  let assert Ok(Nil) = process.receive(entered, wait_ms)
  assert forwarded_with(harness, "helper-wrong") == Error(401)
  assert forwarded_with(harness, "") == Error(401)
  assert queued(harness) == 0
  // The current credential still goes to the actor, which decides.
  let answered = process.new_subject()
  process.spawn(fn() {
    process.send(answered, forwarded_with(harness, helper.credential))
  })
  settle_until(fn() { queued(harness) == 1 })
  assert process.receive(answered, 50) == Error(Nil)
  process.send(release, Nil)
  let assert Ok(Ok(Paired(signer: signer, ..))) =
    process.receive(answered, wait_ms)
  assert signer == phone
  // A relay move replaces the helper, and the old credential stops at once.
  let _ = move_relay(harness, Local)
  let next = started(harness)
  assert forwarded_with(harness, helper.credential) == Error(401)
  assert iroh.current(harness.ingress, next.credential)
  // Turning pairing off clears what ingress lets through.
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Disable(Local, _))
  settle(harness)
  assert !iroh.current(harness.ingress, next.credential)
}

/// Waits up to a second for `ready`.
fn settle_until(ready: fn() -> Bool) -> Nil {
  case poll.eventually(1000, 10, ready) {
    True -> Nil
    False -> panic as "the condition did not hold in time"
  }
}

// Staged relay moves.

/// `phone`'s caller through the helper `helper`, on the relay `via`.
fn phone_via(helper: Helper, via: String) -> Caller {
  Paired(phone, helper.credential, "5", via)
}

fn tag(harness: Harness) -> String {
  pairing.addresses_tag(listing(harness).addresses)
}

fn listing(harness: Harness) -> iroh.Listing {
  let assert Ok(listing) = iroh.call(harness.owner, iroh.ListBrowsers(Local, _))
  listing
}

/// Asks for a move to `moved` as `caller` and returns the pending answer.
fn send_move(
  harness: Harness,
  caller: Caller,
) -> Subject(Result(iroh.Moving, Refusal)) {
  let reply = process.new_subject()
  process.send(
    harness.owner,
    iroh.PrepareMove(caller, tag(harness), pairing.Set(moved), reply),
  )
  reply
}

/// The next command the actor wrote to a helper.
fn command(harness: Harness) -> String {
  let assert Ok(#(_, line)) = process.receive(harness.commands, wait_ms)
  line
}

/// The helper reports a line, as the real one writes it on its output.
fn report(harness: Harness, helper: Helper, line: String) -> Nil {
  process.send(
    harness.owner,
    iroh.PortEvent(helper.port, albedo_ports.LineData(<<line:utf8>>, True)),
  )
}

fn moving(
  reply: Subject(Result(iroh.Moving, Refusal)),
) -> Result(iroh.Moving, Refusal) {
  let assert Ok(outcome) = process.receive(reply, wait_ms)
  outcome
}

/// Prepares a move to `moved` for `phone` and brings it online. Returns its
/// token.
fn prepared(harness: Harness, helper: Helper) -> String {
  let reply = send_move(harness, phone_via(helper, relay))
  assert command(harness) == "move 1 " <> moved
  report(harness, helper, "online 1")
  let assert Ok(iroh.Prepared(token:, relay: target, ..)) = moving(reply)
  assert target == moved
  token
}

fn confirm(
  harness: Harness,
  caller: Caller,
  token: String,
) -> Result(pairing.Addresses, Refusal) {
  iroh.call(harness.owner, iroh.ConfirmMove(caller, token, _))
}

fn saved_relay(harness: Harness) -> Option(String) {
  process.call(harness.disk, 1000, Visible).relay
}

pub fn a_paired_relay_change_must_be_a_staged_move_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  assert code(
      iroh.call(harness.owner, iroh.Configure(
        phone_via(helper, relay),
        tag(harness),
        pairing.Keep,
        pairing.Set(moved),
        _,
      )),
    )
    == Some("iroh_move_required")
  assert saved_relay(harness) == None
  assert running(helper.port)
}

pub fn a_staged_move_is_saved_only_once_proven_through_the_new_relay_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let reply = send_move(harness, phone_via(helper, relay))
  assert command(harness) == "move 1 " <> moved
  // The answer waits for the helper to come online on the new relay.
  settle(harness)
  assert process.receive(reply, 0) == Error(Nil)
  report(harness, helper, "online 1")
  let assert Ok(iroh.Prepared(token:, ..)) = moving(reply)
  // Nothing is saved yet, and the old relay stays in use.
  assert saved_relay(harness) == None
  assert listing(harness).addresses.relay != moved
  assert running(helper.port)
  // A confirmation must come through the new relay, name the move, and come
  // from the app that asked.
  assert code(confirm(harness, phone_via(helper, relay), token))
    == Some("iroh_move_unproven")
  assert code(confirm(harness, phone_via(helper, moved), "other"))
    == Some("iroh_move_not_found")
  assert code(confirm(
      harness,
      Paired(laptop, helper.credential, "5", moved),
      token,
    ))
    == Some("iroh_browser_forbidden")
  assert saved_relay(harness) == None
  let assert Ok(addresses) = confirm(harness, phone_via(helper, moved), token)
  assert addresses.relay == moved
  assert saved_relay(harness) == Some(moved)
  // The helper keeps running and closes only its old relay.
  assert command(harness) == "commit 1"
  assert running(helper.port)
  assert process.receive(harness.started, 100) == Error(Nil)
  // A confirmation whose answer was lost can be repeated.
  assert confirm(harness, phone_via(helper, moved), token) == Ok(addresses)
  // An invitation now names the new relay.
  let assert Ok(invitation) = answer(send_invite(harness, Local))
  assert invitation.endpoint.relay == moved
}

pub fn a_move_the_helper_cannot_bring_online_changes_nothing_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let reply = send_move(harness, phone_via(helper, relay))
  assert command(harness) == "move 1 " <> moved
  // A report for another move is not this one's.
  report(harness, helper, "offline 9")
  settle(harness)
  assert process.receive(reply, 0) == Error(Nil)
  report(harness, helper, "offline 1")
  assert code(moving(reply)) == Some("iroh_relay_unreachable")
  assert command(harness) == "abort 1"
  assert saved_relay(harness) == None
  assert listing(harness).addresses.relay != moved
}

pub fn a_move_that_never_comes_online_rolls_back_test() -> Nil {
  use harness <- with(harness_moving(5000, empty(), #(100, wait_ms)))
  let #(helper, _) = paired(harness, phone)
  let reply = send_move(harness, phone_via(helper, relay))
  assert command(harness) == "move 1 " <> moved
  assert code(moving(reply)) == Some("iroh_relay_unreachable")
  assert command(harness) == "abort 1"
  assert saved_relay(harness) == None
}

pub fn a_move_nobody_confirms_rolls_back_test() -> Nil {
  use harness <- with(harness_moving(5000, empty(), #(wait_ms, 100)))
  let #(helper, _) = paired(harness, phone)
  let token = prepared(harness, helper)
  assert command(harness) == "abort 1"
  assert code(confirm(harness, phone_via(helper, moved), token))
    == Some("iroh_move_not_found")
  assert saved_relay(harness) == None
}

pub fn revoking_the_app_that_moves_rolls_the_move_back_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let token = prepared(harness, helper)
  // Removing another app leaves the move alone.
  assert iroh.call(harness.owner, iroh.Revoke(Local, laptop, _)) == Ok(Nil)
  assert process.receive(harness.commands, 100) == Error(Nil)
  assert iroh.call(harness.owner, iroh.Revoke(Local, phone, _)) == Ok(Nil)
  assert command(harness) == "abort 1"
  assert code(confirm(harness, phone_via(helper, moved), token))
    == Some("iroh_browser_forbidden")
  assert saved_relay(harness) == None
}

pub fn disabling_pairing_rolls_a_move_back_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let _ = prepared(harness, helper)
  assert iroh.call(harness.owner, iroh.Disable(Local, _)) == Ok(Nil)
  assert command(harness) == "abort 1"
  assert saved_relay(harness) == None
  assert !running(helper.port)
}

pub fn disabling_while_a_move_comes_online_answers_the_app_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let reply = send_move(harness, phone_via(helper, relay))
  assert command(harness) == "move 1 " <> moved
  assert iroh.call(harness.owner, iroh.Disable(phone_via(helper, relay), _))
    == Ok(Nil)
  assert code(moving(reply)) == Some("iroh_move_not_found")
  assert command(harness) == "abort 1"
  assert command(harness) == "retire 5"
}

pub fn a_local_relay_change_takes_effect_and_cancels_the_move_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let token = prepared(harness, helper)
  let elsewhere = "https://elsewhere.example/"
  let assert Ok(addresses) =
    iroh.call(harness.owner, iroh.Configure(
      Local,
      tag(harness),
      pairing.Keep,
      pairing.Set(elsewhere),
      _,
    ))
  assert addresses.relay == elsewhere
  assert command(harness) == "abort 1"
  assert started(harness).relay == elsewhere
  assert !running(helper.port)
  assert code(confirm(harness, phone_via(helper, moved), token))
    == Some("authentication_required")
  assert saved_relay(harness) == Some(elsewhere)
}

pub fn a_local_relay_change_that_cannot_save_keeps_the_move_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let token = prepared(harness, helper)
  process.send(harness.disk, FailSave(True))
  assert code(
      iroh.call(harness.owner, iroh.Configure(
        Local,
        tag(harness),
        pairing.Keep,
        pairing.Set("https://elsewhere.example/"),
        _,
      )),
    )
    == Some("request_unavailable")
  // Nothing changed, so the helper keeps the move's endpoint and the app can
  // still confirm it.
  assert process.receive(harness.commands, 100) == Error(Nil)
  assert running(helper.port)
  process.send(harness.disk, FailSave(False))
  let assert Ok(addresses) = confirm(harness, phone_via(helper, moved), token)
  assert addresses.relay == moved
  assert command(harness) == "commit 1"
}

pub fn a_second_move_is_refused_to_another_app_and_replaces_the_same_apps_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  // Pair the laptop too, through a second invitation.
  let assert Ok(invitation) = answer(send_invite(harness, Local))
  let assert Ok(Nil) =
    iroh.call(harness.owner, iroh.Redeem(
      helper.credential,
      invitation.code,
      laptop,
      "laptop",
      _,
    ))
  let first = prepared(harness, helper)
  let laptop_move =
    send_move(harness, Paired(laptop, helper.credential, "6", relay))
  assert code(moving(laptop_move)) == Some("iroh_move_pending")
  // The phone asking again replaces its own move.
  let again = send_move(harness, phone_via(helper, relay))
  assert command(harness) == "abort 1"
  assert command(harness) == "move 2 " <> moved
  report(harness, helper, "online 2")
  let assert Ok(iroh.Prepared(token: second, ..)) = moving(again)
  assert code(confirm(harness, phone_via(helper, moved), first))
    == Some("iroh_move_not_found")
  let assert Ok(_) = confirm(harness, phone_via(helper, moved), second)
  assert command(harness) == "commit 2"
}

pub fn an_invitation_during_a_move_uses_the_old_relay_until_the_commit_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let token = prepared(harness, helper)
  let assert Ok(invitation) = answer(send_invite(harness, Local))
  assert invitation.endpoint.relay == relay
  let assert Ok(_) = confirm(harness, phone_via(helper, moved), token)
  // The invitation named the old relay, so the commit cancels it.
  assert iroh.call(harness.owner, iroh.Redeem(
      helper.credential,
      invitation.code,
      laptop,
      "laptop",
      _,
    ))
    == Error(refusal.IrohInvitationForbidden)
}

pub fn a_helper_that_exits_during_a_move_answers_the_app_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let reply = send_move(harness, phone_via(helper, relay))
  assert command(harness) == "move 1 " <> moved
  albedo_ports.close(helper.port)
  process.send(
    harness.owner,
    iroh.PortEvent(helper.port, albedo_ports.Exited(1)),
  )
  assert code(moving(reply)) == Some("iroh_relay_unreachable")
  assert saved_relay(harness) == None
}

pub fn a_restart_during_a_move_keeps_the_old_relay_test() -> Nil {
  let first = harness()
  let #(helper, _) = paired(first, phone)
  let _ = prepared(first, helper)
  let before = listing(first).addresses
  stop(first)
  // The restarted actor reads what was saved: the move never was.
  let visible = process.call(first.disk, 1000, Visible)
  let assert Ok(disk) = process.subject_owner(first.disk)
  process.unlink(disk)
  process.kill(disk)
  assert visible.relay == None
  assert dict.has_key(visible.browsers, phone)
  use harness <- with(harness_loading(5000, iroh_grants.Loaded(visible, True)))
  assert listing(harness).addresses == before
}

// ---- The automatic relay ----

const euc1 = "https://euc1-1.relay.n0.iroh.link/"

const aps1 = "https://aps1-1.relay.n0.iroh.link/"

/// The measurements started so far.
fn measurements(harness: Harness) -> Int {
  settle(harness)
  count_probes(harness, 0)
}

fn count_probes(harness: Harness, seen: Int) -> Int {
  case process.receive(harness.probes, 0) {
    Ok(_) -> count_probes(harness, seen + 1)
    Error(Nil) -> seen
  }
}

/// The automatic relays the actor reported saving since the last call.
fn reported_choices(harness: Harness) -> List(String) {
  settle(harness)
  drain(harness.chosen, [])
}

fn drain(subject: Subject(a), seen: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(item) -> drain(subject, [item, ..seen])
    Error(Nil) -> list.reverse(seen)
  }
}

/// The next held measurement, once it has started.
fn held(harness: Harness) -> Subject(Option(String)) {
  let assert Ok(probe) = process.receive(harness.probes, wait_ms)
  probe
}

fn saved_choice(harness: Harness) -> Option(String) {
  process.call(harness.disk, 1000, Visible).automatic_relay
}

fn reset_measured(
  harness: Harness,
  caller: Caller,
  measured: Option(String),
) -> Result(pairing.Addresses, Refusal) {
  iroh.call(harness.owner, iroh.Configure(
    caller,
    tag(harness),
    pairing.Keep,
    pairing.Remeasured(measured),
    _,
  ))
}

pub fn the_first_invitation_saves_the_measured_relay_once_test() -> Nil {
  use harness <- with(harness_probing(Answer(Some(euc1))))
  assert listing(harness).measures
  let _ = send_invite(harness, Local)
  let helper = started(harness)
  // The helper starts on the measured relay, which is saved with pairing on.
  assert helper.relay == euc1
  assert saved_choice(harness) == Some(euc1)
  let now = listing(harness)
  assert !now.measures
  assert now.addresses.relay == euc1
  assert now.addresses.source == pairing.AutomaticRelay
  // Turning pairing off and on again keeps the choice, without measuring.
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Disable(Local, _))
  assert !listing(harness).measures
  let _ = send_invite(harness, Local)
  assert started(harness).relay == euc1
  assert saved_choice(harness) == Some(euc1)
  assert measurements(harness) == 1
  // The choice is reported once, when it was saved.
  assert reported_choices(harness) == [euc1]
}

pub fn a_failed_measurement_saves_the_built_in_relay_test() -> Nil {
  use harness <- with(harness_probing(Answer(None)))
  let _ = send_invite(harness, Local)
  assert started(harness).relay == pairing.default_relay
  assert saved_choice(harness) == Some(pairing.default_relay)
  assert listing(harness).addresses.source == pairing.AutomaticRelay
}

pub fn a_home_from_before_the_automatic_choice_keeps_its_relay_test() -> Nil {
  let assert Ok(earlier) =
    iroh_grants.decode(
      "{\"version\":1,\"enabled\":true,\"browsers\":[],\"revoked\":[]}",
    )
  use harness <- with(harness_loading(5000, iroh_grants.Loaded(earlier, True)))
  assert started(harness).relay == "https://use1-1.relay.n0.iroh.link/"
  assert !listing(harness).measures
  // An invitation does not measure or move it.
  let _ = send_invite(harness, Local)
  settle(harness)
  assert process.receive(harness.started, 0) == Error(Nil)
  assert measurements(harness) == 0
  assert listing(harness).addresses.relay
    == "https://use1-1.relay.n0.iroh.link/"
  assert saved_choice(harness) == None
}

pub fn a_local_reset_saves_a_new_measurement_and_restarts_the_helper_test() -> Nil {
  use harness <- with(harness_probing(Answer(Some(euc1))))
  let _ = send_invite(harness, Local)
  let first = started(harness)
  // The same relay measured again changes nothing that runs.
  let assert Ok(same) = reset_measured(harness, Local, Some(euc1))
  assert same.relay == euc1
  settle(harness)
  assert process.receive(harness.started, 0) == Error(Nil)
  assert running(first.port)
  // Another relay is a relay change: saved, and the helper restarts there.
  let assert Ok(moved_to) = reset_measured(harness, Local, Some(aps1))
  assert moved_to.relay == aps1
  assert moved_to.source == pairing.AutomaticRelay
  assert saved_choice(harness) == Some(aps1)
  assert started(harness).relay == aps1
  assert !running(first.port)
  // A reset whose measurement failed falls back to the built-in relay.
  let assert Ok(fallback) = reset_measured(harness, Local, None)
  assert fallback.relay == pairing.default_relay
  assert saved_choice(harness) == Some(pairing.default_relay)
}

pub fn a_paired_reset_onto_another_relay_must_be_a_staged_move_test() -> Nil {
  use harness <- with(harness())
  let #(helper, _) = paired(harness, phone)
  let before = saved_choice(harness)
  let _ = reported_choices(harness)
  assert code(reset_measured(harness, phone_via(helper, relay), Some(aps1)))
    == Some("iroh_move_required")
  assert saved_choice(harness) == before
  // A refused reset reports no choice.
  assert reported_choices(harness) == []
  assert running(helper.port)
  // Through a staged move, the helper comes online on the measured relay
  // first, and the choice is saved only once the app proves it.
  let reply = process.new_subject()
  process.send(
    harness.owner,
    iroh.PrepareMove(
      phone_via(helper, relay),
      tag(harness),
      pairing.Remeasured(Some(aps1)),
      reply,
    ),
  )
  assert command(harness) == "move 1 " <> aps1
  report(harness, helper, "online 1")
  let assert Ok(iroh.Prepared(token:, relay: target, ..)) = moving(reply)
  assert target == aps1
  assert saved_choice(harness) == before
  let assert Ok(addresses) = confirm(harness, phone_via(helper, aps1), token)
  assert addresses.relay == aps1
  assert saved_choice(harness) == Some(aps1)
  assert reported_choices(harness) == [aps1]
}

pub fn a_disable_during_the_first_measurement_leaves_pairing_off_test() -> Nil {
  use harness <- with(harness_probing(Held))
  let reply = send_invite(harness, Local)
  let probe = held(harness)
  // Pairing is still off, and the disable still ends the wait.
  let assert Ok(Nil) = iroh.call(harness.owner, iroh.Disable(Local, _))
  assert code(answer(reply)) == Some("request_unavailable")
  process.send(probe, Some(euc1))
  settle(harness)
  assert !enabled(harness)
  assert process.receive(harness.started, 100) == Error(Nil)
  assert saved_choice(harness) == None
  assert reported_choices(harness) == []
  // Nothing was chosen, so the next invitation measures again.
  assert listing(harness).measures
  let _ = send_invite(harness, Local)
  process.send(held(harness), Some(aps1))
  assert started(harness).relay == aps1
  assert saved_choice(harness) == Some(aps1)
}

pub fn overlapping_first_invitations_share_one_measurement_test() -> Nil {
  use harness <- with(harness_probing(Held))
  let first = send_invite(harness, Local)
  let probe = held(harness)
  let second = send_invite(harness, Local)
  // The newer invitation replaces the first's wait, as any newer one does.
  assert code(answer(first)) == Some("request_unavailable")
  assert measurements(harness) == 0
  process.send(probe, Some(euc1))
  let helper = started(harness)
  assert helper.relay == euc1
  ready(harness, helper.credential)
  let assert Ok(invitation) = answer(second)
  assert invitation.endpoint.relay == relay
  assert saved_choice(harness) == Some(euc1)
}

/// Each stage ends a millisecond inside its own limit, so the invitation is
/// issued. The check and the measurement each take longer than the deadline's
/// allowance for the save, so a deadline without either fails.
pub fn an_invitation_whose_stages_each_finish_in_time_is_issued_test() -> Nil {
  let timing =
    iroh.Timing(
      check_ms: wait_ms,
      nearest_ms: 10 * wait_ms,
      online_ms: 5 * wait_ms,
    )
  let clock = atomic.new(1)
  use harness <- with(harness_held(timing, fn() { atomic.get(clock, 1) }))
  let received = harness.now()
  atomic.add(clock, 1, timing.check_ms - 1)
  let reply = process.new_subject()
  process.send(harness.owner, iroh.Invite(Local, received, None, reply))
  let probe = held(harness)
  atomic.add(clock, 1, timing.nearest_ms - 1)
  process.send(probe, Some(euc1))
  let helper = started(harness)
  atomic.add(clock, 1, timing.online_ms - 1)
  ready(harness, helper.credential)
  let assert Ok(_) = answer(reply)
  assert saved_choice(harness) == Some(euc1)
}

/// A measurement that leaves the helper less than its whole start before the
/// deadline turns nothing on: the invitation fails for time with nothing
/// saved. The deadline is still far off, so its timer is not what refuses.
pub fn a_measurement_too_late_for_the_helper_saves_nothing_test() -> Nil {
  let timing =
    iroh.Timing(check_ms: 0, nearest_ms: wait_ms, online_ms: 10 * wait_ms)
  let clock = atomic.new(1)
  use harness <- with(harness_held(timing, fn() { atomic.get(clock, 1) }))
  let reply = send_invite(harness, Local)
  let probe = held(harness)
  atomic.add(clock, 1, 2 * timing.nearest_ms)
  process.send(probe, Some(euc1))
  assert code(answer(reply)) == Some("request_unavailable")
  settle(harness)
  assert !enabled(harness)
  assert saved_choice(harness) == None
  assert process.receive(harness.started, 100) == Error(Nil)
}

/// The invitation's timer, on the real clock, answers a request whose
/// measurement never ends, and not before its stages could have finished. A
/// measurement that ends afterwards saves nothing.
pub fn an_invitation_still_measuring_at_its_deadline_is_refused_test() -> Nil {
  let timing = iroh.Timing(check_ms: 0, nearest_ms: 100, online_ms: 100)
  use harness <- with(harness_held(timing, albedo_clock.monotonic_ms))
  let began = harness.now()
  let reply = send_invite(harness, Local)
  let probe = held(harness)
  assert code(answer(reply)) == Some("request_unavailable")
  assert harness.now() - began >= timing.nearest_ms + timing.online_ms
  process.send(probe, Some(euc1))
  settle(harness)
  assert !enabled(harness)
  assert saved_choice(harness) == None
  assert process.receive(harness.started, 100) == Error(Nil)
}

fn mesh_home(body: fn(String) -> Nil) -> Nil {
  let home = scratch.directory("mesh-signers-")
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(home) })
  assert albedo_file.write_private(home <> "/mesh/enabled", <<"{}">>) == Ok(Nil)
  visitors(home, [phone], 60)
  body(home)
}

fn visitors(home: String, signers: List(String), seconds: Int) -> Nil {
  let data =
    json.object([
      #("expires", json.int(albedo_clock.system_seconds() + seconds)),
      #("signers", json.array(signers, json.string)),
    ])
    |> json.to_string
  assert albedo_file.write_private(home <> "/mesh/visitors.json", <<data:utf8>>)
    == Ok(Nil)
}

fn on_mesh(home: String, loaded: iroh_grants.Loaded) -> Harness {
  harness_at(
    home,
    5000,
    loaded,
    #(wait_ms, wait_ms),
    Answer(None),
    long(),
    albedo_clock.monotonic_ms,
  )
}

fn refresh(harness: Harness) -> Nil {
  process.send(harness.owner, iroh.RefreshVisitors)
  settle(harness)
}

fn announced(home: String) -> #(Bool, List(String), String, String) {
  let decoder = {
    use enabled <- decode.field("enabled", decode.bool)
    use signers <- decode.field("signers", decode.list(decode.string))
    use endpoint <- decode.optional_field("endpoint", "", decode.string)
    use relay <- decode.optional_field("relay", "", decode.string)
    decode.success(#(enabled, signers, endpoint, relay))
  }
  let assert Ok(snapshot) =
    json.parse(scratch.read(home, "mesh/browser.json"), decoder)
  snapshot
}

pub fn a_visitor_can_connect_without_a_local_pairing_test() -> Nil {
  use home <- mesh_home()
  use harness <- with(on_mesh(home, empty()))
  let helper = started(harness)
  let credential = helper.credential
  ready(harness, credential)
  assert iroh.call(harness.owner, iroh.Connected(credential, phone, _))
    == Ok(Nil)
  assert iroh.call(harness.owner, iroh.Authorize(credential, phone, _))
    == Ok(Nil)
  assert iroh.call(harness.owner, iroh.Authorize("wrong", phone, _))
    == Error(refusal.IrohAuthenticationRequired)
  assert iroh.call(harness.owner, iroh.Authorize(credential, laptop, _))
    == Error(refusal.IrohBrowserForbidden)
  assert enabled(harness)
  assert listing(harness).browsers == []
  assert announced(home) == #(True, [], endpoint_id, relay)
  assert process.call(harness.disk, 1000, Visible) == empty().grants
  visitors(home, [phone], -1)
  refresh(harness)
  assert !running(helper.port)
  assert !enabled(harness)
  assert announced(home) == #(True, [], "", "")
}

pub fn local_and_mesh_grants_remain_independent_test() -> Nil {
  use home <- mesh_home()
  use harness <- with(on_mesh(home, empty()))
  let helper = started(harness)
  let credential = helper.credential
  ready(harness, credential)
  let assert Ok(invite) = answer(send_invite(harness, Local))
  assert iroh.call(harness.owner, iroh.Redeem(
      credential,
      invite.code,
      laptop,
      "laptop",
      _,
    ))
    == Ok(Nil)
  settle(harness)
  assert announced(home) == #(True, [laptop], endpoint_id, relay)
  let caller = phone_via(helper, relay)
  let assert Ok(_) = iroh.call(harness.owner, iroh.ListBrowsers(caller, _))
  let _ = prepared(harness, helper)
  albedo_file.delete(home <> "/mesh/visitors.json")
  refresh(harness)
  assert command(harness) == "abort 1"
  assert iroh.call(harness.owner, iroh.ListBrowsers(caller, _))
    == Error(refusal.IrohBrowserForbidden)
  assert iroh.call(harness.owner, iroh.Connected(credential, phone, _))
    == Error(refusal.IrohBrowserForbidden)
  assert iroh.call(harness.owner, iroh.Authorize(credential, laptop, _))
    == Ok(Nil)
  visitors(home, [phone, laptop], 60)
  refresh(harness)
  list.each([phone, laptop], fn(id) {
    assert iroh.call(harness.owner, iroh.Revoke(Local, id, _)) == Ok(Nil)
    assert iroh.call(harness.owner, iroh.Authorize(credential, id, _))
      == Error(refusal.IrohBrowserForbidden)
  })
  refresh(harness)
  assert announced(home) == #(True, [], endpoint_id, relay)
  assert iroh.call(harness.owner, iroh.Authorize(credential, phone, _))
    == Error(refusal.IrohBrowserForbidden)
}

pub fn unsynced_grants_do_not_extend_to_peers_test() -> Nil {
  use home <- mesh_home()
  use harness <- with(on_mesh(home, empty()))
  let credential = next_helper(harness)
  ready(harness, credential)
  let assert Ok(invite) = answer(send_invite(harness, Local))
  process.send(harness.disk, FailSync(True))
  assert code(
      iroh.call(harness.owner, iroh.Redeem(
        credential,
        invite.code,
        laptop,
        "laptop",
        _,
      )),
    )
    == Some("request_unavailable")
  refresh(harness)
  assert announced(home) == #(False, [], "", "")
  process.send(harness.disk, FailSync(False))
  refresh(harness)
  assert announced(home) == #(True, [laptop], endpoint_id, relay)
}

pub fn a_pause_without_local_grants_survives_restart_test() -> Nil {
  use home <- mesh_home()
  let harness = on_mesh(home, empty())
  let helper = started(harness)
  assert iroh.call(harness.owner, iroh.Disable(Local, _)) == Ok(Nil)
  refresh(harness)
  assert !running(helper.port)
  assert announced(home) == #(False, [], "", "")
  let saved = process.call(harness.disk, 1000, Visible)
  with(harness, fn(_) { Nil })
  let assert Ok(grants) = iroh_grants.decode(iroh_grants.encode(saved))
  use next <- with(on_mesh(home, iroh_grants.Loaded(grants, False)))
  refresh(next)
  assert !enabled(next)
  assert process.receive(next.started, 0) == Error(Nil)
}

pub fn visitors_never_start_a_helper_without_a_network_mesh_test() -> Nil {
  use home <- mesh_home()
  let flag = home <> "/mesh/enabled"
  assert albedo_file.write_private(flag, <<"{\"relay\":\"local\"}">>) == Ok(Nil)
  use harness <- with(on_mesh(home, empty()))
  refresh(harness)
  assert albedo_file.read_optional(home <> "/mesh/browser.json") == Ok(None)
  albedo_file.delete(flag)
  refresh(harness)
  assert process.receive(harness.started, 0) == Error(Nil)
  visitors(home, [phone], 3600)
  assert albedo_file.write_private(flag, <<"{}">>) == Ok(Nil)
  refresh(harness)
  assert process.receive(harness.started, 0) == Error(Nil)
  visitors(home, [phone], 45)
  refresh(harness)
  let helper = started(harness)
  albedo_file.delete(flag)
  refresh(harness)
  assert !running(helper.port)
  assert albedo_file.read_optional(home <> "/mesh/browser.json") == Ok(None)
}

fn save_grants(
  file: File,
  grants: Grants,
  reply: Subject(Result(Nil, iroh_grants.SaveError)),
) -> actor.Next(File, Disk) {
  case file.hold {
    Some(#(entered, release)) -> {
      process.send(entered, Nil)
      let _ = process.receive(release, 10_000)
      Nil
    }
    None -> Nil
  }
  case file.fail_save {
    True -> {
      process.send(reply, Error(iroh_grants.NotSaved))
      actor.continue(File(..file, hold: None))
    }
    False -> {
      process.send(reply, case file.fail_sync {
        True -> Error(iroh_grants.NotDurable)
        False -> Ok(Nil)
      })
      actor.continue(File(..file, visible: grants, hold: None))
    }
  }
}
