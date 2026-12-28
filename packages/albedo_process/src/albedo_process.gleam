//// Process helpers: naming a process for observation, naming a callback
//// without its environment, collecting a process's garbage once what it
//// holds grows, bounding a process's memory, lowering a background job's
//// priority, and starting or stopping linked workers cleanly.

import albedo_protect
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/otp/actor
import gleam/result

/// Names the calling process for observation, as `{Kind, Id}`, the label
/// `proc_lib` reports and an operator's inspection can find it by.
pub fn label(kind: Atom, id: id) -> Nil {
  set_label(#(kind, id))
  Nil
}

/// `module:name` of a callback. Only its function metadata is read: a
/// closure's environment is never printed, since it may hold secrets.
/// A closure whose module is not loaded yet, such as one the sealed extension
/// cache decoded, has no name until it runs, so it reads `module:fun/Arity`.
pub fn callback_name(callback: callback) -> String {
  let module: Atom = fun_info(callback, Module).1
  let name = case decode.run(fun_info(callback, Name).1, atom.decoder()) {
    Ok(name) -> atom.to_string(name)
    Error(_) -> "fun/" <> int.to_string(fun_info(callback, Arity).1)
  }
  atom.to_string(module) <> ":" <> name
}

/// Collects the calling process's garbage once its heap and the off-heap
/// binaries it references pass `words` together. A process that hands large
/// binaries on keeps a small heap, and an idle one never collects by itself:
/// without this it pins the last ones it handled.
pub fn collect_over(words: Int) -> Nil {
  use <- bool.guard(when: held_words() <= words, return: Nil)
  garbage_collect()
  Nil
}

/// Kills the caller at garbage collection if its heap and referenced binaries
/// exceed `words`. Spawned processes do not inherit the limit.
pub fn limit_memory(words: Int) -> Nil {
  let _previous =
    process_flag(
      MaxHeapSize,
      dict.from_list([
        #(Size, dynamic.int(words)),
        #(Kill, dynamic.bool(True)),
        #(ErrorLogger, dynamic.bool(True)),
        #(IncludeSharedBinaries, dynamic.bool(True)),
      ]),
    )
  Nil
}

type ProcessFlag {
  MaxHeapSize
  Priority
}

type MemoryLimit {
  Size
  Kill
  ErrorLogger
  IncludeSharedBinaries
}

/// Unlinks `pid` from the calling process and terminates it with `kill`, so
/// killing a linked worker does not bring down the caller too.
pub fn unlink_and_kill(pid: process.Pid) -> Nil {
  process.unlink(pid)
  process.kill(pid)
}

/// Terminates the calling process with `kill`, propagating exit signals to
/// any linked helpers.
pub fn kill_self() -> Nil {
  process.kill(process.self())
}

/// Runs the calling process at low priority from now on, so a background job
/// yields its scheduler to every request.
pub fn lower_priority() -> Nil {
  let _previous = process_flag(Priority, Low)
  Nil
}

type Priority {
  Low
}

// It answers the flag's previous value.
@external(erlang, "erlang", "process_flag")
fn process_flag(flag: ProcessFlag, value: value) -> Dynamic

/// Starts a linked worker with `spawn`, waiting up to `timeout_ms` for it to
/// create and hand back its typed subject before running `run`. If the worker
/// does not report its subject in time, unlinks and kills it so a slow worker
/// cannot run beside a replacement or take the caller down with it.
pub fn start_linked_worker(
  spawn: fn(fn() -> Nil) -> process.Pid,
  timeout_ms: Int,
  run: fn(process.Subject(message)) -> Nil,
) -> Result(#(process.Pid, process.Subject(message)), Nil) {
  let started = process.new_subject()
  let pid =
    spawn(fn() {
      let subject = process.new_subject()
      process.send(started, subject)
      run(subject)
    })
  case process.receive(started, timeout_ms) {
    Ok(subject) -> Ok(#(pid, subject))
    Error(Nil) -> {
      unlink_and_kill(pid)
      Error(Nil)
    }
  }
}

/// Casts a fixed registered service atom to a typed `process.Name`.
@external(erlang, "gleam_stdlib", "identity")
pub fn static_name(name: Atom) -> process.Name(message)

/// Decodes an Erlang `pid()` from a dynamic term.
pub fn decode_pid(value: Dynamic) -> Result(process.Pid, Nil) {
  use <- bool.guard(when: !is_pid(value), return: Error(Nil))
  Ok(unsafe_pid(value))
}

/// A `gleam/dynamic/decode` decoder for Erlang process identifiers.
pub fn pid_decoder() -> decode.Decoder(process.Pid) {
  decode.new_primitive_decoder("Pid", fn(value) {
    case decode_pid(value) {
      Ok(pid) -> Ok(pid)
      Error(Nil) -> Error(process.self())
    }
  })
}

/// The calling process's heap plus the binaries it references, in words, as
/// the collector last counted them.
fn held_words() -> Int {
  let sizes = {
    use name <- decode.field(0, atom.decoder())
    use words <- decode.field(1, decode.int)
    decode.success(#(atom.to_string(name), words))
  }
  process_info(self(), GarbageCollectionInfo)
  |> decode.run(decode.at([1], decode.list(sizes)))
  |> result.unwrap([])
  |> list.filter(fn(size) {
    list.contains(
      [
        "heap_block_size",
        "old_heap_block_size",
        "mbuf_size",
        "bin_vheap_size",
        "bin_old_vheap_size",
      ],
      size.0,
    )
  })
  |> list.fold(0, fn(total, size) { total + size.1 })
}

type FunctionInfoItem {
  Arity
  Module
  Name
}

type ProcessInfoItem {
  GarbageCollectionInfo
}

@external(erlang, "proc_lib", "set_label")
fn set_label(label: #(Atom, id)) -> Atom

@external(erlang, "erlang", "fun_info")
fn fun_info(callback: callback, item: FunctionInfoItem) -> #(Atom, value)

@external(erlang, "erlang", "self")
fn self() -> Dynamic

@external(erlang, "erlang", "process_info")
fn process_info(pid: Dynamic, item: ProcessInfoItem) -> Dynamic

@external(erlang, "erlang", "garbage_collect")
fn garbage_collect() -> Bool

/// Returns an integer unique within this Erlang VM instance for the default
/// `erlang:unique_integer/0` modifier set (values from different modifier sets
/// can overlap).
@external(erlang, "erlang", "unique_integer")
pub fn unique_integer() -> Int

/// Returns a positive integer unique within this Erlang VM instance for the
/// `[positive]` modifier set (values from different modifier sets can overlap).
pub fn unique_positive_integer() -> Int {
  erlang_unique_integer([Positive])
}

/// Returns a strictly increasing positive integer unique within this Erlang VM
/// instance for the `[monotonic, positive]` modifier set (values from different
/// modifier sets can overlap).
pub fn unique_monotonic_positive_integer() -> Int {
  erlang_unique_integer([Monotonic, Positive])
}

type UniqueOption {
  Monotonic
  Positive
}

@external(erlang, "erlang", "unique_integer")
fn erlang_unique_integer(options: List(UniqueOption)) -> Int

/// Formats an Erlang pid in standard `<A.B.C>` notation.
pub fn format_pid(pid: process.Pid) -> String {
  charlist.to_string(pid_to_list(pid))
}

/// Formats an OTP exit reason for logs and error messages.
pub fn describe_exit_reason(reason: process.ExitReason) -> String {
  case reason {
    process.Normal -> "normal"
    process.Killed -> "killed"
    process.Abnormal(cause) -> albedo_protect.describe(cause)
  }
}

/// Formats an `actor.StartError` for logs and error messages.
pub fn describe_start_error(error: actor.StartError) -> String {
  case error {
    actor.InitFailed(reason) -> reason
    actor.InitTimeout -> "initialisation timed out"
    actor.InitExited(reason) ->
      "initialiser exited: " <> describe_exit_reason(reason)
  }
}

/// Formats a monitor `Down` notification for logs and error messages.
pub fn describe_down(down: process.Down) -> String {
  case down {
    process.ProcessDown(_, pid, reason) ->
      format_pid(pid) <> " exited: " <> describe_exit_reason(reason)
    process.PortDown(_, _, reason) ->
      "port exited: " <> describe_exit_reason(reason)
  }
}

@external(erlang, "erlang", "pid_to_list")
fn pid_to_list(pid: process.Pid) -> Charlist

@external(erlang, "erlang", "is_pid")
fn is_pid(value: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_pid(value: Dynamic) -> process.Pid
