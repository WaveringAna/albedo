//// Builds the request a provider is sent: its prompt, the history as the
//// model reads it, and the prefix identity the request is recorded under.

import albedo/kernel/execution/result_view as python_view
import albedo/records/history/prompt_pins
import albedo/records/history/tool_results
import albedo/records/storage/requests
import albedo/runtime
import albedo/runtime/request/clip_cost
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/context_block
import albedo_sdk/extension
import albedo_sdk/transcript
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// What a request says before the conversation: the system prompt, how many
/// of its leading bytes every session shares, and the turns that open the
/// conversation.
pub type Prompt {
  Prompt(instructions: String, shared: Int, opening: List(types.Input))
}

const notes_prompt =
  "These are the notes you have written for yourself in this workspace's memory."

const text_only =
  "This model reads text only, so no image reaches it: show_image, view_diff and view_code raise, and screenshots come back without the picture. Review changes with `git diff` and read code with files.read instead."

pub fn kernel_prompt(kernel: runtime.Prepared) -> Prompt {
  prompt_of(runtime.instructions(kernel), runtime.context(kernel))
}

/// `instructions`, which every session shares, then the workspace's context
/// blocks. The memory snapshot opens the conversation instead, as the notes
/// the model wrote for itself: it reads them in its own voice, and a memory
/// that changed leaves the system prompt cached.
fn prompt_of(
  instructions: String,
  context: List(context_block.ContextBlock),
) -> Prompt {
  let #(notes, blocks) =
    list.partition(context, fn(block) { block.name == "memory" })
  let opening =
    list.map(notes, fn(block) {
      let context_block.ContextBlock(_, body) = block
      [
        types.User(notes_prompt),
        types.Assistant("<memory.md>\n" <> body <> "\n</memory.md>"),
      ]
    })
    |> list.flatten
  Prompt(
    instructions <> context_text(blocks),
    string.code_unit_size(instructions),
    opening,
  )
}

/// The prompt's text, as compaction counts it against the window.
pub fn prompt_text(prompt: Prompt) -> String {
  prompt.instructions <> input_text(prompt.opening)
}

fn context_text(context: List(context_block.ContextBlock)) -> String {
  context
  |> list.map(context_block.render)
  |> string.join("\n\n")
  |> fn(text) {
    case text {
      "" -> ""
      _ -> "\n\n" <> text
    }
  }
}

/// The turn that closes a summarizer request: everything before it is the
/// history being folded.
fn input_text(context: List(types.Input)) -> String {
  context
  |> list.filter_map(fn(input) {
    case input {
      types.User(text) | types.Assistant(text) -> Ok(text)
      _ -> Error(Nil)
    }
  })
  |> string.join("\n\n")
  |> fn(text) {
    case text {
      "" -> ""
      _ -> "\n\n" <> text
    }
  }
}

/// `instructions` and `history` as a model held to `images` reads them. A
/// model that takes no images is told so up front, and each image becomes a
/// note in its message. Only the request changes; the transcript keeps the
/// images for a model that reads them.
fn readable(
  images: types.ImageLimits,
  instructions: String,
  history: List(types.Input),
) -> #(String, List(types.Input)) {
  let history = list.map(history, types.readable_input(images, _))
  case images.max_images {
    Some(0) -> #(instructions <> "\n\n" <> text_only, history)
    _ -> #(instructions, history)
  }
}

/// A live session keeps the system prompt it was cached with after its
/// capabilities change; the change reaches the model as a transcript update
/// instead. `head` is how many original inputs compaction had replaced when
/// the pin was first used, so a new compaction, which invalidates the cache
/// anyway, can drop the pin.
pub type Pin {
  Unpinned
  Pinned(prompt: prompt_pins.PinnedPrompt, head: Option(Int))
}

/// The prompt a request carries: the pinned one while a pin holds, else the
/// kernel's current one.
pub fn prompt_for(pin: Pin, kernel: runtime.Prepared) -> Prompt {
  case pin {
    Pinned(prompt, _) -> prompt_of(prompt.instructions, prompt.context)
    Unpinned -> kernel_prompt(kernel)
  }
}

/// How a projection stands to the whole history behind it: how many inputs
/// that holds, and how many of them the projection replaced.
pub type Extent {
  Extent(original: Int, replaced: Int)
}

/// The extent of `projected` over `history`, which starts after the `omitted`
/// inputs a turn's window only counts.
pub fn extent(
  history: List(compaction.Row),
  projected: List(compaction.Row),
  omitted: Int,
) -> Extent {
  Extent(
    omitted + list.length(history),
    omitted + compaction.replaced(history, projected),
  )
}

/// The pin a request of `extent` is sent under. Strategies may rebuild recap
/// text every request, but the count of original inputs they stand in for only
/// grows when compaction runs, so a pin's first request records that count and
/// a later, larger one drops it.
pub fn settled(pin: Pin, extent: Extent) -> Pin {
  case pin {
    Unpinned -> Unpinned
    Pinned(prompt, None) -> Pinned(prompt, Some(extent.replaced))
    Pinned(_, Some(previous)) if previous == extent.replaced -> pin
    Pinned(_, Some(_)) -> Unpinned
  }
}

/// `entries` as a model held to `images` reads them, and the tool output
/// views to reuse for the turn's next request.
fn request_entries(
  entries: List(transcript.Entry),
  images: types.ImageLimits,
  rendered: python_view.Rendered,
) -> #(List(types.Input), python_view.Rendered) {
  let #(stamped, rendered) = python_view.request_entries(entries, rendered)
  #(list.map(stamped, types.readable_input(images, _)), rendered)
}

pub fn request_for(
  model: String,
  effort: Option(types.Effort),
  kernel: runtime.Prepared,
  images: types.ImageLimits,
  prompt: Prompt,
  rendered: python_view.Rendered,
  history: List(transcript.Entry),
) -> types.Request {
  let #(inputs, _) = request_entries(history, images, rendered)
  rendered_request(model, effort, kernel, images, prompt, inputs)
}

fn rendered_request(
  model: String,
  effort: Option(types.Effort),
  kernel: runtime.Prepared,
  images: types.ImageLimits,
  prompt: Prompt,
  history: List(types.Input),
) -> types.Request {
  let history = list.append(prompt.opening, history)
  let #(instructions, history) = readable(images, prompt.instructions, history)
  types.Request(
    model,
    Some(instructions),
    tool_results.pair(history),
    runtime.tools(kernel),
    None,
    types.Options(
      ..types.defaults,
      effort: effort,
      shared_instructions: prompt.shared,
    ),
  )
}

/// A request and what building it read.
pub type Built {
  Built(
    request: types.Request,
    prefix: requests.Prefix,
    extent: Extent,
    /// The entries the request's history came from, oldest first.
    sent: List(transcript.Entry),
    /// Tool output views for the turn's next request to reuse.
    rendered: python_view.Rendered,
  )
}

/// The request `prompt` and `prepared` make, whose rows have `extent`.
pub fn build(
  model: String,
  effort: Option(types.Effort),
  kernel: runtime.Prepared,
  images: types.ImageLimits,
  prompt: Prompt,
  extent: Extent,
  prepared: compaction.Prepared,
  rendered: python_view.Rendered,
) -> Built {
  let sent = compaction.row_entries(prepared.rows)
  let #(view, rendered) = request_entries(sent, images, rendered)
  let request = rendered_request(model, effort, kernel, images, prompt, view)
  Built(
    request,
    request_prefix(request, extent, prepared.observation),
    extent,
    sent,
    rendered,
  )
}

/// The request's prefix identity: its head, and the projection that stands in
/// for the history compaction replaced.
pub fn request_prefix(
  request: types.Request,
  extent: Extent,
  observation: Option(compaction.Observation),
) -> requests.Prefix {
  requests.prefix(
    option.unwrap(request.instructions, ""),
    request.tools,
    request.input,
    extent.original,
    extent.replaced,
    option.map(observation, fn(observation) { observation.strategy }),
  )
}

pub fn request_source(upstream: extension.Upstream, model: String) -> String {
  string.join(
    [types.protocol_name(upstream.protocol), upstream.endpoint, model],
    ":",
  )
}

pub fn stamped_entries(
  inputs: List(types.Input),
  timestamp: Option(Int),
) -> List(transcript.Entry) {
  list.map(inputs, transcript.Entry(_, timestamp, None, None, None, None, True))
}

/// The request a turn call sends for `original`, the chronological history,
/// and its prefix identity, built as a turn builds it but projected under the
/// strategy's saved state without ever compacting: building it writes
/// nothing and calls no model. Whether it is the request an earlier call
/// sent is for the caller to judge, by comparing their prefix identities.
pub fn rebuild(
  host: runtime.Runtime,
  kernel: runtime.Prepared,
  model: String,
  effort: Option(types.Effort),
  pin: Pin,
  upstream: extension.Upstream,
  original: List(transcript.Entry),
) -> Result(#(types.Request, requests.Prefix), String) {
  rebuild_observed(
    host,
    kernel,
    model,
    effort,
    pin,
    upstream,
    original,
    None,
    None,
  )
  |> result.map(fn(rebuilt) { #(rebuilt.0, rebuilt.1) })
}

/// `rebuild` with what the strategy observed preparing the request, which an
/// inspector shows beside it. `reported` is the input the provider reported
/// for the request being rebuilt, when the caller knows it: the observation
/// then sizes it by that number instead of an estimate.
pub fn rebuild_observed(
  host: runtime.Runtime,
  kernel: runtime.Prepared,
  model: String,
  effort: Option(types.Effort),
  pin: Pin,
  upstream: extension.Upstream,
  original_entries: List(transcript.Entry),
  reported: Option(Int),
  history_upper: Option(Int),
) -> Result(
  #(types.Request, requests.Prefix, Option(compaction.Observation)),
  String,
) {
  use original_rows <- result.try(row.history(original_entries))
  let project = fn(sizing) {
    runtime.project_view_scoped(
      host,
      kernel,
      model,
      request_source(upstream, model),
      Some(upstream),
      prompt_text(prompt_for(pin, kernel)),
      original_entries,
      sizing,
      history_upper,
    )
  }
  use prepared <- result.try(project(None))
  // The reported input measured the projection that call sent, and nothing
  // else a strategy sizes while projecting (the prompt alone, a candidate
  // fold): those stay estimated, so projecting again sizes them apart.
  use prepared <- result.try(case reported {
    None -> Ok(prepared)
    Some(tokens) -> {
      let estimated =
        compaction.estimated_sizing(
          clip_cost.route(upstream.endpoint, model, upstream.images),
          prompt_text(prompt_for(pin, kernel)),
          runtime.tools(kernel),
        )
      project(Some(
        compaction.Sizing(..estimated, request: fn(rows) {
          case rows == prepared.rows {
            True -> size.total([size.Measured(tokens, size.ReportedUsage)])
            False -> estimated.request(rows)
          }
        }),
      ))
    }
  })
  let extent = extent(original_rows, prepared.rows, 0)
  let built =
    build(
      model,
      effort,
      kernel,
      upstream.images,
      prompt_for(settled(pin, extent), kernel),
      extent,
      prepared,
      python_view.fresh(),
    )
  Ok(#(built.request, built.prefix, prepared.observation))
}
