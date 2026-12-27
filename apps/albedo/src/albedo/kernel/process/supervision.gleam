//// Checked process stops for kernels, their job groups, and spares.
////
//// One helper process (`albedo_signal.py`) ends every target and returns
//// its verdicts. It runs where the targets live: the pids of a remote kernel
//// and its jobs are that host's, so their ladder runs there over ssh and
//// never here. When ssh cannot reach the host the targets are left to the
//// kernel's own grace exit, and the error says so. `termination.gleam`
//// judges the verdicts.

import albedo/kernel/process/native
import albedo/kernel/process/signal_helper
import albedo/kernel/process/termination
import albedo/platform/host/environment
import albedo/platform/host/python_tree
import albedo/workspace/ssh
import albedo_bytes/term
import albedo_clock
import albedo_file
import albedo_file/info as file_info
import albedo_ports
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/erlang/port.{type Port}
import gleam/erlang/process
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// A local stop's wait for one helper process.
const helper_wait_ms = 4000

/// A helper run over ssh.
const remote_helper_wait_ms = 15_000

/// The ladder's patience: TERM, then KILL.
pub const term_ms = 250

pub const kill_ms = 1000

/// The most a helper may print.
const helper_output_bytes = 65_536

/// How the driver reaches a kernel on another host: the commands it runs
/// there over ssh.
pub type Remote {
  Remote(commands: ssh.Commands, host: String)
}

/// A process the kernel declared: the kernel itself, a spare, or a job's
/// group leader.
pub type Proc {
  Proc(
    pid: Option(Int),
    pgid: Option(Int),
    leader: Option(String),
    command: String,
    service: Bool,
    cell: Option(String),
    /// Wall-clock milliseconds at the frame that reported a job's group.
    started: Option(Int),
  )
}

/// Identity a process declared for itself, by its `pid`.
pub fn target_of(fields: Dynamic) -> Proc {
  proc(fields, field_int(fields, "pid"))
}

/// A job's group, by its `pid`, or its `pgid` without one.
pub fn group_of(fields: Dynamic) -> Proc {
  let pid = case field_int(fields, "pid") {
    Some(pid) -> Some(pid)
    None -> field_int(fields, "pgid")
  }
  proc(fields, pid)
}

fn proc(fields: Dynamic, pid: Option(Int)) -> Proc {
  Proc(
    pid:,
    pgid: field_int(fields, "pgid"),
    leader: field_string(fields, "leader"),
    command: field_string(fields, "command") |> option.unwrap(""),
    service: decode.run(fields, decode.at(["service"], decode.bool)) == Ok(True),
    cell: field_string(fields, "cell"),
    started: None,
  )
}

fn field_int(fields: Dynamic, name: String) -> Option(Int) {
  decode.run(fields, decode.at([name], decode.int)) |> option.from_result
}

fn field_string(fields: Dynamic, name: String) -> Option(String) {
  decode.run(fields, decode.at([name], decode.string)) |> option.from_result
}

/// A recorded kernel's `owned` column: its identity from its last hello and
/// the job groups it owned. A record keeps neither a group's cell nor when
/// it started.
pub fn owned(owned: String) -> #(Option(Proc), Dict(String, Proc)) {
  let forget = fn(found: Proc) { Proc(..found, cell: None, started: None) }
  case json.parse(owned, decode.dynamic) {
    Error(_) -> #(None, dict.new())
    Ok(record) -> {
      let target = case field_int(record, "pid") {
        Some(pid) if pid > 1 -> Some(forget(target_of(record)))
        _ -> None
      }
      let groups =
        decode.run(
          record,
          decode.at(["groups"], decode.dict(decode.string, decode.dynamic)),
        )
        |> result.unwrap(dict.new())
        |> dict.map_values(fn(_, fields) { forget(group_of(fields)) })
      #(target, groups)
    }
  }
}

/// The groups as the record's `groups` column keeps them.
pub fn groups_json(groups: Dict(String, Proc)) -> String {
  dict.to_list(groups)
  |> list.map(fn(entry) { #(entry.0, proc_json(entry.1)) })
  |> json.object
  |> json.to_string
}

fn proc_json(group: Proc) -> Json {
  let fields = [
    #("pid", json.nullable(group.pid, json.int)),
    #("pgid", json.nullable(group.pgid, json.int)),
    #("leader", json.nullable(group.leader, json.string)),
    #("command", json.string(group.command)),
    #("service", json.bool(group.service)),
    #("cell", json.nullable(group.cell, json.string)),
  ]
  json.object(case group.started {
    Some(started) -> list.append(fields, [#("started", json.int(started))])
    None -> fields
  })
}

/// One target of a stop: its label and checked identity.
pub type Target {
  Target(
    label: String,
    pid: Option(Int),
    pgid: Option(Int),
    leader: Option(String),
  )
}

pub fn target_spec(label: String, of: Proc) -> Target {
  Target(label, of.pid, of.pgid, of.leader)
}

/// Every job group, labeled `job <id>`.
pub fn job_specs(groups: Dict(String, Proc)) -> List(Target) {
  dict.to_list(groups)
  |> list.map(fn(entry) { target_spec("job " <> entry.0, entry.1) })
}

fn target_json(target: Target) -> Json {
  // A leader the kernel did not declare is left out: the helper takes only
  // a text as a process identity.
  let leader = case target.leader {
    Some(leader) -> [#("leader", json.string(leader))]
    None -> []
  }
  json.object([
    #("label", json.string(target.label)),
    #("pid", json.nullable(target.pid, json.int)),
    #("pgid", json.nullable(target.pgid, json.int)),
    ..leader
  ])
}

/// What a stop came to.
pub type Supervised {
  /// The helper confirmed every target, with its verdicts.
  Answered(List(Dynamic))
  /// The helper answered without confirming every target.
  Unconfirmed(reason: String, verdicts: List(Dynamic))
  Failed(String)
}

/// Ends `targets`, on the remote host when there is one.
pub fn supervise(
  remote: Option(Remote),
  targets: List(Target),
  term: Int,
  kill: Int,
) -> Supervised {
  case targets {
    [] -> Answered([])
    _ ->
      case supervise_targets(remote, targets, term, kill) {
        Ok(verdicts) ->
          case
            termination.judge(
              list.map(targets, fn(target) { target.label }),
              verdicts,
            )
          {
            termination.ConfirmedTermination -> Answered(verdicts)
            termination.UnconfirmedCleanup(reason) ->
              Unconfirmed(reason, verdicts)
          }
        Error(reason) -> Failed(reason)
      }
  }
}

/// Whether a stop is confirmed, or why not.
pub fn verdict(supervised: Supervised) -> Result(Nil, String) {
  case supervised {
    Unconfirmed(reason, _) -> Error(reason)
    Failed(reason) -> Error(reason)
    Answered(verdicts) ->
      case termination.judge([], verdicts) {
        termination.ConfirmedTermination -> Ok(Nil)
        termination.UnconfirmedCleanup(reason) -> Error(reason)
      }
  }
}

fn supervise_targets(
  remote: Option(Remote),
  targets: List(Target),
  term: Int,
  kill: Int,
) -> Result(List(Dynamic), String) {
  let request =
    json.object([
      #("targets", json.array(targets, target_json)),
      #("term_ms", json.int(term)),
      #("kill_ms", json.int(kill)),
    ])
    |> json.to_string
  case remote {
    Some(Remote(commands, host)) -> {
      let #(executable, args, environment) =
        ssh_command(commands, commands.signal)
      run_helper(
        executable,
        args,
        environment,
        remote_helper_wait_ms,
        Some(request <> "\n"),
      )
      |> result.map_error(fn(reason) {
        "ending the kernel on "
        <> host
        <> " over ssh failed, so its own grace exit is left to end it: "
        <> reason
      })
    }
    None ->
      case python_tree.local_paths() {
        Ok(#(python, script)) ->
          case signal_helper.request(request, helper_wait_ms) {
            signal_helper.Unavailable ->
              run_helper(
                native.python(python, "signal"),
                [
                  "-u",
                  albedo_file.join(
                    albedo_file.dirname(script),
                    "albedo_signal.py",
                  ),
                  request,
                ],
                environment.clean(),
                helper_wait_ms,
                None,
              )
            signal_helper.Failed(reason) -> Error(reason)
            signal_helper.Answered(answer) -> termination.answer(answer)
          }
        Error(missing) -> Error(native.term_text(term.to_dynamic(missing)))
      }
  }
}

/// The kernels this home's run directories hold that no record names. The
/// Python owner validates identities and process groups.
pub fn discover(
  home: String,
  known: List(String),
) -> Result(List(Dynamic), String) {
  let runs = albedo_file.join(home, "run")
  case list_dir(runs) {
    Error(NoDirectory) -> Ok([])
    Ok(entries) -> {
      let recorded =
        list.map(known, fn(path) { #(path, Nil) }) |> dict.from_list
      case
        list.all(entries, fn(entry) {
          dict.has_key(recorded, albedo_file.join(runs, entry))
        })
      {
        True -> Ok([])
        False -> discover_unknown(home, known)
      }
    }
    Error(Unlistable) -> discover_unknown(home, known)
  }
}

fn discover_unknown(
  home: String,
  known: List(String),
) -> Result(List(Dynamic), String) {
  case python_tree.local_paths() {
    Ok(#(python, script)) -> {
      let request =
        json.object([
          #("discover", json.string(home)),
          #("known", json.array(known, json.string)),
        ])
        |> json.to_string
      run_helper(
        native.python(python, "signal"),
        [
          "-u",
          albedo_file.join(albedo_file.dirname(script), "albedo_signal.py"),
          "-",
        ],
        environment.clean(),
        helper_wait_ms,
        Some(request <> "\n"),
      )
    }
    Error(missing) -> Error(native.term_text(term.to_dynamic(missing)))
  }
}

/// ssh to a remote kernel's host, running one of the commands
/// `albedo_ssh.py` built for it: the executable, its arguments, and the
/// environment. Nothing is quoted here.
pub fn ssh_command(
  commands: ssh.Commands,
  command: String,
) -> #(String, List(String), List(#(Charlist, Dynamic))) {
  let #(ssh, options) = case commands.argv {
    [ssh, ..options] -> #(ssh, options)
    [] -> #("ssh", [])
  }
  let executable = albedo_ports.find_executable(ssh) |> result.unwrap(ssh)
  let environment = case commands.auth_sock {
    Some(socket) -> [
      #(
        charlist.from_string("SSH_AUTH_SOCK"),
        term.to_dynamic(charlist.from_string(socket)),
      ),
      ..environment.clean()
    ]
    None -> environment.clean()
  }
  #(executable, list.append(options, [command]), environment)
}

/// A kernel's run directory goes, and a local kernel's claim on a saved
/// python tree with it. Call it only once the kernel and its jobs are
/// confirmed gone. A remote one goes with a short ssh command, and the kernel
/// exits within a second of it disappearing, as a local one does.
pub fn remove_run_dir(remote: Option(Remote), run_dir: String) -> Nil {
  case remote {
    Some(Remote(commands, _)) -> {
      let #(executable, args, environment) =
        ssh_command(commands, commands.remove)
      let _removed =
        run_helper(
          executable,
          args,
          environment,
          remote_helper_wait_ms,
          Some(run_dir <> "\n"),
        )
      Nil
    }
    None -> {
      let _deleted = albedo_file.delete_tree(run_dir)
      // Callers have confirmed the kernel and its jobs gone, so nothing runs
      // from the saved python tree it may have claimed.
      python_tree.release(run_dir)
    }
  }
}

/// Runs one helper and decodes its one answer. `input`, when there is one,
/// is its stdin. The helper has its own OS alarm, under `wait`.
fn run_helper(
  executable: String,
  args: List(String),
  environment: List(#(Charlist, Dynamic)),
  wait: Int,
  input: Option(String),
) -> Result(List(Dynamic), String) {
  case
    native.open(executable, [
      native.Binary,
      native.ExitStatus,
      native.UseStdio,
      native.Args(args),
      native.Env(environment),
    ])
  {
    Error(reason) -> Error(reason)
    Ok(port) -> {
      case input {
        Some(line) -> native.command(port, bytes_tree.from_string(line))
        None -> Nil
      }
      collect(port, Ok(<<>>), albedo_clock.monotonic_ms() + wait)
    }
  }
}

/// Drains to `exit_status` even past the output bound: closing a port alone
/// is not proof its child exited. `Error(Nil)` is output past the bound.
fn collect(
  port: Port,
  buffer: Result(BitArray, Nil),
  deadline: Int,
) -> Result(List(Dynamic), String) {
  use <- bool.lazy_guard(
    when: albedo_clock.monotonic_ms() >= deadline,
    return: fn() {
      native.close(port)
      Error("termination helper timed out")
    },
  )
  let selector =
    process.new_selector()
    |> native.select(native.port_to_dynamic(port), fn(event) { event })
  case process.selector_receive(selector, 50), buffer {
    Ok(native.Data(data)), Ok(kept) ->
      collect(port, append_helper_output(kept, data), deadline)
    Ok(native.Data(_)), Error(Nil) -> collect(port, buffer, deadline)
    Ok(native.Exited(0)), Ok(kept) -> decode_verdict(kept)
    Ok(native.Exited(0)), Error(Nil) ->
      Error("termination helper output exceeded")
    Ok(native.Exited(status)), _ -> Error(helper_exit_error(status, buffer))
    Ok(_), _ -> collect(port, buffer, deadline)
    // A port that closed without an exit status: its program is gone.
    Error(Nil), _ -> continue_if_open(port, buffer, deadline)
  }
}

fn append_helper_output(
  kept: BitArray,
  data: BitArray,
) -> Result(BitArray, Nil) {
  case bit_array.byte_size(kept) + bit_array.byte_size(data) {
    size if size <= helper_output_bytes -> Ok(bit_array.append(kept, data))
    _ -> Error(Nil)
  }
}

fn helper_exit_error(status: Int, buffer: Result(BitArray, Nil)) -> String {
  let output = case buffer {
    Ok(kept) -> term.to_dynamic(kept)
    Error(Nil) -> atom.to_dynamic(atom.create("overflow"))
  }
  native.term_text(
    term.to_dynamic(#(atom.create("helper_exit"), status, output)),
  )
}

fn continue_if_open(
  port: Port,
  buffer: Result(BitArray, Nil),
  deadline: Int,
) -> Result(List(Dynamic), String) {
  use <- bool.guard(
    !native.is_open(port),
    Error("termination helper port exited"),
  )
  collect(port, buffer, deadline)
}

fn decode_verdict(buffer: BitArray) -> Result(List(Dynamic), String) {
  case json.parse_bits(buffer, decode.dynamic) {
    Ok(answer) -> termination.answer(answer)
    Error(reason) ->
      Error(
        native.term_text(
          term.to_dynamic(#(
            atom.create("bad_verdict"),
            string.inspect(reason),
            buffer,
          )),
        ),
      )
  }
}

/// Why a directory could not be listed: it is not there, or anything else.
type ListFailure {
  NoDirectory
  Unlistable
}

fn list_dir(path: String) -> Result(List(String), ListFailure) {
  case file_info.list(path) {
    Ok(entries) -> Ok(entries)
    Error(file_info.Missing) -> Error(NoDirectory)
    Error(file_info.Unreadable(_)) -> Error(Unlistable)
  }
}
