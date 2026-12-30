//// The python tool: the model's one tool, which runs a cell in the session's
//// kernel. Host capabilities are ordinary Python functions in that kernel.
//// Every session composes it, whatever its extension selection; see
//// `kernel/base`.

import albedo/kernel as python
import albedo/kernel/execution/tool as cell_tool
import albedo/kernel/journal
import albedo/kernel/protocol/cell_status
import albedo/telemetry/metric
import albedo/telemetry/metrics
import albedo_model as types
import albedo_sdk/extension
import albedo_sdk/history as conversation
import albedo_sdk/host
import albedo_sdk/python_repair
import gleam/bool
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// How to use the kernel's own bindings, sent with the tool.
pub const instructions =
  "Independent work starts together, not one after another: await parallel(a, b, ...) awaits several awaitables at once and returns their results in order (return_exceptions=True keeps the successes). Await only when the next step needs the result. One cell can carry a whole chain: when you already know each next step, search, fetch, parse and check in the same cell instead of spending a tool call per step; split only where you need to read a result before deciding what to do. cells.read/info/trace and cells.run (saved-source repair) are async; output.read and output.list are synchronous, and awaiting them also works. cells.last_id is the id of the copy the latest cells.run saved, even when that run raised, and await cells.list(limit=20) lists this session's cells newest first with their status and first line, even after their output has rolled out. cells.usage(limit=20) shows kernel memory, the cap, common types and the largest live variables with estimated sizes and last use by cell number. cells.discard_unused(through=N, keep=('data',)) drops live variables last used by cell N or earlier except the names you keep and globals referenced by helpers. Check what you still need first. If saved state is full, cells.cold(limit=10) maps untouched variables to saved bytes, largest first. cells.discard_cold('scratch', 'old_data') drops only the named values still untouched without loading them and returns their sizes. output.read(id, offset=0, limit=4000) reads a page of a cell's or job's retained output (at most 65536 bytes); offset and limit may be positional. Pass the returned string's next_offset as offset for the next page. An unchanged offset means there are no more bytes to read yet. output.list() names every retained channel, which is also how to find earlier cells: cells, background jobs, and 'native' for bytes written to fd 1/2 while no cell was running. show_media(source, *sources) is the default way to return PNG, JPEG, or WebP images and audio or video clips (WAV, MP3, AAC, FLAC, Ogg, MP4, WebM; a clip type the model does not read raises) as bytes or file paths with this cell's result; show_image is the same function. show_media(video, fps=N) asks the model to sample this call's videos at N frames a second, where the model takes a rate; elsewhere, and for a picture or audio, fps raises. At most 4 attach per cell: images 5 MiB together, clips up to 20 MiB each and 40 MiB together. Overflow that fits an empty cell is saved, and the returned Text names each path: use show_media(path) in another cell. A single image over 5 MiB raises; downscale or crop it. display(content, title='', description='') shows text, code, or diffs directly to the user in the transcript (folding long blocks); use display() to show any diffs, text, or files you want the user to see rather than repeating them in your reply, which saves tokens. Only call await end_turn(reason='') when a turn needs no user-facing output (a letter, notice, or event) and nothing in that cell needs a look: it goes idle without returning that cell's output or media to you (the reason is only for you so it can be literally anything you want; no_reply() is an alias). It refuses if the cell has written to stdout or stderr or attached media unless force=True. Begin each python cell with a one-line # comment saying what the cell is for, in your own words, up to about 20 words. The user sees it as the cell's title. For example: `# find which go files label python cells and whether they skip comment lines`"

/// The python tool, with the recovery that reports an interrupted call.
pub fn tool() -> extension.Tool {
  extension.Tool(definition(), invoke, recover)
}

const default_timeout_ms = 300_000

fn definition() -> types.Tool {
  types.Tool(
    cell_tool.name,
    "Execute Python in your persistent session. Provide code (string); timeout_ms (integer, 1–3600000) is optional and defaults to 300000. Cells still running after 60 seconds return status=backgrounded and keep running under their cell id, with the original timeout_ms deadline. The session wakes automatically when they finish, so you can end your turn instead of polling or sleeping. Do other useful work without changing variables the running cell uses, or give the user a short status report and end your turn. await cells.cancel(id) cancels a running cell and suppresses its wake; jobs the cell started keep running, and the cancel names them. Read finished results with output.read(id) and await cells.info(id); reading output, source, status, or trace after completion suppresses its wake. Top-level await works. Variables stay alive. asyncio, base64, collections, datetime, functools, hashlib, itertools, json, math, os, pathlib.Path, re, shutil, sys, textwrap and time are already imported, and `from albedo import cells` reaches any injected helper. A time.sleep of a second or more raises an error so it does not block the whole kernel: do other useful work first. If a wait is necessary, give the user a status report, then use await asyncio.sleep(n). Injected tool names (cells, output, etc.) are reserved in cell globals; choose another variable name. A result is one JSON line, then the printed output as is: status and duration (the cell's wall seconds), value for a final expression, cell_id and repair when a cell fails, and truncated when the output passed the 32 KiB preview: the whole output (up to 16 MiB) is then in the file the result names, under $ALBEDO_HOME/output, kept 14 days, and output.read(cell_id, offset=32768, limit=65536) pages the retained output, including its spill file up to 16 MiB, while the cell is among the 16 most recent; offsets are bytes, and reads crossing discarded output raise. The kernel's memory is capped at 128 MiB: a cell that pushes it past the cap is interrupted and told so, the namespace stays, so del what you no longer need or work in smaller pieces. Failed cells are retained: await cells.read(id) for bounded source, await cells.info(id) for its status (ok, error, interrupted, started, saved) without source, await cells.trace(id) for recorded activity and file changes (traces can omit effects). await output.read_shell(command_id, offset=0, limit=4000) reads retained output from a human's ! shell command in this session without executing anything. It returns {text, next_offset}; follow next_offset until null. Offsets are sanitized UTF-8 bytes; limit is 4–65536, pages never split a codepoint, and capture retains at most 16 MiB. This differs from output.read for kernel cells/jobs.",
    json.object([
      #("type", json.string("object")),
      #("additionalProperties", json.bool(False)),
      #("required", json.array(["code"], json.string)),
      #(
        "properties",
        json.object([
          #("code", json.object([#("type", json.string("string"))])),
          #(
            "timeout_ms",
            json.object([
              #("type", json.string("integer")),
              #("minimum", json.int(1)),
              #("maximum", json.int(3_600_000)),
            ]),
          ),
        ]),
      ),
    ]),
    // Strict schemas list every property as required, which `timeout_ms` is not.
    False,
  )
}

/// The `user_shell_output` route. A model can inspect only its session's
/// user-command capture, never launch one.
pub fn read_shell_output(
  context: host.Context,
  method: String,
  args: decode.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "user_shell_output.read" -> {
      let decoder = {
        use id <- decode.field("id", decode.string)
        use offset <- decode.field("offset", decode.int)
        use limit <- decode.field("limit", decode.int)
        decode.success(#(id, offset, limit))
      }
      use #(id, offset, limit) <- result.try(
        decode.run(args, decoder)
        |> result.replace_error(#(
          "invalid",
          "expected command id, byte offset and limit",
        )),
      )
      use #(text, next) <- result.try(
        context.read_shell_output(id, offset, limit)
        |> result.map_error(fn(reason) { #("shell_output", reason) }),
      )
      Ok(
        json.object([
          #("text", json.string(text)),
          #("next_offset", json.nullable(next, json.int)),
        ]),
      )
    }
    _ -> Error(#("invalid", "unknown user shell output operation"))
  }
}

/// An unusable `timeout_ms` still saves the code, so the model reruns it with
/// `cells.run(id)` instead of resending the source.
///
/// Storage failure is `Fatal` rather than a refusal: a cell whose source or
/// outcome went unrecorded must not be offered back to the model to retry.
fn invoke(
  context: extension.Context,
  arguments: String,
) -> Result(extension.Output, extension.Failure) {
  case json.parse(arguments, cell_arguments()) {
    Ok(#(code, timeout)) -> {
      use id <- result.try(
        journal.name_call(
          context.storage,
          context.session,
          context.call_id,
          code,
        )
        |> result.map_error(fn(reason) {
          // name_call only rejects oversized source; it does not save it.
          metrics.count(metric.CellInvalid)
          extension.Fatal(reason)
        }),
      )
      let rerun_note =
        "; the code is saved, rerun it with await cells.run('" <> id <> "')"
      let ran = case timeout {
        Ok(timeout_ms) ->
          python.execute_saved(
            context.kernel,
            id,
            context.turn,
            code,
            timeout_ms,
            context.images,
            context.clip_room,
            case conversation.acp_marker(context.storage, context.session) {
              Ok(Some(_)) -> True
              _ -> False
            },
            python.ModelCell,
          )
          |> result.map_error(annotate_invalid_cell(code, rerun_note, _))
        Error(bad) ->
          Error(python.Invalid(
            "timeout_ms "
            <> bad
            <> " must be an integer from 1 to 3600000"
            <> rerun_note,
          ))
      }
      let report = result.map(ran, fn(ran) { ran.0 })
      let outcome = result.map(report, fn(reply) { reply.outcome })
      count_reply(outcome)
      let failed = case ran {
        Ok(#(_, Some(failed))) -> failed
        _ -> id
      }
      let traces =
        list.filter_map(python.events(context.kernel), fn(event) {
          let decoder = {
            use kind <- decode.field("type", decode.string)
            use id <- decode.field("id", decode.string)
            use trace <- decode.field("trace", decode.dynamic)
            decode.success(#(kind, id, trace))
          }
          case json.parse(event, decoder) {
            Ok(#("trace", id, trace)) -> Ok(#(id, trace))
            _ -> Error(Nil)
          }
        })
      use _ <- result.try(
        journal.settle(
          context.storage,
          id,
          report,
          traces,
          Some(#(context.session, code)),
        )
        |> result.map_error(extension.Fatal),
      )
      Ok(outcome_output(context, id, outcome, failed))
    }
    Error(_) -> {
      metrics.count(metric.CellInvalid)
      Ok(extension.Output(
        "{\"error\":\"expected code (string) and optional timeout_ms (integer)\"}",
        [],
        True,
      ))
    }
  }
}

/// Count once before settlement. Neither recovery nor a background cell's
/// eventual completion is a second invocation.
fn count_reply(outcome: Result(python.Outcome, python.Error)) -> Nil {
  metrics.count(case outcome {
    Ok(python.Outcome(status: cell_status.Succeeded, ..)) ->
      metric.CellSucceeded
    Ok(python.Outcome(status: cell_status.Backgrounded, ..)) ->
      metric.CellBackgrounded
    Ok(python.Outcome(status: cell_status.Failed, ..)) -> metric.CellFailed
    Ok(python.Outcome(status: cell_status.Interrupted, ..)) ->
      metric.CellInterrupted
    Error(python.Invalid(_)) -> metric.CellInvalid
    Error(python.Busy) -> metric.CellBusy
    Error(python.Lost) -> metric.CellLost
    Error(python.Detached) -> metric.CellDetached
    Error(python.Unavailable(_)) -> metric.CellUnavailable
  })
}

fn cell_arguments() -> decode.Decoder(#(String, Result(Int, String))) {
  let bad_timeout =
    decode.one_of(
      decode.map(decode.string, fn(s) { json.to_string(json.string(s)) }),
      [
        decode.map(decode.float, float.to_string),
        decode.map(decode.bool, fn(b) { string.lowercase(bool.to_string(b)) }),
        decode.map(decode.dynamic, string.inspect),
      ],
    )
  use code <- decode.field("code", decode.string)
  use timeout <- decode.optional_field(
    "timeout_ms",
    Ok(default_timeout_ms),
    decode.one_of(decode.map(decode.int, Ok), [
      decode.map(bad_timeout, Error),
    ]),
  )
  decode.success(#(code, timeout))
}

fn outcome_output(
  context: extension.Context,
  id: String,
  outcome: Result(python.Outcome, python.Error),
  failed: String,
) -> extension.Output {
  let limits = context.images
  let outcome =
    result.map(outcome, fn(outcome) {
      let #(images, refusals) =
        list.fold_right(outcome.images, #([], []), fn(kept, image) {
          case types.media_refusal(limits, image) {
            Some(reason) -> #(kept.0, [reason, ..kept.1])
            None -> #([image, ..kept.0], kept.1)
          }
        })
      let #(images, over) = within_room(images, context.clip_room, limits)
      python.Outcome(
        ..outcome,
        images: images,
        image_errors: list.flatten([outcome.image_errors, refusals, over]),
      )
    })
  let images = case outcome {
    Ok(outcome) -> outcome.images
    Error(_) -> []
  }
  let repair = case outcome {
    Ok(python.Outcome(status: cell_status.Failed, ..)) ->
      case journal.get(context.storage, failed) {
        Ok(cell) if cell.session == context.session ->
          case repair_note(cell) {
            Some(note) -> [#("repair", json.string(note))]
            None -> []
          }
        _ -> []
      }
    _ -> []
  }
  let busy = case python.observation(context.kernel) {
    Ok(observed) -> observed.busy
    Error(_) -> False
  }
  extension.Output(
    json.to_string(outcome_json(id, outcome, repair, busy)),
    images,
    case outcome {
      Ok(python.Outcome(status: cell_status.Succeeded, ..)) -> False
      Ok(python.Outcome(status: cell_status.Backgrounded, ..)) -> False
      _ -> True
    },
  )
}

/// room counts base64 bytes, the way image_size does
pub fn within_room(
  images: List(types.Image),
  room: Int,
  limits: types.ImageLimits,
) -> #(List(types.Image), List(String)) {
  let held = limits.clip_budget - room
  let #(_, kept, over) =
    list.fold(images, #(0, [], []), fn(acc, image) {
      let #(adding, kept, over) = acc
      let size = types.image_size(image)
      let #(mime_type, _, _, _) = types.image_meta(image)
      case types.media_kind(image) {
        types.Picture -> #(adding, [image, ..kept], over)
        _ ->
          case
            types.clip_budget_refusal(limits.clip_budget, held, adding + size)
          {
            None -> #(adding + size, [image, ..kept], over)
            Some(reason) -> #(adding, kept, [
              mime_type
                <> " clip not attached: "
                <> reason
                <> "; await commands.shake() lists the session's media and drops what it no longer needs",
              ..over
            ])
          }
      }
    })
  #(list.reverse(kept), list.reverse(over))
}

fn outcome_json(
  id: String,
  outcome: Result(python.Outcome, python.Error),
  repair: List(#(String, json.Json)),
  busy: Bool,
) -> json.Json {
  case outcome {
    Ok(outcome) ->
      json.object([
        #("cell_id", json.string(id)),
        #("status", json.string(cell_status.wire_name(outcome.status))),
        #("duration", json.nullable(outcome.duration, json.float)),
        #("output", json.string(outcome.output)),
        #("value", json.string(outcome.value)),
        #("truncated", json.bool(outcome.truncated)),
        ..list.append(repair, case outcome.image_errors {
          [] -> []
          errors -> [#("image_errors", json.array(errors, json.string))]
        })
      ])
    Error(error) -> failure(id, reason(error, busy))
  }
}

/// How to fix the saved cell an error came from in place, written here from
/// the journal rather than by the kernel, so code the cell imported cannot
/// reword it. A cell under 10 lines, or an unstarted cell with degenerate
/// source, gets none.
fn repair_note(cell: journal.Cell) -> Option(String) {
  let lines = list.length(string.split(string.trim_end(cell.source), "\n"))
  let run = "await cells.run('" <> cell.id <> "', replacements=[(old, new)]"
  case lines >= 10, cell.started {
    False, _ -> None
    True, True ->
      Some(
        int.to_string(lines)
        <> " lines; check the replacement first with "
        <> run
        <> ", check=True). This compiles without saving or running the cell. "
        <> "Inspect cells.trace and relevant external state; traces can omit effects. "
        <> "Use allow_partial=True only if rerunning the whole cell is safe and authorized. "
        <> "Otherwise, put only the remaining safe work in a new cell.",
      )
    True, False ->
      case python_repair.python_source(cell.source) {
        True -> None
        False ->
          Some(
            int.to_string(lines)
            <> " lines; fix it in place with "
            <> run
            <> ")",
          )
      }
  }
}

/// The cell id and why it could not run, as the tool reports a failure.
fn failure(id: String, message: String) -> json.Json {
  json.object([
    #("cell_id", json.string(id)),
    #("error", json.string(message)),
  ])
}

fn reason(error: python.Error, busy: Bool) -> String {
  case error {
    python.Detached if busy ->
      "the python kernel is busy and has not answered since the daemon restarted, so the cell is still waiting for it; its result is saved when the kernel answers, and the user can replace the kernel with /kernel restart. Check await cells.info(id) before rerunning anything"
    python.Busy -> "session is already executing a cell"
    python.Lost ->
      "kernel lost: the python kernel restarted or disconnected, so earlier variables are no longer in memory; check any side effects before re-running code"
    python.Unavailable(message) | python.Invalid(message) -> message
    python.Detached ->
      "the kernel was out of reach past the deadline; the cell may still be running there and its result is saved when the kernel is back. Check await cells.info(id) before rerunning anything"
  }
}

fn annotate_invalid_cell(
  code: String,
  rerun_note: String,
  error: python.Error,
) -> python.Error {
  case error {
    python.Invalid(message) ->
      case string.code_unit_size(code) <= 1_048_576 {
        True -> python.Invalid(message <> rerun_note)
        False -> python.Invalid(message)
      }
    other -> other
  }
}

/// A claimed result, journaled as the kernel's own report would be. That
/// report may land first, which leaves the journal as it is.
fn claimed(
  context: extension.Context,
  id: String,
  report: python.Report,
) -> Result(python.Outcome, python.Error) {
  let _settled = journal.settle(context.storage, id, Ok(report), [], None)
  Ok(report.outcome)
}

fn recover(context: extension.Context) -> option.Option(extension.Output) {
  // The id invoke saved the cell under: begin_call's session <> "/" <> call_id,
  // or qualified with a nonce when an upstream provider reuses call ids.
  let base_id = context.session <> "/" <> context.call_id
  let cell = journal.find_call(context.storage, base_id)
  let id = case cell {
    Ok(cell) -> cell.id
    Error(_) -> base_id
  }
  let outcome = case cell {
    Ok(journal.Cell(outcome: Some(outcome), ..)) -> Some(outcome)
    // A result the kernel has not journaled yet: it may have ended while no
    // daemon listened, with its done frame still on the way.
    Ok(_) ->
      option.map(python.claim(context.kernel, id), claimed(context, id, _))
    Error(_) -> None
  }
  Some(case outcome {
    Some(outcome) -> outcome_output(context, id, outcome, id)
    None ->
      failure(
        id,
        "interrupted; outcome unknown. Check the saved cell and any side effects before re-running.",
      )
      |> json.to_string
      |> extension.text
  })
}
