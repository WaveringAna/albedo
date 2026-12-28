//// Timed modules run first. Each remaining module keeps its tests in order;
//// test/resources.py bounds the number of modules in each parallel batch.

import albedo_test_home
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom.{type Atom}
import gleam/erlang/charlist.{type Charlist}
import gleam/int
import gleam/list
import gleam/string

/// Modules whose tests mutate VM-wide state or wait out a wall-clock window
/// (a runtime that must answer in a second while its store is suspended, a
/// loopback server that must be reached in time). With a hundred modules
/// starting at once those windows are starved, so these run first and
/// alone: each passes under machine load by itself, and failed only against
/// the rest of the suite.
const timed = [
  // Install a daemon-wide observation registry for their duration.
  "albedo@agent@model_loop@loop@loop_metrics_test",
  "albedo@agent@model_loop@loop@tool_metrics_test",
  "albedo@session@turns@turn_metrics_test",
  "albedo@runtime@pressure_metrics_test",
  "albedo@kernel@driver@probe_metrics_test",
  "albedo@kernel@cell_metrics_test",
  "albedo@kernel@rerun_metrics_test",
  "albedo@session@history@history_metrics_test",
  "albedo@agent@context@compaction_metrics_test",
  "albedo@observation@stall_metrics_test",
  "albedo@observation@bus_metrics_test",
  "albedo@observation@telemetry@request_metrics_test",
  "albedo@session@agents@schedule_metrics_test",
  "albedo@observation@telemetry@store_metrics_test",
  "albedo@observation@telemetry@followup_test",
  "albedo@observation@telemetry@delivery_receipts_test",
  "albedo@observation@telemetry@writer_activity_test",
  "albedo@observation@telemetry@count_metrics_test",
  "albedo@kernel@binding_metrics_test",
  "albedo@session@agents@agent_metrics_test",
  "albedo@kernel@job_metrics_test",
  "albedo@platform@accounts@quota_metrics_test",
  "albedo@observation@telemetry@delivery_metrics_test",
  "albedo@kernel@driver@recovery_metrics_test",
  "albedo@agent@model_loop@retry@retry_metrics_test",
  "albedo@observation@telemetry@rotation_metrics_test",
  "albedo@observation@telemetry@checkpoint_metrics_test",
  "albedo@runtime@occupancy_metrics_test",
  "albedo@platform@settings@metrics_settings_test",
  "albedo@records@storage@mail@inbox_metrics_test",
  "albedo@observation@telemetry@forward_metrics_test",
  "albedo@records@usage@request_metrics_test",
  "albedo@http@listener_test",
  "albedo@runtime@runtime_test",
  // Stops runtimes against deadlines of about a second with storage held.
  "albedo@runtime@runtime_stop_test",
  "albedo@assembly@composition@request@stream_http_test",
  // Writes a sealed extension cache, which swaps HOME, PATH and TMPDIR.
  "albedo@assembly@composition@extensions@extension_cache_test",
  "albedo@assembly@composition@providers@github_copilot_sign_in_test",
  "albedo@assembly@composition@providers@opencode_go_sign_in_test",
  // Installs a VM-wide sqlight:query/4 trace also used by retrieval benchmarks.
  "albedo@assembly@composition@messaging@webhooks_test",
  // Both count transcript_codec:unpack calls through a VM-wide trace pattern;
  // either one's cleanup clears the other's pattern mid-count.
  "albedo@assembly@composition@history@lcm_preparation_test",
  "albedo@assembly@composition@history@retrieval_performance_test",
  // Counts the VM's atoms, which other suites may create meanwhile.
  "albedo@platform@accounts@oauth_test",
  // Puts a fake ffmpeg first on PATH.
  "albedo@runtime@media_copies_test",
  // swaps HOME and NEXUS_CLI for the whole VM, which parallel suites would see.
  "albedo@assembly@composition@providers@nexus_sign_in_test",
]

/// An eunit test set, encoding as `{inorder, Modules}` and
/// `{inparallel, Limit, Sets}`.
type Set {
  Inorder(List(Atom))
  Inparallel(Int, List(Set))
}

/// The eunit options the runner passes, each encoding as the eunit term of
/// the same name.
type EunitOption {
  Verbose
  NoTty
  Report(#(Atom, List(ReportOption)))
  ScaleTimeouts(Int)
}

type ReportOption {
  Colored(Bool)
}

pub fn main() -> Nil {
  albedo_test_home.isolate()
  // albedo_test.gleam is the executable entrypoint, not a test suite.
  let modules =
    wildcard(
      charlist.from_string("**/*_test.{erl,gleam}"),
      charlist.from_string("test"),
    )
    |> list.map(charlist.to_string)
    |> list.filter(fn(path) {
      path != "albedo_test.gleam" && !string.starts_with(path, "albedo/manual/")
    })
    |> list.map(module)
  case modules {
    [] -> panic as "no_test_modules: no *_test module under test/"
    _ -> Nil
  }
  list.each(modules, require_tests)
  preload()
  let timed =
    list.map(timed, atom.create) |> list.filter(list.contains(modules, _))
  let rest = list.filter(modules, fn(module) { !list.contains(timed, module) })
  let result =
    eunit_test(
      [
        Inorder(timed),
        Inparallel(workers(), list.map(rest, fn(module) { Inorder([module]) })),
      ],
      [
        Verbose,
        NoTty,
        Report(#(atom.create("gleeunit_progress"), [Colored(True)])),
        ScaleTimeouts(10),
      ],
    )
  // A module that saved settings in the shared home fails the run even when
  // every test passed: the other modules' compositions read that home.
  let shared = albedo_test_home.cleanup()
  halt(case result == atom.to_dynamic(atom.create("ok")), shared {
    True, [] -> 0
    _, _ -> 1
  })
}

/// The VM loads a module the first time something calls it. Left to that,
/// the first test to start a runtime loads most of the app inside its eunit
/// limit, one file read at a time. Under test/manual/stress.py on two cores
/// that took 34 s of runtime_test's 50; loading every built module up front,
/// under half a second on an idle machine, keeps it out of each test's time.
fn preload() -> Nil {
  let build = absolute(charlist.from_string("build"))
  let modules =
    all_available()
    |> list.filter_map(fn(available) {
      let #(name, file, loaded) = available
      case loaded, is_list(file) {
        False, True ->
          case string.starts_with(absolute(unsafe_charlist(file)), build) {
            True -> Ok(atom.create(charlist.to_string(name)))
            False -> Error(Nil)
          }
        _, _ -> Error(Nil)
      }
    })
  let loaded = ensure_modules_loaded(modules)
  case loaded == atom.to_dynamic(atom.create("ok")) {
    True -> Nil
    False -> panic as { "preload_failed: " <> string.inspect(loaded) }
  }
}

fn workers() -> Int {
  let output =
    os_cmd(charlist.from_string("python3 ../../test/resources.py --get gleam"))
  let assert Ok(workers) = int.parse(string.trim(charlist.to_string(output)))
  workers
}

/// Fails the run when `module` does not load or exports no eunit test: a
/// test file whose functions lost their `_test` suffix would otherwise pass
/// by running nothing.
fn require_tests(module: Atom) -> Nil {
  let loaded = ensure_loaded(module)
  assert loaded == to_dynamic(#(atom.create("module"), module))
    as { "no_tests_in_module " <> atom.to_string(module) <> ": not loaded" }
  let has_tests =
    module_info(module, atom.create("module_info"), [atom.create("exports")])
    |> list.any(fn(export) {
      let #(name, arity) = export
      let name = atom.to_string(name)
      arity == 0
      && { string.ends_with(name, "_test") || string.ends_with(name, "_test_") }
    })
  case has_tests {
    True -> Nil
    False -> panic as { "no_tests_in_module " <> atom.to_string(module) }
  }
}

/// A test file's module: a Gleam path's segments joined by `@`, or an
/// Erlang file's base name.
fn module(path: String) -> Atom {
  case string.ends_with(path, ".gleam") {
    True ->
      path
      |> string.drop_end(string.length(".gleam"))
      |> string.replace("/", "@")
      |> atom.create
    False ->
      case list.last(string.split(path, "/")) {
        Ok(name) -> atom.create(string.drop_end(name, string.length(".erl")))
        Error(Nil) -> atom.create(path)
      }
  }
}

fn absolute(path: Charlist) -> String {
  charlist.to_string(absname(path))
}

@external(erlang, "filelib", "wildcard")
fn wildcard(pattern: Charlist, cwd: Charlist) -> List(Charlist)

@external(erlang, "code", "ensure_loaded")
fn ensure_loaded(module: Atom) -> Dynamic

@external(erlang, "erlang", "apply")
fn module_info(
  module: Atom,
  function: Atom,
  arguments: List(Atom),
) -> List(#(Atom, Int))

@external(erlang, "code", "all_available")
fn all_available() -> List(#(Charlist, Dynamic, Bool))

@external(erlang, "code", "ensure_modules_loaded")
fn ensure_modules_loaded(modules: List(Atom)) -> Dynamic

@external(erlang, "filename", "absname")
fn absname(path: Charlist) -> Charlist

@external(erlang, "erlang", "is_list")
fn is_list(value: Dynamic) -> Bool

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn unsafe_charlist(value: Dynamic) -> Charlist

@external(erlang, "eunit", "test")
fn eunit_test(tests: List(Set), options: List(EunitOption)) -> Dynamic

@external(erlang, "os", "cmd")
fn os_cmd(command: Charlist) -> Charlist

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil
