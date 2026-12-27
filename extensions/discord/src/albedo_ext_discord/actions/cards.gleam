//// Question cards: a set the session asked its owner, shown in the owner's
//// DM as one Components V2 message that steps through the questions. This
//// module is the card's state and wire shapes only. `interactions` applies
//// a click to the stored draft and settles the set.
////
//// Discord's limits shape the card: a message holds 40 components and 4000
//// characters of text, a button label 80 characters, a select option's
//// label and description 100 each, a modal title and a label 45, and a
//// `custom_id` 100. One question shows at a time so the widest set fits.

import albedo_bytes/scalars
import albedo_questions/types.{
  type AnswerEntry, type Question, type QuestionSet, Answered, Dismissed, Open,
  Withdrawn,
}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// `IS_COMPONENTS_V2`: the message is built from components alone.
const components_v2 = 32_768

/// `EPHEMERAL`: only the person who clicked sees the reply.
const ephemeral = 64

const accent_open = 0x5B5BD6

const accent_answered = 0x4CC38A

const accent_closed = 0x6B6E7B

const description_cap = 200

const preview_cap = 300

/// What the owner has picked for one question: option indices in the
/// question's order, and their own text.
pub type Pick {
  Pick(selected: List(Int), custom: String)
}

/// The card's unsent state: the question on show and the picks so far.
pub type Draft {
  Draft(index: Int, picks: Dict(String, Pick))
}

pub fn new() -> Draft {
  Draft(0, dict.new())
}

/// One click, select change or modal submit on a card.
pub type Action {
  /// A single-select option's button.
  Choose(question: Int, option: Int)
  /// The multi-select menu's new selection.
  Select(question: Int, options: List(Int))
  /// The button that opens the text modal.
  Write(question: Int)
  /// The text modal, submitted.
  Wrote(question: Int, text: String)
  Go(question: Int)
  Send
  Dismiss
}

/// What a card does next.
pub type Step {
  Redraw(Draft)
  Prompt(Modal)
  Submit(Draft)
  Decline
}

pub type Modal {
  Modal(
    custom_id: String,
    title: String,
    label: String,
    description: String,
    value: String,
    placeholder: String,
  )
}

// --- custom ids ---

/// `q:<set>:<verb>[:<a>[:<b>]]`. Set ids hold no colon.
fn custom_id(set: String, parts: List(String)) -> String {
  string.join(["q", set, ..parts], ":")
}

/// The set and action a component or modal `custom_id` names, with a select
/// menu's `values` and a modal's `text`. An id this module did not write is
/// an error.
pub fn parse(
  custom_id: String,
  values: List(String),
  text: String,
) -> Result(#(String, Action), Nil) {
  case string.split(custom_id, ":") {
    ["q", set, "send"] -> Ok(#(set, Send))
    ["q", set, "dismiss"] -> Ok(#(set, Dismiss))
    ["q", set, "go", index] ->
      int.parse(index) |> result.map(fn(index) { #(set, Go(index)) })
    ["q", set, "write", index] ->
      int.parse(index) |> result.map(fn(index) { #(set, Write(index)) })
    ["q", set, "text", index] ->
      int.parse(index) |> result.map(fn(index) { #(set, Wrote(index, text)) })
    ["q", set, "menu", index] ->
      int.parse(index)
      |> result.map(fn(index) {
        #(set, Select(index, list.filter_map(values, int.parse)))
      })
    ["q", set, "pick", index, option] -> {
      use index <- result.try(int.parse(index))
      use option <- result.map(int.parse(option))
      #(set, Choose(index, option))
    }
    _ -> Error(Nil)
  }
}

// --- state ---

fn question_at(set: QuestionSet, index: Int) -> Result(Question, Nil) {
  use <- bool.guard(when: index < 0, return: Error(Nil))
  list.first(list.drop(set.questions, index))
}

fn pick_of(draft: Draft, question: Question) -> Pick {
  dict.get(draft.picks, question.id) |> result.unwrap(Pick([], ""))
}

fn put(draft: Draft, question: Question, pick: Pick) -> Draft {
  Draft(..draft, picks: dict.insert(draft.picks, question.id, pick))
}

/// Applies `action` to `draft`. An action for a question or option the set
/// does not have changes nothing, so a click on a stale card redraws it.
pub fn apply(set: QuestionSet, draft: Draft, action: Action) -> Step {
  let draft = Draft(..draft, index: clamp(set, draft.index))
  case action {
    Send -> Submit(draft)
    Dismiss -> Decline
    Go(index) -> Redraw(Draft(..draft, index: clamp(set, index)))
    Choose(index, option) -> apply_choose(set, draft, index, option)
    Select(index, options) -> apply_select(set, draft, index, options)
    Write(index) -> apply_write(set, draft, index)
    Wrote(index, text) -> apply_wrote(set, draft, index, text)
  }
}

fn apply_choose(
  set: QuestionSet,
  draft: Draft,
  index: Int,
  option: Int,
) -> Step {
  case question_at(set, index) {
    Error(Nil) -> Redraw(draft)
    Ok(question) ->
      Redraw(put(
        draft,
        question,
        choose_option(question, pick_of(draft, question), option),
      ))
  }
}

fn apply_select(
  set: QuestionSet,
  draft: Draft,
  index: Int,
  options: List(Int),
) -> Step {
  case question_at(set, index) {
    Error(Nil) -> Redraw(draft)
    Ok(question) -> {
      let count = list.length(question.options)
      let selected =
        options
        |> list.filter(fn(item) { item >= 0 && item < count })
        |> list.unique
        |> list.sort(int.compare)
      let selected = case question.multi {
        True -> selected
        False -> list.take(selected, 1)
      }
      Redraw(put(draft, question, Pick(..pick_of(draft, question), selected:)))
    }
  }
}

fn apply_write(set: QuestionSet, draft: Draft, index: Int) -> Step {
  case question_at(set, index) {
    Error(Nil) -> Redraw(draft)
    Ok(question) ->
      Prompt(Modal(
        custom_id: custom_id(set.id, ["text", int.to_string(index)]),
        title: clip(heading(set), 45),
        label: clip(question.label, 45),
        description: clip(question.question, 100),
        value: pick_of(draft, question).custom,
        placeholder: clip(question.placeholder, 100),
      ))
  }
}

fn apply_wrote(
  set: QuestionSet,
  draft: Draft,
  index: Int,
  text: String,
) -> Step {
  case question_at(set, index) {
    Error(Nil) -> Redraw(draft)
    Ok(question) -> {
      let text = scalars.take(string.trim(text), types.max_custom_answer)
      let pick = pick_of(draft, question)
      // A single-select holds one answer: text replaces the option.
      let next = case text, question.multi {
        "", _ -> Pick(..pick, custom: "")
        _, True -> Pick(..pick, custom: text)
        _, False -> Pick([], text)
      }
      Redraw(put(draft, question, next))
    }
  }
}

fn choose_option(question: Question, pick: Pick, option: Int) -> Pick {
  use <- bool.guard(
    when: option < 0 || option >= list.length(question.options),
    return: pick,
  )
  use <- bool.lazy_guard(when: !question.multi, return: fn() {
    use <- bool.guard(
      when: pick.selected == [option] && pick.custom == "",
      return: Pick([], ""),
    )
    Pick([option], "")
  })
  use <- bool.lazy_guard(
    when: list.contains(pick.selected, option),
    return: fn() {
      Pick(
        ..pick,
        selected: list.filter(pick.selected, fn(item) { item != option }),
      )
    },
  )
  Pick(..pick, selected: list.sort([option, ..pick.selected], int.compare))
}

fn clamp(set: QuestionSet, index: Int) -> Int {
  int.clamp(index, 0, int.max(0, list.length(set.questions) - 1))
}

fn answered(question: Question, pick: Pick) -> Bool {
  case question.options {
    [] -> pick.custom != ""
    _ -> pick.selected != [] || pick.custom != ""
  }
}

/// The answers a draft holds, as the ledger takes them. A question without a
/// pick is skipped.
pub fn answers(
  set: QuestionSet,
  draft: Draft,
) -> Result(Dict(String, AnswerEntry), String) {
  list.try_fold(set.questions, dict.new(), fn(found, question) {
    let pick = pick_of(draft, question)
    use entry <- result.map(types.answer_from(
      question,
      pick.selected,
      pick.custom,
    ))
    dict.insert(found, question.id, entry)
  })
}

// --- stored draft ---

pub fn draft_to_json(draft: Draft) -> Json {
  json.object([
    #("index", json.int(draft.index)),
    #(
      "picks",
      json.dict(draft.picks, fn(id) { id }, fn(pick) {
        json.object([
          #("selected", json.array(pick.selected, json.int)),
          #("custom", json.string(pick.custom)),
        ])
      }),
    ),
  ])
}

/// A stored draft. One that does not parse starts over.
pub fn draft_from_json(text: String) -> Draft {
  let pick = {
    use selected <- decode.optional_field(
      "selected",
      [],
      decode.list(decode.int),
    )
    use custom <- decode.optional_field("custom", "", decode.string)
    decode.success(Pick(selected, custom))
  }
  let draft = {
    use index <- decode.optional_field("index", 0, decode.int)
    use picks <- decode.optional_field(
      "picks",
      dict.new(),
      decode.dict(decode.string, pick),
    )
    decode.success(Draft(index, picks))
  }
  json.parse(text, draft) |> result.unwrap(new())
}

// --- wire shapes ---

fn clip(text: String, limit: Int) -> String {
  use <- bool.guard(when: scalars.length(text) <= limit, return: text)
  scalars.take(text, limit - 1) <> "…"
}

fn heading(set: QuestionSet) -> String {
  case set.title, set.questions {
    "", [_] -> "Question"
    "", questions -> int.to_string(list.length(questions)) <> " questions"
    title, _ -> title
  }
}

fn text(content: String) -> Json {
  json.object([#("type", json.int(10)), #("content", json.string(content))])
}

fn separator() -> Json {
  json.object([#("type", json.int(14))])
}

fn button(id: String, label: String, primary: Bool, disabled: Bool) -> Json {
  json.object([
    #("type", json.int(2)),
    #(
      "style",
      json.int(case primary {
        True -> 1
        False -> 2
      }),
    ),
    #("label", json.string(clip(label, 80))),
    #("custom_id", json.string(id)),
    #("disabled", json.bool(disabled)),
  ])
}

fn row(components: List(Json)) -> Json {
  json.object([
    #("type", json.int(1)),
    #("components", json.preprocessed_array(components)),
  ])
}

/// Text with one button beside it.
fn section(content: String, accessory: Json) -> Json {
  json.object([
    #("type", json.int(9)),
    #("components", json.preprocessed_array([text(content)])),
    #("accessory", accessory),
  ])
}

fn container(accent: Int, components: List(Json)) -> Json {
  json.object([
    #("type", json.int(17)),
    #("accent_color", json.int(accent)),
    #("components", json.preprocessed_array(components)),
  ])
}

fn option_text(option: types.OptionItem, recommended: Bool) -> String {
  "**"
  <> option.label
  <> "**"
  <> case recommended {
    True -> " · recommended"
    False -> ""
  }
  <> case option.description {
    "" -> ""
    description -> "\n" <> clip(description, description_cap)
  }
}

fn progress(set: QuestionSet, draft: Draft) -> String {
  list.index_map(set.questions, fn(question, index) {
    let mark = case answered(question, pick_of(draft, question)) {
      True -> "●"
      False -> "○"
    }
    case index == draft.index {
      True -> mark <> " **" <> question.label <> "**"
      False -> mark <> " " <> question.label
    }
  })
  |> string.join("   ")
}

fn body(
  set: QuestionSet,
  draft: Draft,
  index: Int,
  question: Question,
) -> List(Json) {
  let pick = pick_of(draft, question)
  let at = int.to_string(index)
  let write = fn(label: String) {
    button(
      custom_id(set.id, ["write", at]),
      label,
      pick.custom != "" && !question.multi,
      False,
    )
  }
  case question.options, question.multi {
    [], _ -> [
      section(
        case pick.custom {
          "" -> "-# nothing written yet"
          custom -> clip(custom, preview_cap)
        },
        write(case pick.custom {
          "" -> "Write"
          _ -> "Edit"
        }),
      ),
    ]
    options, False ->
      list.index_map(options, fn(option, i) {
        let picked = pick.selected == [i] && pick.custom == ""
        section(
          option_text(option, list.contains(question.recommended, i)),
          button(
            custom_id(set.id, ["pick", at, int.to_string(i)]),
            case picked {
              True -> "Picked"
              False -> "Pick"
            },
            picked,
            False,
          ),
        )
      })
      |> list.append([
        section(
          "**Something else**\n"
            <> case pick.custom {
            "" -> "-# type your own answer"
            custom -> clip(custom, preview_cap)
          },
          write(case pick.custom {
            "" -> "Write"
            _ -> "Edit"
          }),
        ),
      ])
    options, True ->
      multi_select(set.id, at, question.recommended, options, pick, write)
  }
}

fn menu_description(
  description: String,
  recommended: Bool,
) -> List(#(String, Json)) {
  case description, recommended {
    "", False -> []
    "", True -> [#("description", json.string("recommended"))]
    description, False -> [
      #("description", json.string(clip(description, 100))),
    ]
    description, True -> [
      #("description", json.string(clip("recommended · " <> description, 100))),
    ]
  }
}

/// The open card: the message's top-level `components`.
pub fn message(set: QuestionSet, draft: Draft) -> Json {
  let index = clamp(set, draft.index)
  let draft = Draft(..draft, index:)
  let count = list.length(set.questions)
  let head =
    "### "
    <> heading(set)
    <> case count > 1 {
      True -> "\n" <> progress(set, draft)
      False -> ""
    }
    <> case set.blocking {
      True -> "\n-# waiting"
      False -> ""
    }
  let question = case question_at(set, index) {
    Ok(question) -> [
      text("**" <> question.question <> "**"),
      ..body(set, draft, index, question)
    ]
    Error(Nil) -> []
  }
  let step = fn(label: String, to: Int) {
    button(
      custom_id(set.id, ["go", int.to_string(to)]),
      label,
      False,
      to < 0 || to >= count,
    )
  }
  let controls =
    case count > 1 {
      True -> [step("←", index - 1), step("→", index + 1)]
      False -> []
    }
    |> list.append([
      button(custom_id(set.id, ["dismiss"]), "Dismiss", False, False),
      button(custom_id(set.id, ["send"]), "Send", True, False),
    ])
  json.preprocessed_array([
    container(
      accent_open,
      [text(head), separator()]
        |> list.append(question)
        |> list.append([separator(), row(controls)]),
    ),
  ])
}

/// Where a settled set says it was settled, from this DM's side.
fn where(set: QuestionSet, verb: String) -> String {
  case set.settled_via {
    "discord" -> verb <> " here"
    via -> verb <> types.via_phrase(via)
  }
}

/// A settled set's card: what was answered and where, with no controls.
pub fn settled(set: QuestionSet) -> Json {
  let #(accent, status, lines) = case set.status {
    Answered -> {
      let answers = option.unwrap(set.answers, dict.new())
      #(
        case set.settled_via {
          "discord" -> accent_answered
          _ -> accent_closed
        },
        where(set, "answered"),
        list.map(set.questions, fn(question) {
          let value =
            dict.get(answers, question.id)
            |> result.map(types.answer_summary)
            |> result.unwrap(None)
            |> option.unwrap("—")
          "**" <> question.label <> "** " <> clip(value, preview_cap)
        }),
      )
    }
    Dismissed -> #(accent_closed, where(set, "dismissed"), reason_lines(set))
    Withdrawn -> #(accent_closed, "withdrawn", reason_lines(set))
    Open -> #(accent_open, "open", [])
  }
  json.preprocessed_array([
    container(accent, [
      text(string.join(["### " <> heading(set), "-# " <> status, ..lines], "\n")),
    ]),
  ])
}

fn reason_lines(set: QuestionSet) -> List(String) {
  case set.reason {
    "" -> []
    reason -> [clip(reason, preview_cap)]
  }
}

/// The text modal: the `data` of a `MODAL` interaction response.
fn modal(modal: Modal) -> Json {
  let optional = fn(name: String, value: String) -> Option(#(String, Json)) {
    case value {
      "" -> None
      value -> Some(#(name, json.string(value)))
    }
  }
  json.object([
    #("custom_id", json.string(modal.custom_id)),
    #("title", json.string(modal.title)),
    #(
      "components",
      json.preprocessed_array([
        json.object(
          [
            Some(#("type", json.int(18))),
            Some(#("label", json.string(modal.label))),
            optional("description", modal.description),
            Some(#(
              "component",
              json.object(
                [
                  Some(#("type", json.int(4))),
                  Some(#("custom_id", json.string("answer"))),
                  Some(#("style", json.int(2))),
                  Some(#("required", json.bool(False))),
                  Some(#("max_length", json.int(types.max_custom_answer))),
                  optional("value", modal.value),
                  optional("placeholder", modal.placeholder),
                ]
                |> option.values,
              ),
            )),
          ]
          |> option.values,
        ),
      ]),
    ),
  ])
}

/// `UPDATE_MESSAGE`: redraw the card the click came from.
pub fn update(components: Json) -> Json {
  json.object([
    #("type", json.int(7)),
    #(
      "data",
      json.object([
        #("flags", json.int(components_v2)),
        #("components", components),
      ]),
    ),
  ])
}

/// `MODAL`: open the text modal.
pub fn open(shown: Modal) -> Json {
  json.object([#("type", json.int(9)), #("data", modal(shown))])
}

/// A reply only the person who clicked sees.
pub fn refuse(content: String) -> Json {
  json.object([
    #("type", json.int(4)),
    #(
      "data",
      json.object([
        #("content", json.string(content)),
        #("flags", json.int(ephemeral)),
      ]),
    ),
  ])
}

fn menu_option(
  option: types.OptionItem,
  i: Int,
  pick: Pick,
  recommended: Bool,
) -> Json {
  json.object(
    [
      #("label", json.string(clip(option.label, 100))),
      #("value", json.string(int.to_string(i))),
      #("default", json.bool(list.contains(pick.selected, i))),
    ]
    |> list.append(menu_description(option.description, recommended)),
  )
}

fn multi_select(
  set_id: String,
  at: String,
  recommended: List(Int),
  options: List(types.OptionItem),
  pick: Pick,
  write: fn(String) -> Json,
) -> List(Json) {
  [
    row([
      json.object([
        #("type", json.int(3)),
        #("custom_id", json.string(custom_id(set_id, ["menu", at]))),
        #("placeholder", json.string("Pick any that apply")),
        #("min_values", json.int(0)),
        #("max_values", json.int(list.length(options))),
        #(
          "options",
          json.preprocessed_array(
            list.index_map(options, fn(option, i) {
              menu_option(option, i, pick, list.contains(recommended, i))
            }),
          ),
        ),
      ]),
    ]),
    section(
      case pick.custom {
        "" -> "-# missing from the list?"
        custom -> "Also: " <> clip(custom, preview_cap)
      },
      write(case pick.custom {
        "" -> "Add your own"
        _ -> "Edit"
      }),
    ),
  ]
}
