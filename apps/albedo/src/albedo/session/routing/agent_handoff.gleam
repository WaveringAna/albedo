//// What an agent's conversation is handed of its session's history. The
//// session's own compaction strategy prepares it, as it prepares a model's
//// request (`context/preparation`), with the agent in the model's place:
//// the agent writes the summaries, and its own report of what its
//// conversation holds is the request's size. A fold the strategy commits
//// is the session's, so whoever runs its turns next reads it too.

import albedo/agent/acp_client/ask
import albedo/agent/acp_client/keeper.{type Keeper}
import albedo/agent/acp_client/prompt
import albedo/agent/acp_client/wire
import albedo/agent/context/preparation
import albedo/agent/model_loop/loop
import albedo/kernel/commands/python_tool
import albedo/observation/events as view
import albedo/records/storage/sessions/agent_conversations.{Context}
import albedo/runtime
import albedo/runtime/request/clip_cost
import albedo_clock
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/compaction/row
import albedo_sdk/extension
import albedo_sdk/hook
import albedo_sdk/note
import albedo_sdk/transcript
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// What preparing an agent's history takes from the turn or compaction
/// that asks for it.
pub type Handoff {
  Handoff(
    host: runtime.Runtime,
    /// The session's composition: its strategy, hooks and compaction
    /// policy.
    kernel: runtime.Prepared,
    keeper: Keeper,
    /// What the session's agent is opened with; a summary of rows the
    /// agent does not hold is asked in a conversation opened the same way.
    spec: keeper.Spec,
    session: String,
    profile: String,
    model: String,
    /// The upstream of the agent's profile, taking no pictures: it sends
    /// nothing, and names the route the history is projected and sized
    /// for.
    upstream: extension.Upstream,
    /// The instructions the agent runs under.
    instructions: String,
    /// The most bytes of text the agent takes in one prompt, when it has a
    /// limit.
    text_bytes: Option(Int),
    publish: fn(view.Event) -> Bool,
    compacting: fn(compaction.ProgressUpdate) -> Nil,
    /// Records a summary the agent wrote as one provider request: when it
    /// was asked, when it was answered, and the usage the agent reported.
    recorded: fn(Int, Int, types.Usage) -> Option(Int),
  )
}

/// `entries`, oldest first, as the session's strategy projects them. A fold
/// runs first when one is due, and always when `trigger` is not
/// `Automatic`. `opened` is the conversation the session's agent holds.
pub fn prepare(
  from: Handoff,
  opened: keeper.Opened,
  entries: List(transcript.Entry),
  trigger: hook.CompactionTrigger,
) -> Result(compaction.Prepared, String) {
  let upstream = route(from, opened)
  preparation.prepare(
    preparation.Preparation(
      host: from.host,
      kernel: from.kernel,
      model: from.model,
      profile: from.profile,
      upstream:,
      instructions: from.instructions,
      omitted: 0,
      summarize: summarize(from, Some(opened), _),
      // The conversation is asked while it holds the turns: there is no
      // cache to outlive, since the agent keeps what it was sent.
      cached: fn() { !opened.fresh },
      sizing: sizing(from, opened, upstream, entries),
      retry: None,
      publish: from.publish,
      report: from.compacting,
      ask: fn(folding: compaction.Folding, question) {
        use <- bool.guard(
          !folding.summarizes,
          Error("this fold writes no summary to steer"),
        )
        case replayed(Some(opened), "hook", question) {
          Ok(answer) -> Ok(answer.text)
          Error(ask.Stopped) -> Error("cancelled")
          Error(ask.Failed(why)) | Error(ask.Refused(why)) -> Error(why)
        }
      },
    ),
    entries,
    trigger,
  )
}

/// The summary of `inputs`, oldest first, which a rewind removes: the
/// session's agent writes it in a conversation opened for it, which holds
/// only those rows and has no python tool. `wish` is the user's own wish
/// for what it should keep.
pub fn branch(
  from: Handoff,
  inputs: List(types.Input),
  wish: Option(String),
) -> Result(String, String) {
  summarize(
    from,
    None,
    loop.branch_request(from.model, compaction.unsourced(inputs), wish),
  )
  |> result.map(fn(summary) { summary.text })
  |> result.map_error(fn(error) { error.reason })
}

/// The tokens `entries`, oldest first, weigh as the strategy is shown them
/// for the conversation `opened`: what a fold's trigger compares with the
/// window.
pub fn weight(
  from: Handoff,
  opened: keeper.Opened,
  entries: List(transcript.Entry),
) -> Result(Int, String) {
  use rows <- result.try(row.history(entries))
  Ok(
    sizing(from, opened, route(from, opened), entries).request(rows)
    |> size.total_tokens,
  )
}

/// The profile's upstream, with the window the agent reports for its
/// conversation as the model's: an agent's models are in no catalog. The
/// session's own window still comes first (`compaction.effective_window`).
fn route(from: Handoff, opened: keeper.Opened) -> extension.Upstream {
  case opened.context {
    Some(Context(size:, ..)) if size > 0 ->
      extension.Upstream(
        ..from.upstream,
        model_info: Some(
          extension.ModelInfo(
            ..extension.blank_model(from.model, from.profile),
            context_tokens: Some(size),
            source: "the agent's report of its conversation",
          ),
        ),
      )
    _ -> from.upstream
  }
}

/// How big the conversation and its rows are. A request that ends with the
/// session's newest row is the conversation as it stands, which the agent
/// measured itself when it last reported: its figure counts, with an
/// estimate of the rows written since it read the transcript. Any other
/// request, such as the prompt alone, is estimated.
fn sizing(
  from: Handoff,
  opened: keeper.Opened,
  upstream: extension.Upstream,
  entries: List(transcript.Entry),
) -> compaction.Sizing {
  let route = clip_cost.route(upstream.endpoint, from.model, upstream.images)
  let held = {
    use <- bool.guard(opened.fresh, None)
    use Context(used:, ..) <- option.then(opened.context)
    use through <- option.map(opened.through)
    let unread =
      list.filter(entries, fn(entry) {
        case entry.source {
          Some(transcript.SourceRef(seq:, ..)) -> seq > through
          None -> False
        }
      })
    #(used, list.map(unread, fn(entry) { entry.input }))
  }
  let newest = list.last(entries) |> result.map(fn(entry) { entry.input })
  let tools = [python_tool.tool().definition]
  compaction.Sizing(
    request: fn(rows) {
      let inputs = compaction.row_inputs(rows)
      case held, newest == list.last(inputs) {
        Some(#(used, [])), True ->
          size.total([size.Measured(used, size.ReportedUsage)])
        Some(#(used, unread)), True ->
          size.total([
            size.Measured(used, size.ReportedUsage),
            size.estimate(route, unread),
          ])
        _, _ ->
          size.total([
            size.estimate_request(route, from.instructions, tools, inputs),
          ])
      }
    },
    rows: fn(rows) {
      loop.row_sizes(runtime.ledger(from.host), from.session, route, rows)
    },
    notes: [],
  )
}

/// A summary the strategy asks for, asked once more when the agent could
/// not run the prompt: a model's own summarizer call is tried again after
/// a failure that may pass, too.
fn summarize(
  from: Handoff,
  opened: Option(keeper.Opened),
  request: compaction.SummaryRequest,
) -> Result(compaction.Summary, compaction.SummaryError) {
  from.compacting(compaction.CallStarted)
  let answer = case asked(from, opened, request) {
    Error(ask.Refused(_)) -> asked(from, opened, request)
    other -> other
  }
  from.compacting(compaction.CallFinished)
  case answer {
    Error(ask.Stopped) -> Error(compaction.Failed("cancelled"))
    Error(ask.Failed(why)) | Error(ask.Refused(why)) ->
      Error(compaction.Failed("the agent wrote no summary: " <> why))
    Ok(#(ask.Answer(text, stop, _), row)) ->
      compaction.reply_text(
        text,
        case stop {
          wire.EndTurn -> types.Complete
          wire.MaxTokens -> types.LengthLimit
          wire.Refusal -> types.ContentFiltered(None, None)
          wire.MaxTurnRequests -> types.OtherFinish("max_turn_requests")
          wire.Cancelled -> types.OtherFinish("cancelled")
          wire.OtherStop(name) -> types.OtherFinish(name)
        },
        row,
      )
  }
}

/// One summary prompt and the request row it was recorded as. A summary
/// that replays the request is asked as the last prompt of the conversation
/// that holds it; one of rows on their own is asked in a conversation
/// opened for it, without a tool. An answer that is only the agent saying
/// it could not run the prompt is a refusal.
fn asked(
  from: Handoff,
  opened: Option(keeper.Opened),
  request: compaction.SummaryRequest,
) -> Result(#(ask.Answer, Option(Int)), ask.Failure) {
  let compaction.SummaryPrompt(instructions, task) =
    compaction.summary_prompt(request, from.kernel.compaction_policy)
  let asked_ms = albedo_clock.system_ms()
  use answer <- result.try(case request.replay, task {
    Some(_), Some(_) ->
      Error(ask.Failed(
        "a custom compaction system prompt requires a standalone request with source history",
      ))
    Some(_), None ->
      replayed(
        opened,
        case request.purpose {
          compaction.HookQuestion -> "hook"
          _ -> "compaction"
        },
        instructions,
      )
    None, _ -> standalone(from, request, instructions, task)
  })
  let row =
    option.then(answer.usage, fn(used) {
      from.recorded(asked_ms, albedo_clock.system_ms(), wire.reported(used))
    })
  case wire.executor_error(answer.text) {
    Some(failure) -> Error(ask.Refused(failure))
    None -> Ok(#(answer, row))
  }
}

/// Asks `question` at the end of the conversation the agent holds, in a
/// note from `origin`. That conversation is retired once the fold is
/// saved, so what the question leaves in it reaches no later turn.
fn replayed(
  opened: Option(keeper.Opened),
  origin: String,
  question: String,
) -> Result(ask.Answer, ask.Failure) {
  case opened {
    Some(keeper.Opened(fresh: False, agent:, conversation:, ..)) ->
      // A question is a few lines, which any agent takes in one prompt.
      ask.ask(
        agent,
        conversation,
        [wire.Text(note.wrap(origin, question))],
        None,
      )
    _ -> Error(ask.Failed("the agent holds none of this conversation yet"))
  }
}

/// Asks for a summary of rows in a conversation of its own, which holds
/// only what it is told here and has no python tool.
fn standalone(
  from: Handoff,
  request: compaction.SummaryRequest,
  instructions: String,
  task: Option(String),
) -> Result(ask.Answer, ask.Failure) {
  let rows =
    list.filter(request.evicted, fn(item) {
      !compaction.superseded_note(row.input(item))
    })
    |> list.map(row.input)
    |> list.map(compaction.render_summary_input)
  case keeper.scratch(from.keeper, keeper.Spec(..from.spec, system: "")) {
    Error(keeper.Stopped) -> Error(ask.Stopped)
    Error(keeper.Failed(why)) -> Error(ask.Failed(why))
    Ok(keeper.Scratch(agent, conversation) as scratch) -> {
      let answer =
        ask.ask(
          agent,
          conversation,
          [
            wire.Text(prompt.summary(instructions, task, request.previous, rows)),
          ],
          from.text_bytes,
        )
      keeper.dismiss(from.keeper, scratch)
      answer
    }
  }
}
