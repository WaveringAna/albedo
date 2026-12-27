//// The guard around one admitted HTTP request. An admitted request can
//// outlive the worker or store it was handed just before shutdown. Only that
//// call transport failure becomes an unavailable response; every other
//// exception is raised again with its original class and stack.
////
//// gleam_erlang reports a failed call by panicking with text, so this module
//// reads that text once, and is listed in the `albedo_text_decisions` edges.

import albedo_protect.{type Crash}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/list
import gleam/result
import gleam/string

const own_module = "albedo@http@transport@request_guard"

/// `handle()`, or why it could not answer because an actor it called is gone.
pub fn http_request(handle: fn() -> a) -> Result(a, String) {
  case albedo_protect.rescue(handle) {
    Ok(value) -> Ok(value)
    Error(crash) ->
      case closed_call(crash) {
        Ok(message) -> Error(with_callers(message, crash.stack))
        Error(Nil) -> albedo_protect.raise(crash)
      }
  }
}

/// The message of a `process.call` whose callee exited, had no owner or did
/// not reply in time.
fn closed_call(crash: Crash) -> Result(String, Nil) {
  case atom.to_string(crash.class) {
    "error" -> {
      let call = {
        use module <- decode.field(atom.create("module"), decode.string)
        use function <- decode.field(atom.create("function"), decode.string)
        use message <- decode.field(atom.create("message"), decode.string)
        decode.success(#(module, function, message))
      }
      case decode.run(crash.reason, call) {
        Ok(#("gleam/erlang/process", "perform_call", message)) ->
          case
            string.starts_with(message, "callee exited: ")
            || message == "Callee subject had no owner"
            || message == "callee did not send reply before timeout"
          {
            True -> Ok(message)
            False -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

/// The failed call and the albedo functions on the stack that made it, this
/// guard's own frames left out. Albedo's code is its own modules, the SDK's
/// and the extension packages'; the other workspace packages, such as the
/// `albedo_protect` frames that rescue the call, are libraries it calls.
fn with_callers(message: String, stack: Dynamic) -> String {
  let frame = {
    use module <- decode.field(0, atom.decoder())
    use function <- decode.field(1, atom.decoder())
    decode.success(#(atom.to_string(module), atom.to_string(function)))
  }
  let callers =
    decode.run(stack, decode.list(decode.dynamic))
    |> result.unwrap([])
    |> list.filter_map(fn(entry) { decode.run(entry, frame) })
    |> list.filter(fn(frame) { is_albedo(frame.0) && frame.0 != own_module })
    |> list.map(fn(frame) { frame.0 <> ":" <> frame.1 })
  case callers {
    [] -> message
    _ -> message <> " in " <> string.join(callers, " < ")
  }
}

fn is_albedo(module: String) -> Bool {
  string.starts_with(module, "albedo@")
  || module == "albedo_sdk"
  || string.starts_with(module, "albedo_sdk@")
  || string.starts_with(module, "albedo_ext_")
}
