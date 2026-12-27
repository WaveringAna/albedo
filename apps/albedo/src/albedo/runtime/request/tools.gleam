//// Tool invocation, direct kernel-binding translation, and interrupted call
//// recovery for `runtime`.

import albedo/assembly/composition/composition
import albedo/kernel as python
import albedo/kernel/execution/tool as cell_tool
import albedo/runtime/state as runtime_state
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/store
import gleam/bool
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub fn tools(prepared: runtime_state.Prepared) -> List(types.Tool) {
  composition.definitions(prepared.composition)
}

fn owned_by(
  runtime: runtime_state.Runtime,
  owner: store.Store,
) -> Result(Nil, String) {
  use <- bool.guard(when: owner == runtime.ledger, return: Ok(Nil))
  Error("session belongs to another runtime")
}

fn tool_call(
  runtime: runtime_state.Runtime,
  session: runtime_state.Session,
  turn: Option(String),
  call: types.ToolCall,
  images: types.ImageLimits,
  clip_room: Int,
) -> Result(#(extension.Tool, extension.Context), Nil) {
  composition.tool(session.composition, call.name)
  |> result.map(fn(tool) {
    #(
      tool,
      extension.Context(
        session.id,
        session.kernel,
        call.id,
        turn,
        session.cwd,
        images,
        clip_room,
        extension.unscoped(runtime.ledger),
      ),
    )
  })
}

pub fn invoke(
  runtime: runtime_state.Runtime,
  session: runtime_state.Session,
  turn: String,
  call: types.ToolCall,
  images: types.ImageLimits,
  clip_room: Int,
) -> Result(#(types.Input, Bool), String) {
  use _ <- result.try(owned_by(runtime, session.owner))
  case tool_call(runtime, session, Some(turn), call, images, clip_room) {
    Error(_) -> {
      metrics.count(metric.ToolUnknown)
      Ok(#(
        refusal(
          call,
          "no such tool; every capability is exposed through the python kernel, so call it inside a python cell",
        ),
        True,
      ))
    }
    Ok(#(tool, context)) ->
      case extension.invoke(tool, context, call.arguments) {
        Ok(output) -> {
          metrics.count(case output.failed {
            True -> metric.ToolFailed
            False -> metric.ToolSucceeded
          })
          Ok(#(
            types.ToolOutput(call.id, output.text, output.images),
            output.failed,
          ))
        }
        // A refusal is this call's answer; only `Fatal` ends the turn.
        Error(extension.Refused(message)) -> {
          metrics.count(metric.ToolRefused)
          Ok(#(refusal(call, message), True))
        }
        Error(extension.Fatal(message)) -> Error(message)
      }
  }
}

/// `call` as the python cell it stands for when it names a kernel binding
/// (`files.find`, `web_search`) and no tool: models trained on native tools
/// call the bindings directly. Any other call comes back unchanged.
pub fn as_cell(
  prepared: runtime_state.Prepared,
  call: types.ToolCall,
) -> types.ToolCall {
  let declared = fn(name) {
    composition.definitions(prepared.composition)
    |> list.any(fn(tool) { tool.name == name })
  }
  case !declared(call.name) && declared(cell_tool.name) && binding(call.name) {
    False -> call
    True -> {
      metrics.count(metric.ToolRewritten)
      let code = json.object([#("code", json.string(binding_cell(call)))])
      types.ToolCall(
        ..call,
        name: cell_tool.name,
        arguments: json.to_string(code),
      )
    }
  }
}

/// A dotted Python name of at most three ASCII identifiers.
fn binding(name: String) -> Bool {
  let parts = string.split(name, ".")
  list.length(parts) <= 3 && list.all(parts, identifier)
}

fn identifier(part: String) -> Bool {
  case list.map(string.to_utf_codepoints(part), string.utf_codepoint_to_int) {
    [] -> False
    [first, ..] as codes ->
      { first < 0x30 || first > 0x39 } && list.all(codes, identifier_code)
  }
}

fn identifier_code(code: Int) -> Bool {
  code == 0x5f
  || { code >= 0x30 && code <= 0x39 }
  || { code >= 0x41 && code <= 0x5a }
  || { code >= 0x61 && code <= 0x7a }
}

/// Calls the binding with the call's JSON arguments as keywords and awaits
/// what it returns when that is awaitable. A JSON string is a Python literal.
fn binding_cell(call: types.ToolCall) -> String {
  let arguments = case string.trim(call.arguments) {
    "" -> "{}"
    arguments -> arguments
  }
  "__albedo_value = "
  <> call.name
  <> "(**__import__('json').loads("
  <> json.to_string(json.string(arguments))
  <> "))\n"
  <> "(await __albedo_value) if __import__('inspect').isawaitable(__albedo_value)"
  <> " else __albedo_value"
}

/// One refused call's answer, in the JSON shape tools report errors in.
fn refusal(call: types.ToolCall, message: String) -> types.Input {
  types.ToolOutput(
    call.id,
    json.to_string(json.object([#("error", json.string(message))])),
    [],
  )
}

/// The answers for the calls a crash cut off, in order. The kernel's claims
/// share one deadline, which bounds how long the turn's opening waits.
pub fn recover_all(
  runtime: runtime_state.Runtime,
  session: runtime_state.Session,
  calls: List(types.ToolCall),
  images: types.ImageLimits,
  clip_room: Int,
) -> List(#(types.Input, Bool)) {
  case calls {
    [] -> []
    _ -> {
      python.open_claims(session.kernel)
      list.map(calls, recover(runtime, session, _, images, clip_room))
    }
  }
}

fn recover(
  runtime: runtime_state.Runtime,
  session: runtime_state.Session,
  call: types.ToolCall,
  images: types.ImageLimits,
  clip_room: Int,
) -> #(types.Input, Bool) {
  let saved = case tool_call(runtime, session, None, call, images, clip_room) {
    Ok(#(tool, context)) -> extension.recover(tool, context)
    Error(_) -> None
  }
  case saved {
    Some(output) -> #(
      types.ToolOutput(call.id, output.text, output.images),
      output.failed,
    )
    None -> #(
      types.ToolOutput(
        call.id,
        "execution interrupted; outcome unknown. Inspect effects before any retry.",
        [],
      ),
      True,
    )
  }
}
