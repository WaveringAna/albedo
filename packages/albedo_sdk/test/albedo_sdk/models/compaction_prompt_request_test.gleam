import albedo_property
import albedo_sdk/compaction
import albedo_sdk/compaction_prompt
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck

pub fn prompt_policy_respects_the_request_purpose_test() -> Nil {
  let text = qcheck.string_from(qcheck.printable_ascii_codepoint())
  use #(task, guidance) <- albedo_property.run(
    100,
    qcheck.map2(text, text, fn(a, b) { #(a, b) }),
  )
  let custom = "Persona guidance: " <> guidance
  list.each(
    [
      #(compaction.HistorySummary, True),
      #(compaction.SummaryMerge, True),
      #(compaction.NotesRewrite, False),
      #(compaction.BranchSummary, False),
    ],
    fn(entry) {
      let request =
        compaction.SummaryRequest("model", None, [], 100, task, None, entry.0)
      let default = compaction.summary_prompt(request, None)
      assert default == compaction.SummaryPrompt(task, None)
      let augmented =
        compaction.summary_prompt(
          request,
          Some(compaction_prompt.Policy(compaction_prompt.Augment, custom)),
        )
      let replaced =
        compaction.summary_prompt(
          request,
          Some(compaction_prompt.Policy(compaction_prompt.ReplaceSystem, custom)),
        )
      case entry.1 {
        False -> {
          assert augmented == default
          assert replaced == default
        }
        True -> {
          assert string.starts_with(augmented.system, task)
          assert string.ends_with(augmented.system, custom)
          assert string.code_unit_size(augmented.system)
            > string.code_unit_size(task)
          assert augmented.task == None
          assert replaced == compaction.SummaryPrompt(custom, Some(task))
        }
      }
    },
  )
}
