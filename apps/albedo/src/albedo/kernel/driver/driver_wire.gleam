//// Wire framing, hello decoding, skew detection, outbox replay, host-call
//// admission, transport I/O, and durable session-link wrappers for
//// `albedo/kernel/driver`.

import albedo/kernel/driver/driver_codec
import albedo/kernel/link
import albedo/kernel/process/launch
import albedo/kernel/process/native
import albedo/kernel/process/recovery
import albedo/kernel/process/supervision.{type Proc}
import albedo/kernel/protocol/blobs
import albedo/kernel/protocol/frame as kernel_frame
import albedo/kernel/protocol/wire
import albedo_protect
import gleam/bool
import gleam/bytes_tree.{type BytesTree}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/port.{type Port}
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string_tree.{type StringTree}

/// Internal connection representation mirroring `driver.Conn`.
@internal
pub type Transport {
  BridgePort(Port)
  RelayPid(Pid)
}

/// Durable session link plus acknowledgment watermarks.
@internal
pub type LinkHandle {
  LinkHandle(owner: Pid, link: link.Link, kack: Int, kdropped: Int)
}

@internal
pub type WireInput {
  WireInput(
    in_seq: Int,
    kack: Int,
    blobs: blobs.Blobs,
    read_media: fn(String, String) -> Result(BitArray, String),
  )
}

@internal
pub type Wired {
  WFrame(frame: kernel_frame.Frame, in_seq: Int, kack: Int, blobs: blobs.Blobs)
  WHello(greeting: Dynamic)
  WPong(seq: Int)
  WRefused(reason: Dynamic)
  WBridgeBundle(bundle: Option(String))
  WSkip(in_seq: Int, kack: Int, blobs: blobs.Blobs, needs_ack: Bool)
  WInvalid
}

@internal
pub type Skew {
  SkewBundle
  SkewModules
  SkewProtocol
}

@internal
pub type HelloFacts {
  HelloFacts(
    target: Proc,
    epoch: Int,
    jobs: List(kernel_frame.Frame),
    hook_scope_epoch: Option(Int),
    quiescent: Bool,
    bloated: Bool,
    cells: Int,
    background_cells: List(driver_codec.BackgroundCellItem),
    external_update: Option(#(Int, Int, List(driver_codec.RemoteJobItem))),
  )
}

@internal
pub type HostCallAction {
  IgnoreHostCall
  RunHostCall(method: String, args: Dynamic, replayable: Bool)
  FailHostCall(code: String, message: String)
}

@internal
pub type AskAction {
  AskUnreachable
  AskRequeue(left: Int)
  AskClaimExpired
  AskNow(timeout: Int)
}

type WireLogEvent {
  KernelLink(reason: String)
}

// ---- transport ----

@internal
pub fn select_transport(
  selector: process.Selector(message),
  transport: Option(Transport),
  mapping: fn(native.Event) -> message,
) -> process.Selector(message) {
  case transport {
    Some(target) -> native.select(selector, transport_dynamic(target), mapping)
    None -> selector
  }
}

fn transport_dynamic(transport: Transport) -> Dynamic {
  case transport {
    BridgePort(port) -> native.port_to_dynamic(port)
    RelayPid(pid) -> driver_codec.to_dynamic(pid)
  }
}

@internal
pub fn send_transport(transport: Transport, data: BytesTree) -> Nil {
  case transport {
    BridgePort(port) -> native.command(port, data)
    RelayPid(relay) ->
      process.send(launch.commands(relay, process.self()), launch.Command(data))
  }
}

@internal
pub fn write_transport(transport: Option(Transport), data: StringTree) -> Nil {
  case transport {
    None -> Nil
    Some(target) -> send_transport(target, bytes_tree.from_string_tree(data))
  }
}

@internal
pub fn close_transport(transport: Option(Transport)) -> Nil {
  case transport {
    None -> Nil
    Some(BridgePort(port)) -> native.close(port)
    Some(RelayPid(relay)) ->
      process.send(launch.commands(relay, process.self()), launch.Close)
  }
}

@internal
pub fn monitor_subject(reply: Subject(a)) -> Monitor {
  // nolint: assert_ok_pattern -- Kernel callers create a fresh, pid-owned reply subject for each request.
  let assert Ok(pid) = process.subject_owner(reply)
  process.monitor(pid)
}

// ---- wire decoding ----

@internal
pub fn read_wire(data: BitArray, input: WireInput) -> Wired {
  case wire.decode(data) {
    wire.Framed(seq, ack, frame) -> read_framed(seq, ack, frame, input)
    wire.Acked(ack) ->
      WSkip(
        in_seq: input.in_seq,
        kack: acknowledged(ack, input.kack),
        blobs: input.blobs,
        needs_ack: False,
      )
    wire.Pong(seq) -> WPong(seq)
    wire.Hello(greeting) -> WHello(greeting)
    wire.BridgeBundle(bundle) ->
      WBridgeBundle(decode.run(bundle, decode.string) |> option.from_result)
    wire.Refused(reason) -> WRefused(reason)
    wire.Invalid -> WInvalid
  }
}

fn read_framed(
  seq: Int,
  ack: Option(Int),
  frame: Dynamic,
  input: WireInput,
) -> Wired {
  let kack = acknowledged(ack, input.kack)
  use <- bool.guard(
    when: seq <= input.in_seq,
    return: WSkip(
      in_seq: input.in_seq,
      kack:,
      blobs: input.blobs,
      needs_ack: True,
    ),
  )
  let received = kernel_frame.read(frame)
  case received.kind {
    kernel_frame.Blob ->
      WSkip(
        in_seq: seq,
        kack:,
        blobs: blobs.add(input.blobs, frame),
        needs_ack: True,
      )
    _ -> {
      let #(resolved, held) =
        blobs.resolve(input.blobs, received, input.read_media)
      WFrame(frame: resolved, in_seq: seq, kack:, blobs: held)
    }
  }
}

/// The kernel has everything up to `ack`. The next frame the outbox saves
/// drops those from it in the same commit. Until then they would only be
/// resent, and the kernel drops frames it has seen.
@internal
pub fn acknowledged(ack: Option(Int), kack: Int) -> Int {
  case ack {
    Some(value) if value > kack -> value
    _ -> kack
  }
}

// ---- skew and hello ----

@internal
pub fn skew_of(
  protocol: Int,
  declared_protocol: Result(Int, a),
  bundle: Option(String),
  expected: Option(String),
) -> Option(Skew) {
  case declared_protocol, bundle {
    Ok(declared), _ if declared != protocol -> Some(SkewProtocol)
    Error(_), _ -> Some(SkewProtocol)
    _, found if found != expected -> Some(SkewBundle)
    _, _ -> None
  }
}

@internal
pub fn restale(previous: Option(Skew), found: Skew) -> Skew {
  case previous {
    Some(SkewProtocol) -> SkewProtocol
    _ -> found
  }
}

@internal
pub fn check_skew(
  protocol: Int,
  greeting: Dynamic,
  expected_bundle: Option(String),
  bridge_bundle: Option(String),
  current_stale: Option(Skew),
  log_skew: fn(Skew, Dynamic, Dynamic) -> Nil,
) -> Option(Skew) {
  let declared_protocol =
    decode.run(greeting, decode.at(["protocol"], decode.int))
  let expected = option.or(expected_bundle, bridge_bundle)
  let found =
    skew_of(
      protocol,
      declared_protocol,
      driver_codec.field_string(greeting, "bundle"),
      expected,
    )
  case found {
    None -> current_stale
    Some(reason) -> {
      log_skew(
        reason,
        driver_codec.field_dynamic(greeting, "protocol")
          |> option.unwrap(driver_codec.none_atom()),
        driver_codec.field_dynamic(greeting, "bundle")
          |> option.unwrap(driver_codec.none_atom()),
      )
      Some(restale(current_stale, reason))
    }
  }
}

@internal
pub fn parse_hello_facts(greeting: Dynamic) -> HelloFacts {
  let target = supervision.target_of(greeting)
  let epoch =
    decode.run(greeting, decode.at(["epoch"], decode.int)) |> result.unwrap(0)
  let jobs =
    decode.run(greeting, decode.at(["jobs"], decode.list(decode.dynamic)))
    |> result.unwrap([])
    |> list.filter(driver_codec.is_map)
    |> list.map(kernel_frame.read)
  let hook_scope_epoch = case driver_codec.field_true(greeting, "hook_scope") {
    True -> Some(epoch)
    False -> None
  }
  let cells = case decode.run(greeting, decode.at(["cells"], decode.int)) {
    Ok(count) if count >= 0 -> count
    _ -> 0
  }
  let background_cells =
    driver_codec.parse_background_cells(driver_codec.field_dynamic(
      greeting,
      "background_cells",
    ))
  // A kernel from before awaited counts says none of its remote jobs wake
  // it.
  let external_update = case
    non_negative_field(greeting, "external"),
    non_negative_field(greeting, "awaited_external")
  {
    Ok(external), Ok(awaited) ->
      Some(#(
        external,
        awaited,
        driver_codec.parse_remote_jobs(driver_codec.field_dynamic(
          greeting,
          "external_jobs",
        )),
      ))
    _, _ -> None
  }
  HelloFacts(
    target:,
    epoch:,
    jobs:,
    hook_scope_epoch:,
    quiescent: driver_codec.field_true(greeting, "quiescent"),
    bloated: driver_codec.field_true(greeting, "bloated"),
    cells:,
    background_cells:,
    external_update:,
  )
}

fn non_negative_field(greeting: Dynamic, name: String) -> Result(Int, Nil) {
  case driver_codec.field_dynamic(greeting, name) {
    None -> Ok(0)
    Some(value) ->
      case decode.run(value, decode.int) {
        Ok(count) if count >= 0 -> Ok(count)
        _ -> Error(Nil)
      }
  }
}

/// Frames numbered while the kernel was not greeted were never written. If
/// a lagging record numbered any at or below what the kernel has seen, move
/// them all, in order, to just past it.
@internal
pub fn renumber_unsent(
  protocol_stale: Bool,
  unsent: Option(Int),
  kack: Int,
  out: Int,
  handle: LinkHandle,
) -> Result(Int, String) {
  case protocol_stale, unsent {
    True, _ -> Ok(out)
    False, Some(first) if first <= kack -> {
      let by = kack + 1 - first
      link_result(guarded(handle, fn() { handle.link.renumber(first, by) }))
      |> result.map(fn(_) { out + by })
    }
    _, _ -> Ok(out)
  }
}

@internal
pub fn replay_outbox(
  protocol_stale: Bool,
  out: Int,
  kack: Int,
  handle: LinkHandle,
  write_envelope: fn(Int, String) -> Nil,
) -> Result(Nil, String) {
  use <- bool.lazy_guard(when: protocol_stale, return: fn() {
    // Frames written for another protocol mean nothing to this kernel: they
    // are dropped, not replayed, and the kernel is swapped out.
    let _acked = link_ack(handle, out)
    Ok(Nil)
  })
  use pending <- result.try(link_result(guarded(handle, handle.link.pending)))
  list.each(pending, fn(frame) {
    use <- bool.guard(when: frame.0 <= kack, return: Nil)
    write_envelope(frame.0, frame.1)
  })
  Ok(Nil)
}

// ---- framing, delivery, host calls, and asks ----

@internal
pub fn attach_frame(
  kernel: String,
  token: String,
  in_seq: Int,
  grace: Int,
) -> String {
  json.object([
    #(
      "attach",
      json.object([
        #("kernel", json.string(kernel)),
        #("token", json.string(token)),
        #("ack", json.int(in_seq)),
        #("grace", json.int(grace)),
      ]),
    ),
  ])
  |> json.to_string
}

/// Decides whether a numbered frame is written now (when greeted) or recorded
/// as the first unsent seq waiting for hello.
@internal
pub fn deliver_decision(
  greeted: Bool,
  unsent: Option(Int),
  seq: Int,
) -> #(Bool, Option(Int)) {
  use <- bool.guard(when: greeted, return: #(True, unsent))
  #(False, option.or(unsent, Some(seq)))
}

@internal
pub fn persist_host_reply(
  handle: LinkHandle,
  out: Int,
  replayable: Option(Bool),
  greeted: Bool,
  id: String,
  reply: String,
) -> Result(#(Int, String), String) {
  let seq = out + 1
  let frame = wire.encode(wire.Reply(id:, value: reply))
  let persisted = case replayable {
    // Lost with the daemon, it is answered again when the kernel resends.
    // Its seq is still recorded: a restarted daemon that numbered its next
    // frame from below it would have the kernel drop that frame as a repeat.
    // Until the kernel greets it is saved too, so the hello sends it.
    Some(True) if greeted -> link_number(handle, seq)
    _ -> link_reply(handle, id, seq, frame)
  }
  result.map(persisted, fn(_) { #(seq, frame) })
}

@internal
pub fn classify_host_call(
  in_flight: Bool,
  id: String,
  frame: Dynamic,
  handle: LinkHandle,
) -> HostCallAction {
  use <- bool.guard(when: in_flight, return: IgnoreHostCall)
  let replayable =
    driver_codec.field_string(frame, "method") == Some("cells.started")
  use <- bool.guard(
    when: replayable,
    return: prepare_host_call(id, frame, True),
  )
  case link_call(handle, id) {
    link.Answered -> IgnoreHostCall
    // It ran, but its reply is gone: fail it rather than run it twice
    // or leave the cell waiting for an answer that never comes.
    link.Dropped ->
      FailHostCall(
        "unknown",
        "this call's reply was dropped while the kernel was detached; its outcome is unknown",
      )
    link.Unknown ->
      FailHostCall(
        "unknown",
        "albedo restarted while this call ran; its outcome is unknown",
      )
    link.Unavailable ->
      FailHostCall(
        "unavailable",
        "the kernel ledger is unavailable; could not verify call state",
      )
    link.Fresh -> prepare_host_call(id, frame, False)
  }
}

fn prepare_host_call(
  id: String,
  frame: Dynamic,
  replayable: Bool,
) -> HostCallAction {
  case
    driver_codec.field_string(frame, "method"),
    driver_codec.field_dynamic(frame, "args")
  {
    Some(method), Some(args) -> {
      let sent = case replayable && driver_codec.is_map(args) {
        True ->
          driver_codec.maps_put(
            dynamic.string("call"),
            dynamic.string(id),
            args,
          )
        False -> args
      }
      RunHostCall(method, sent, replayable)
    }
    _, _ -> FailHostCall("invalid", "invalid host request")
  }
}

@internal
pub fn classify_ask(
  connected: Bool,
  is_claims: Bool,
  claims_by: Int,
  now: Int,
  within_ms: Int,
) -> AskAction {
  use <- bool.guard(when: !connected, return: AskUnreachable)
  use <- bool.guard(when: !is_claims, return: AskNow(within_ms))
  case recovery.claim_wait(claims_by, now) {
    Ok(left) -> AskRequeue(left)
    Error(Nil) -> AskClaimExpired
  }
}

// ---- the session link ----

/// Runs a link callback while its store's owner lives. A callback that
/// raises is logged and counts as unavailable.
fn guarded(handle: LinkHandle, run: fn() -> a) -> Result(a, Nil) {
  use <- bool.guard(when: !process.is_alive(handle.owner), return: Error(Nil))
  case albedo_protect.attempt(run) {
    Ok(value) -> Ok(value)
    Error(reason) -> {
      native.log(KernelLink(reason))
      Error(Nil)
    }
  }
}

@internal
pub fn link_persist(
  handle: LinkHandle,
  seq: Int,
  frame: String,
  cell: Option(#(String, String)),
) -> Result(Nil, String) {
  link_result(
    guarded(handle, fn() {
      handle.link.persist(seq, frame, undropped(handle), cell)
    }),
  )
}

fn link_number(handle: LinkHandle, seq: Int) -> Result(Nil, String) {
  link_result(guarded(handle, fn() { handle.link.number(seq) }))
}

fn link_reply(
  handle: LinkHandle,
  id: String,
  seq: Int,
  frame: String,
) -> Result(Nil, String) {
  link_result(
    guarded(handle, fn() {
      handle.link.reply(id, seq, frame, undropped(handle))
    }),
  )
}

fn link_result(outcome: Result(Result(a, String), Nil)) -> Result(a, String) {
  case outcome {
    Ok(value) -> value
    Error(Nil) -> Error("kernel ledger is unavailable")
  }
}

@internal
pub fn persistence_error(reason: String) -> String {
  use <- bool.guard(
    when: reason == "",
    return: "kernel ledger persistence failed",
  )
  "kernel ledger persistence failed: " <> reason
}

fn link_ack(handle: LinkHandle, upto: Int) -> Result(Nil, Nil) {
  guarded(handle, fn() { handle.link.ack(upto) })
}

fn link_call(handle: LinkHandle, id: String) -> link.CallState {
  guarded(handle, fn() { handle.link.call(id) })
  |> result.unwrap(link.Unavailable)
}

@internal
pub fn link_record(handle: LinkHandle, fields: Dynamic) -> Nil {
  let _recorded = guarded(handle, fn() { handle.link.record(fields) })
  Nil
}

@internal
pub fn link_forget(handle: LinkHandle) -> Result(Result(Nil, String), Nil) {
  guarded(handle, handle.link.forget)
}

@internal
pub fn link_own(handle: LinkHandle, groups: String) -> Nil {
  let _owned = guarded(handle, fn() { handle.link.own(groups) })
  Nil
}

@internal
pub fn link_orphan(handle: LinkHandle) -> Result(Result(Nil, String), Nil) {
  guarded(handle, handle.link.orphan)
}

@internal
pub fn link_lose(handle: LinkHandle, reason: Option(String)) -> Nil {
  let _lost = guarded(handle, fn() { handle.link.lose(reason) })
  Nil
}

/// The acknowledgment the outbox has not applied yet, or 0.
fn undropped(handle: LinkHandle) -> Int {
  use <- bool.guard(when: handle.kack <= handle.kdropped, return: 0)
  handle.kack
}
