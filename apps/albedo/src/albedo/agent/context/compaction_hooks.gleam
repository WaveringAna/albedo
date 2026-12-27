//// The session's hooks around a fold: PreCompact's context, at most 4000
//// characters of it, steers the fold's summaries, merges and notes
//// rewrites, and PostCompact hears what the fold left. Neither can stop the
//// fold, so a block or halt is shown to the user and dropped.

import albedo/observation/events as view
import albedo/runtime
import albedo_bytes/scalars
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/hook
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// Where the hooks' notes and progress go.
pub type Session {
  Session(
    prepared: runtime.Prepared,
    publish: fn(view.Event) -> Bool,
    report: fn(compaction.ProgressUpdate) -> Nil,
  )
}

/// `ask` answers a PreCompact hook's question about the fold it starts.
pub fn lifecycle(
  session: Session,
  trigger: hook.CompactionTrigger,
  history_items: Int,
  ask: fn(compaction.Folding, String) -> Result(String, String),
) -> compaction.Lifecycle {
  compaction.Lifecycle(
    before: fn(folding: compaction.Folding) {
      asked(
        session,
        hook.PreCompact(
          folding.strategy,
          trigger,
          history_items,
          tokens(folding.shown),
          fn(running) {
            stage(session, case running {
              hook.Started(name) -> compaction.PreCompactHook(name, False)
              hook.Asking(name) -> compaction.PreCompactHook(name, True)
              hook.Finished -> compaction.Preparing
            })
          },
          ask(folding, _),
        ),
      )
      |> string.join("\n\n")
      |> bounded
      |> string.trim
      |> fn(text) {
        case text {
          "" -> None
          _ -> Some(text)
        }
      }
    },
    after: fn(
      folding: compaction.Folding,
      committed: Option(compaction.Prepared),
    ) {
      let _context =
        asked(
          session,
          hook.PostCompact(
            folding.strategy,
            trigger,
            tokens(folding.shown),
            tokens(committed),
            option.map(committed, fn(value) { value.folds }),
            option.map(committed, fn(value) { list.length(value.rows) }),
            fn(running) {
              case running {
                hook.Started(name) | hook.Asking(name) ->
                  stage(session, compaction.PostCompactHook(name))
                hook.Finished -> Nil
              }
            },
          ),
        )
      Nil
    },
  )
}

fn stage(session: Session, stage: compaction.ProgressStage) -> Nil {
  session.report(compaction.StageStarted(stage, None))
}

fn tokens(prepared: Option(compaction.Prepared)) -> Option(Int) {
  prepared
  |> option.then(fn(value) { value.observation })
  |> option.then(fn(value) { value.size })
  |> option.map(size.total_tokens)
}

/// PreCompact context, cut to the 4000 characters a fold is steered with.
fn bounded(text: String) -> String {
  use <- bool.guard(when: scalars.length(text) <= 4000, return: text)
  scalars.take(text, 4000) <> "\n[remainder omitted]"
}

fn asked(session: Session, event: hook.Event) -> List(String) {
  let verdict = runtime.hook(session.prepared, event).verdict
  let refusal =
    option.or(verdict.halt, verdict.block)
    |> option.map(fn(reason) { "compaction hook cannot block: " <> reason })
  list.append(verdict.notes, option.values([refusal]))
  |> list.each(fn(text) { session.publish(view.note("hook", text)) })
  case refusal {
    Some(_) -> []
    None -> verdict.context
  }
}
