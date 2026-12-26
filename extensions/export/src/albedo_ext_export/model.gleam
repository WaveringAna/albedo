//// The secrets model an export runs: which files it is, where this machine
//// has them, and the program that runs it. An export finds or downloads the
//// model itself, so nothing is downloaded until a person starts one.

import albedo_env
import albedo_ext_export/ledger
import albedo_ext_export/stop.{type Stop, Cancelled, Failed}
import albedo_file
import albedo_local_models.{File, Model, Store} as local_models
import albedo_ports/subprocess
import albedo_process
import albedo_protect
import albedo_sdk/network
import albedo_sdk/network_context
import albedo_sdk/priv
import albedo_sdk/settings
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const tagger_path = "onnx/tagger.int8.onnx"

const tokenizer_path = "tokenizer/tokenizer.json"

/// The model exports run. Changing it changes what they redact, so run the
/// redaction tests with the new files first (README.md).
const released =
  Pin(
    Model(
      repository: "nekomimi-llc/egemma-pii-secrets",
      revision: "98eba7d519b1e639d6fb4ebbe83355d6f01a6502",
      files: [
        File(
          path: tagger_path,
          bytes: 273_273_947,
          sha256: "70847f92e0a17c5d21f835f45805fb5ba08334e37890a3ad062f36c30c9bd2eb",
        ),
        File(
          path: tokenizer_path,
          bytes: 32_170_510,
          sha256: "4d777ef5bdc1aa36227abdfb77c3e49e7b9c892d16e1b6bda41c393504828be4",
        ),
      ],
    ),
    local_models.hugging_face,
  )

/// A model and where to download it from.
type Pin {
  Pin(model: local_models.Model, origin: String)
}

/// The released pin, or the one in the JSON file `ALBEDO_EXPORT_MODEL` names,
/// which lets a test or a new model run before a release pins it.
fn pin() -> Pin {
  {
    use path <- result.try(
      albedo_env.lookup("ALBEDO_EXPORT_MODEL") |> option.to_result(Nil),
    )
    use bytes <- result.try(albedo_file.read(path))
    json.parse_bits(bytes, pin_decoder()) |> result.replace_error(Nil)
  }
  |> result.unwrap(released)
}

fn pin_decoder() -> decode.Decoder(Pin) {
  use repository <- decode.field("repository", decode.string)
  use revision <- decode.field("revision", decode.string)
  use origin <- decode.field("origin", decode.string)
  use tagger <- decode.field("tagger", file_decoder(tagger_path))
  use tokenizer <- decode.field("tokenizer", file_decoder(tokenizer_path))
  decode.success(Pin(
    Model(repository:, revision:, files: [tagger, tokenizer]),
    origin,
  ))
}

fn file_decoder(path: String) -> decode.Decoder(local_models.File) {
  use bytes <- decode.field("bytes", decode.int)
  use sha256 <- decode.field("sha256", decode.string)
  decode.success(File(path:, bytes:, sha256:))
}

pub fn pinned() -> local_models.Model {
  pin().model
}

pub fn total_bytes(model: local_models.Model) -> Int {
  list.fold(model.files, 0, fn(sum, file) { sum + file.bytes })
}

fn cache_folder() -> settings.Setting(Option(String)) {
  settings.optional_text(
    "huggingFaceCache",
    "Hugging Face cache folder",
    "Where to look for models you already have. Leave empty to use the usual folders.",
  )
}

pub fn section() -> settings.Section(Option(String)) {
  settings.section(
    "export",
    "local models",
    settings.Tools,
    [settings.field(cache_folder())],
    settings.value(cache_folder(), fn(folder) {
      case option.map(folder, string.trim) {
        Some("") | None -> None
        Some(folder) -> Some(folder)
      }
      |> decode.success
    }),
    check_folder,
  )
}

fn check_folder(folder: Option(String)) -> Result(Option(String), String) {
  case folder {
    Some("~/" <> _) | None -> Ok(folder)
    Some(path) ->
      case albedo_file.is_absolute(path) {
        True -> Ok(folder)
        False -> Error("the Hugging Face cache folder must start with / or ~/")
      }
  }
}

/// Where models live under `home`, reading the caches this machine has.
pub fn store(home: String) -> local_models.Store {
  let setting = settings.load_section(section()) |> result.unwrap(None)
  let user = albedo_env.lookup("HOME") |> option.unwrap(home)
  Store(
    folder: albedo_file.join(home, "models"),
    caches: local_models.caches(setting, user, albedo_env.lookup),
    origin: pin().origin,
    connection: network_context.connection_options,
    free: free_bytes,
  )
}

/// The bytes a person may still write to the disk that holds `folder`, as
/// POSIX `df` reports them.
fn free_bytes(folder: String) -> Result(Int, String) {
  let #(status, output) =
    subprocess.execute("df", ["-Pk", folder], None, Some(5000))
  let columns = {
    use row <- result.map(
      string.split(output, "\n") |> list.drop(1) |> list.first,
    )
    string.split(row, " ") |> list.filter(fn(column) { column != "" })
  }
  case status, columns {
    0, Ok([_, _, _, free, ..]) ->
      int.parse(free)
      |> result.map(int.multiply(_, 1024))
      |> result.replace_error("df printed no free space")
    _, _ -> Error("df did not report the disk")
  }
}

/// The files a run of the model needs, verified.
pub type Files {
  Files(tagger: String, tokenizer: String)
}

type Event {
  Reported(local_models.Progress)
  Ended(Result(List(local_models.Found), ledger.Failure))
  Stopped
  Cancel
}

/// Finds or downloads the model, on a process of its own that a cancel
/// kills. What a stopped download fetched is kept for the next one.
pub fn install(
  store: local_models.Store,
  cancel: Subject(Nil),
  report: fn(local_models.Progress) -> Nil,
) -> Result(Files, Stop) {
  let events = process.new_subject()
  let worker =
    network_context.spawn_unlinked(fn() {
      albedo_protect.rescue(fn() {
        fetch(store, fn(progress) { process.send(events, Reported(progress)) })
      })
      |> result.unwrap(Error(ledger.Internal))
      |> Ended
      |> process.send(events, _)
    })
  let monitor = process.monitor(worker)
  let selector =
    process.new_selector()
    |> process.select(events)
    |> process.select_map(cancel, fn(_) { Cancel })
    |> process.select_specific_monitor(monitor, fn(_) { Stopped })
  let outcome = follow(selector, report)
  process.demonitor_process(monitor)
  albedo_process.unlink_and_kill(worker)
  outcome
}

fn follow(
  selector: process.Selector(Event),
  report: fn(local_models.Progress) -> Nil,
) -> Result(Files, Stop) {
  case process.selector_receive_forever(selector) {
    Reported(progress) -> {
      report(progress)
      follow(selector, report)
    }
    Ended(Ok([tagger, tokenizer])) ->
      Ok(Files(tagger: tagger.path, tokenizer: tokenizer.path))
    Ended(Ok(_)) | Stopped -> Error(Failed(ledger.Internal))
    Ended(Error(failure)) -> Error(Failed(failure))
    Cancel -> Error(Cancelled)
  }
}

fn fetch(
  store: local_models.Store,
  report: fn(local_models.Progress) -> Nil,
) -> Result(List(local_models.Found), ledger.Failure) {
  use route <- result.try(
    network.resolve(network.Extension("export"))
    |> result.replace_error(ledger.RouteUnusable),
  )
  use <- network_context.with_route(route)
  local_models.ensure(store, pinned(), report) |> result.map_error(failure)
}

fn failure(failure: local_models.Failure) -> ledger.Failure {
  case failure {
    local_models.Interrupted -> ledger.DownloadStopped
    // Busy or broken for now, so trying again later continues it.
    local_models.Refused(status) if status >= 500 || status == 429 ->
      ledger.DownloadStopped
    local_models.Refused(_) -> ledger.DownloadRefused
    local_models.Mismatched(_) -> ledger.DownloadDamaged
    local_models.DiskFull(needed:, free:) -> ledger.DiskFull(needed:, free:)
    local_models.Unwritable -> ledger.ModelUnwritable
  }
}

/// The program that runs the model: `ALBEDO_MODEL_RUNNER`, else the one
/// albedo ships, else `albedo-model` on PATH.
pub fn runner() -> Result(String, Nil) {
  let shipped =
    priv.directory()
    |> result.map(albedo_file.join(_, "bin/albedo-model"))
  let named = albedo_env.lookup("ALBEDO_MODEL_RUNNER") |> option.to_result(Nil)
  [named, shipped]
  |> list.filter_map(
    result.try(_, fn(path) {
      case albedo_file.is_file(path) {
        True -> Ok(path)
        False -> Error(Nil)
      }
    }),
  )
  |> list.first
  |> result.lazy_or(fn() { subprocess.on_path("albedo-model") })
}
