//// Builds the request a provider is sent: its prompt, the history as the
//// model reads it, and the prefix identity the request is recorded under.

import albedo/history/conversation
import albedo/history/tool_results
import albedo/kernel/result_view as python_view
import albedo/runtime
import albedo/runtime/clip_cost
import albedo/storage/requests
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/context_block
import albedo_sdk/extension
import albedo_sdk/transcript
import gleam/bool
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
  Pinned(prompt: conversation.PinnedPrompt, head: Option(Int))
}

/// The prompt a request carries: the pinned one while a pin holds, else the
/// kernel's current one.
pub fn prompt_for(pin: Pin, kernel: runtime.Prepared) -> Prompt {
  case pin {
    Pinned(prompt, _) -> prompt_of(prompt.instructions, prompt.context)
    Unpinned -> kernel_prompt(kernel)
  }
}

/// The pin a request for `history`, projected from `original`, is sent
/// under. Strategies may rebuild recap text every request, but the count of
/// original inputs they stand in for only grows when compaction runs, so a
/// pin's first request records that count and a later, larger one drops it.
pub fn settled(
  pin: Pin,
  original: List(types.Input),
  history: List(types.Input),
) -> Pin {
  case pin {
    Unpinned -> Unpinned
    Pinned(prompt, baseline) -> {
      let head =
        list.length(original) - compaction.common_suffix(original, history)
      case baseline {
        None -> Pinned(prompt, Some(head))
        Some(previous) if previous == head -> pin
        Some(_) -> Unpinned
      }
    }
  }
}

/// `entries` as a model held to `images` reads them, and the tool output
/// views to reuse for the turn's next request.
pub fn request_entries(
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

fn projected_history(
  entries: List(transcript.Entry),
  original: List(types.Input),
  projected: List(types.Input),
  original_view: List(types.Input),
  images: types.ImageLimits,
  rendered: python_view.Rendered,
) -> #(List(transcript.Entry), List(types.Input)) {
  use <- bool.guard(when: projected == original, return: #(
    entries,
    original_view,
  ))
  let matched = match_entries(entries, projected)
  let #(view, _) = request_entries(matched, images, rendered)
  #(matched, view)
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
    /// The unprojected history as the model reads it.
    original_view: List(types.Input),
    /// The entries the request's history came from, oldest first.
    sent: List(transcript.Entry),
    /// Tool output views for the turn's next request to reuse.
    rendered: python_view.Rendered,
  )
}

/// The request `prompt` and `prepared` make of `entries`, oldest first.
pub fn build(
  model: String,
  effort: Option(types.Effort),
  kernel: runtime.Prepared,
  images: types.ImageLimits,
  prompt: Prompt,
  entries: List(transcript.Entry),
  prepared: compaction.Prepared,
  rendered: python_view.Rendered,
) -> Built {
  let original = list.map(entries, fn(entry) { entry.input })
  let #(original_view, rendered) = request_entries(entries, images, rendered)
  let #(sent, view) =
    projected_history(
      entries,
      original,
      prepared.inputs,
      original_view,
      images,
      rendered,
    )
  let request = rendered_request(model, effort, kernel, images, prompt, view)
  Built(
    request,
    request_prefix(request, original_view, prepared.observation),
    original_view,
    sent,
    rendered,
  )
}

/// The request's prefix identity: its head, and the projection that stands in
/// for the history compaction replaced.
pub fn request_prefix(
  request: types.Request,
  original: List(types.Input),
  observation: Option(compaction.Observation),
) -> requests.Prefix {
  requests.prefix(
    option.unwrap(request.instructions, ""),
    request.tools,
    request.input,
    original,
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

/// Re-attach `original`'s timestamps to `kept` inputs produced by compaction,
/// matching the retained suffix verbatim first so duplicate messages map to
/// their kept instance, and scanning forward for any earlier kept items.
pub fn match_entries(
  original: List(transcript.Entry),
  kept: List(types.Input),
) -> List(transcript.Entry) {
  let original_inputs = list.map(original, fn(entry) { entry.input })
  let suffix = compaction.common_suffix(original_inputs, kept)
  let prefix_len = list.length(kept) - suffix
  let orig_prefix_len = list.length(original) - suffix
  let matched_prefix =
    scan_entries(
      list.take(original, orig_prefix_len),
      list.take(kept, prefix_len),
      [],
    )
  list.append(matched_prefix, list.drop(original, orig_prefix_len))
}

fn scan_entries(
  original: List(transcript.Entry),
  kept: List(types.Input),
  acc: List(transcript.Entry),
) -> List(transcript.Entry) {
  case kept {
    [] -> list.reverse(acc)
    [input, ..rest_kept] ->
      case drop_until(original, input) {
        Some(#(matched, rest_orig)) ->
          scan_entries(rest_orig, rest_kept, [matched, ..acc])
        None ->
          scan_entries(original, rest_kept, [
            transcript.Entry(input, None, None, None, None, None, False),
            ..acc
          ])
      }
  }
}

fn drop_until(
  entries: List(transcript.Entry),
  target: types.Input,
) -> Option(#(transcript.Entry, List(transcript.Entry))) {
  case entries {
    [] -> None
    [head, ..tail] ->
      case compaction.same_input(head.input, target) {
        True -> Some(#(head, tail))
        False -> drop_until(tail, target)
      }
  }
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
  let original = list.map(original_entries, fn(entry) { entry.input })
  let project = fn(sizing) {
    runtime.project_view_scoped(
      host,
      kernel,
      model,
      request_source(upstream, model),
      Some(upstream),
      prompt_text(prompt_for(pin, kernel)),
      original,
      sizing,
      history_upper,
    )
  }
  use prepared <- result.try(project(None))
  // The reported input measured the projection that call sent, and nothing
  // else a strategy sizes while projecting (the prompt alone, a candidate
  // fold): those stay estimated, so projecting again sizes them apart.
  use prepared <- result.map(case reported {
    None -> Ok(prepared)
    Some(tokens) -> {
      let estimated =
        compaction.estimated_sizing(
          clip_cost.route(upstream.endpoint, model, upstream.images),
          prompt_text(prompt_for(pin, kernel)),
          runtime.tools(kernel),
        )
      project(Some(
        compaction.Sizing(..estimated, request: fn(inputs) {
          case inputs == prepared.inputs {
            True -> size.total([size.Measured(tokens, size.ReportedUsage)])
            False -> estimated.request(inputs)
          }
        }),
      ))
    }
  })
  let built =
    build(
      model,
      effort,
      kernel,
      upstream.images,
      prompt_for(settled(pin, original, prepared.inputs), kernel),
      original_entries,
      prepared,
      python_view.fresh(),
    )
  #(built.request, built.prefix, prepared.observation)
}
