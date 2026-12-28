//// Typed question sets, options, and answers shared by RPC, HTTP, and SQLite.

import albedo_bytes/scalars
import albedo_questions/generated/compat
import albedo_wire
import albedo_wire/questions as wire
import gleam/bool
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const max_questions = 8

const max_options = 6

const max_title = 160

const max_id = 48

const max_label = 24

const max_question_text = 1000

const max_option_label = 120

const max_option_description = 400

const max_placeholder = 200

pub const max_custom_answer = 4000

const max_reason = 500

const max_via = 32

const max_task = 16_000

const max_setting = 200

const max_cwd = 4096

pub type OptionItem {
  /// `start` makes the option a suggestion: choosing it starts that session.
  OptionItem(label: String, description: String, start: Option(Start))
}

/// The session an option starts, fixed when the agent suggested it. The
/// option's label is the session's name.
pub type Start {
  Start(
    task: String,
    model: String,
    effort: Option(String),
    tier: Option(String),
    role: String,
    /// Empty for the suggesting session's own folder.
    cwd: String,
    /// Runs in a new worktree of the repository at `cwd`.
    worktree: Bool,
    state: StartState,
    /// What the person wrote beside the suggestion.
    note: String,
  )
}

pub type StartState {
  Ready
  /// The daemon began starting it at this time, in milliseconds.
  Starting(at: Int)
  Started(session: String)
  Failed(error: String)
  /// The person said no to it. They can still start it while the set is open.
  Declined
}

pub type Question {
  Question(
    id: String,
    label: String,
    question: String,
    options: List(OptionItem),
    multi: Bool,
    recommended: List(Int),
    placeholder: String,
  )
}

pub type AnswerEntry {
  AnswerEntry(
    selected: List(String),
    indices: List(Int),
    custom: String,
    /// Neither an option nor an own answer was given. A note may still say why.
    skipped: Bool,
    /// What the person wrote beside their answer, or instead of one.
    note: String,
  )
}

pub type Status {
  Open
  Answered
  Dismissed
  Withdrawn
}

pub type QuestionSet {
  QuestionSet(
    id: String,
    session: String,
    asker_name: String,
    target_session: Option(String),
    target_name: String,
    title: String,
    blocking: Bool,
    status: Status,
    questions: List(Question),
    answers: Option(Dict(String, AnswerEntry)),
    reason: String,
    revision: Int,
    created_at: Int,
    updated_at: Int,
    settled_at: Option(Int),
    /// Where the person settled it, as the client named itself: "discord",
    /// "terminal", "web". Empty when no client said, and for an agent.
    settled_via: String,
  )
}

fn wire_status(status: Status) -> wire.QuestionSetStatus {
  case status {
    Open -> wire.QuestionSetStatusOpen
    Answered -> wire.QuestionSetStatusAnswered
    Dismissed -> wire.QuestionSetStatusDismissed
    Withdrawn -> wire.QuestionSetStatusWithdrawn
  }
}

pub fn status_name(status: Status) -> String {
  wire.question_set_status_to_string(wire_status(status))
}

pub fn parse_status(value: String) -> Result(Status, String) {
  case wire.question_set_status_from_string(value) {
    Ok(wire.QuestionSetStatusOpen) -> Ok(Open)
    Ok(wire.QuestionSetStatusAnswered) -> Ok(Answered)
    Ok(wire.QuestionSetStatusDismissed) -> Ok(Dismissed)
    Ok(wire.QuestionSetStatusWithdrawn) -> Ok(Withdrawn)
    Error(_) -> Error("invalid question status: " <> value)
  }
}

/// Validates and normalizes an incoming list of questions from Python or HTTP.
pub fn parse_questions(raw: Dynamic) -> Result(List(Question), String) {
  use items <- result.try(
    decode.run(raw, compat.input_questions_decoder())
    |> result.replace_error(
      "questions must be a list of {question, options?, label?, id?, multi?, recommended?, placeholder?}",
    ),
  )
  validate_questions(list.map(items, input_question))
}

fn input_question(value: compat.InputQuestion) -> Question {
  let recommended = case option.flatten(value.recommended) {
    Some(compat.RecommendationValueList(indices)) -> indices
    Some(compat.RecommendationValueInt(index)) -> [index]
    None -> []
  }
  Question(
    id: option.unwrap(value.id, ""),
    label: option.unwrap(value.label, ""),
    question: value.question,
    options: option.unwrap(value.options, []) |> list.map(input_option),
    multi: option.unwrap(value.multi, False),
    recommended:,
    placeholder: option.unwrap(value.placeholder, ""),
  )
}

fn input_option(value: compat.InputOption) -> OptionItem {
  case value {
    compat.InputOptionString(label) ->
      OptionItem(label:, description: "", start: None)
    compat.InputOptionInputOptionObject(item) ->
      OptionItem(
        label: item.label,
        description: option.unwrap(item.description, ""),
        start: None,
      )
  }
}

pub fn validate_title(title: String) -> Result(String, String) {
  let title = string.trim(title)
  case scalars.length(title) > max_title {
    True ->
      Error("title is at most " <> int.to_string(max_title) <> " characters")
    False -> Ok(title)
  }
}

pub fn validate_reason(reason: String) -> Result(String, String) {
  let reason = string.trim(reason)
  case scalars.length(reason) > max_reason {
    True ->
      Error("reason is at most " <> int.to_string(max_reason) <> " characters")
    False -> Ok(reason)
  }
}

/// The client's name for itself, lower case. Empty is allowed.
pub fn validate_via(via: String) -> Result(String, String) {
  let via = string.lowercase(string.trim(via))
  case scalars.length(via) > max_via {
    True -> Error("via is at most " <> int.to_string(max_via) <> " characters")
    False -> Ok(via)
  }
}

/// How a transcript line names where a set was settled: " in Discord".
pub fn via_phrase(via: String) -> String {
  case via {
    "" -> ""
    "discord" -> " in Discord"
    "terminal" -> " in the terminal"
    "web" -> " on the web"
    other -> " via " <> other
  }
}

pub fn validate_questions(
  items: List(Question),
) -> Result(List(Question), String) {
  let count = list.length(items)
  use <- bool.guard(count == 0, Error("at least one question is required"))
  use <- bool.guard(
    count > max_questions,
    Error("at most " <> int.to_string(max_questions) <> " questions per set"),
  )
  use #(normalized, _) <- result.try(
    list.index_fold(items, Ok(#([], [])), fn(acc, item, idx) {
      use #(built, seen_ids) <- result.try(acc)
      use q <- result.try(validate_question(item, idx, seen_ids))
      Ok(#([q, ..built], [q.id, ..seen_ids]))
    }),
  )
  Ok(list.reverse(normalized))
}

fn validate_question(
  item: Question,
  index: Int,
  seen_ids: List(String),
) -> Result(Question, String) {
  let text = string.trim(item.question)
  use <- bool.guard(text == "", Error("question text cannot be empty"))
  use <- bool.guard(
    scalars.length(text) > max_question_text,
    Error(
      "question text is at most "
      <> int.to_string(max_question_text)
      <> " characters",
    ),
  )
  let raw_id = string.trim(item.id)
  let id = case raw_id {
    "" -> "q" <> int.to_string(index + 1)
    other -> other
  }
  use <- bool.guard(
    scalars.length(id) > max_id,
    Error("question id is at most " <> int.to_string(max_id) <> " characters"),
  )
  use <- bool.guard(
    list.contains(seen_ids, id),
    Error("duplicate question id: " <> id),
  )
  let raw_label = string.trim(item.label)
  let label = case raw_label {
    "" -> scalars.take(id, max_label)
    other -> scalars.take(other, max_label)
  }
  let placeholder = string.trim(item.placeholder)
  use <- bool.guard(
    scalars.length(placeholder) > max_placeholder,
    Error(
      "placeholder is at most "
      <> int.to_string(max_placeholder)
      <> " characters",
    ),
  )
  use <- bool.guard(
    list.length(item.options) > max_options,
    Error("at most " <> int.to_string(max_options) <> " options per question"),
  )
  use options <- result.try(list.try_map(item.options, validate_option))
  let opt_count = list.length(options)
  let recommended =
    item.recommended
    |> list.filter(fn(i) { i >= 0 && i < opt_count })
    |> list.unique
  let recommended = case item.multi {
    True -> recommended
    False -> list.take(recommended, 1)
  }
  Ok(Question(
    id:,
    label:,
    question: text,
    options:,
    multi: item.multi,
    recommended:,
    placeholder:,
  ))
}

fn validate_option(item: OptionItem) -> Result(OptionItem, String) {
  let label = string.trim(item.label)
  use <- bool.guard(label == "", Error("option label cannot be empty"))
  use <- bool.guard(
    scalars.length(label) > max_option_label,
    Error(
      "option label is at most "
      <> int.to_string(max_option_label)
      <> " characters",
    ),
  )
  let description = string.trim(item.description)
  use <- bool.guard(
    scalars.length(description) > max_option_description,
    Error(
      "option description is at most "
      <> int.to_string(max_option_description)
      <> " characters",
    ),
  )
  Ok(OptionItem(label:, description:, start: item.start))
}

/// Validates the sessions an agent suggests, and makes the one question that
/// offers them.
pub fn parse_suggestions(raw: Dynamic) -> Result(Question, String) {
  use options <- result.try(
    decode.run(raw, compat.input_suggestions_decoder())
    |> result.map(list.map(_, input_suggestion))
    |> result.replace_error(
      "suggestions must be a list of {name, task, model, description?, effort?, tier?, role?, cwd?, worktree?}",
    ),
  )
  use <- bool.guard(options == [], Error("suggest at least one session"))
  use _ <- result.try(list.try_each(options, validate_start))
  let names =
    list.map(options, fn(item) { string.lowercase(string.trim(item.label)) })
  use <- bool.guard(
    list.length(list.unique(names)) != list.length(names),
    Error("each suggestion needs its own name"),
  )
  use question <- result.map(
    validate_question(
      Question(
        id: "start",
        label: "Start",
        question: "Pick any to start it in a new session.",
        options:,
        multi: True,
        recommended: [],
        placeholder: "",
      ),
      0,
      [],
    ),
  )
  question
}

fn input_suggestion(value: compat.InputSuggestion) -> OptionItem {
  OptionItem(
    label: value.name,
    description: option.unwrap(value.description, ""),
    start: Some(Start(
      task: string.trim(value.task),
      model: string.trim(value.model),
      effort: optional_text(value.effort) |> option.map(string.lowercase),
      tier: optional_text(value.tier),
      role: option.unwrap(value.role, "") |> string.trim,
      cwd: option.unwrap(value.cwd, "") |> string.trim,
      worktree: option.unwrap(value.worktree, False),
      state: Ready,
      note: "",
    )),
  )
}

/// Trimmed text, with an empty string or null as `None`.
fn optional_text(value: Option(Option(String))) -> Option(String) {
  case option.map(option.flatten(value), string.trim) {
    Some("") -> None
    other -> other
  }
}

fn validate_start(item: OptionItem) -> Result(Nil, String) {
  case item.start {
    None -> Ok(Nil)
    Some(start) -> {
      use <- bool.guard(
        start.task == "",
        Error("a suggestion's task cannot be empty"),
      )
      use <- bool.guard(
        start.model == "",
        Error("a suggestion names its model"),
      )
      use _ <- result.try(at_most("task", start.task, max_task))
      use _ <- result.try(at_most("model", start.model, max_setting))
      use _ <- result.try(at_most(
        "effort",
        option.unwrap(start.effort, ""),
        max_setting,
      ))
      use _ <- result.try(at_most(
        "tier",
        option.unwrap(start.tier, ""),
        max_setting,
      ))
      use _ <- result.try(at_most("role", start.role, max_setting))
      at_most("cwd", start.cwd, max_cwd)
    }
  }
}

fn at_most(name: String, text: String, limit: Int) -> Result(Nil, String) {
  use <- bool.guard(when: scalars.length(text) <= limit, return: Ok(Nil))
  Error(
    "a suggestion's "
    <> name
    <> " is at most "
    <> int.to_string(limit)
    <> " characters",
  )
}

/// Whether the set offers sessions to start rather than questions to answer.
pub fn suggests(set: QuestionSet) -> Bool {
  list.any(set.questions, fn(question) {
    list.any(question.options, fn(item) { option.is_some(item.start) })
  })
}

/// The suggestion at `index`, counted from zero.
pub fn suggestion(
  set: QuestionSet,
  index: Int,
) -> Result(#(OptionItem, Start), Nil) {
  use <- bool.guard(index < 0, Error(Nil))
  let options = list.flat_map(set.questions, fn(question) { question.options })
  case list.drop(options, index) {
    [OptionItem(start: Some(start), ..) as item, ..] -> Ok(#(item, start))
    _ -> Error(Nil)
  }
}

/// The set's questions with the suggestion at `index` changed by `change`.
pub fn with_start(
  set: QuestionSet,
  index: Int,
  change: fn(Start) -> Start,
) -> List(Question) {
  use question <- list.map(set.questions)
  Question(
    ..question,
    options: list.index_map(question.options, fn(item, at) {
      case at == index, item.start {
        True, Some(start) -> OptionItem(..item, start: Some(change(start)))
        _, _ -> item
      }
    }),
  )
}

/// Whether the person started or declined every suggestion in these questions.
pub fn all_decided(questions: List(Question)) -> Bool {
  use question <- list.all(questions)
  use item <- list.all(question.options)
  case item.start {
    Some(Start(state: Started(_), ..)) | Some(Start(state: Declined, ..)) ->
      True
    _ -> False
  }
}

/// The answer a decided set of suggestions records: the sessions started.
pub fn started_answers(questions: List(Question)) -> Dict(String, AnswerEntry) {
  use answers, question <- list.fold(questions, dict.new())
  let started =
    list.index_map(question.options, fn(item, index) { #(index, item) })
    |> list.filter_map(fn(pair) {
      case { pair.1 }.start {
        Some(Start(state: Started(_), ..)) -> Ok(#(pair.0, { pair.1 }.label))
        _ -> Error(Nil)
      }
    })
  dict.insert(
    answers,
    question.id,
    AnswerEntry(
      selected: list.map(started, fn(pair) { pair.1 }),
      indices: list.map(started, fn(pair) { pair.0 }),
      custom: "",
      skipped: started == [],
      note: "",
    ),
  )
}

/// Parses and normalizes answers for a question set. Missing questions are
/// recorded as blank (`skipped: True`), never rejected.
pub fn normalize_answers(
  questions: List(Question),
  raw: Dynamic,
) -> Result(Dict(String, AnswerEntry), String) {
  use fields <- result.try(
    decode.run(raw, compat.input_answers_decoder())
    |> result.replace_error(invalid_answers),
  )
  normalize_answer_fields(questions, fields)
}

const invalid_answers = "answers must be a JSON object keyed by question id"

/// HTTP supplies the object keys. Its values still allow every answer shorthand.
pub fn normalize_answer_fields(
  questions: List(Question),
  raw_map: Dict(String, Dynamic),
) -> Result(Dict(String, AnswerEntry), String) {
  let valid_ids = list.map(questions, fn(q) { q.id })
  let unknown =
    dict.keys(raw_map)
    |> list.filter(fn(k) { !list.contains(valid_ids, k) })
  use <- bool.guard(
    unknown != [],
    Error("unknown question id(s): " <> string.join(unknown, ", ")),
  )
  list.try_fold(questions, dict.new(), fn(acc, q) {
    use raw_value <- result.try(case dict.get(raw_map, q.id) {
      Ok(value) ->
        decode.run(value, compat.input_answer_decoder())
        |> result.replace_error(invalid_answers)
      Error(_) -> Ok(None)
    })
    use entry <- result.map(normalize_one(q, raw_value))
    dict.insert(acc, q.id, entry)
  })
}

fn normalize_one(
  q: Question,
  raw: compat.InputAnswer,
) -> Result(AnswerEntry, String) {
  case raw {
    None -> Ok(blank_answer())
    Some(compat.InputAnswerValueString(text)) -> normalize_text_answer(q, text)
    Some(compat.InputAnswerValueInt(index)) -> normalize_index_answer(q, index)
    Some(compat.InputAnswerValueInputSelections(items)) ->
      normalize_list_answer(q, items, "")
    Some(compat.InputAnswerValueInputAnswerObject(answer)) -> {
      let selected = option.unwrap(answer.selected, [])
      let custom = option.flatten(answer.custom) |> option.unwrap("")
      let note = option.flatten(answer.note) |> option.unwrap("")
      use note <- result.try(validate_note(note))
      use entry <- result.map(normalize_object_answer(q, selected, custom))
      AnswerEntry(..entry, note:)
    }
  }
}

pub fn blank_answer() -> AnswerEntry {
  AnswerEntry(selected: [], indices: [], custom: "", skipped: True, note: "")
}

pub fn validate_note(text: String) -> Result(String, String) {
  check_length("a note", text)
}

fn check_custom(text: String) -> Result(String, String) {
  check_length("custom answer", text)
}

fn check_length(name: String, text: String) -> Result(String, String) {
  let trimmed = string.trim(text)
  case scalars.length(trimmed) > max_custom_answer {
    True ->
      Error(
        name
        <> " is at most "
        <> int.to_string(max_custom_answer)
        <> " characters",
      )
    False -> Ok(trimmed)
  }
}

fn find_option_by_label(
  options: List(OptionItem),
  text: String,
) -> Option(#(Int, String)) {
  let needle = string.lowercase(string.trim(text))
  list.index_fold(options, None, fn(found, opt, idx) {
    case found {
      Some(_) -> found
      None ->
        case string.lowercase(opt.label) == needle {
          True -> Some(#(idx, opt.label))
          False -> None
        }
    }
  })
}

fn find_option_by_index(
  options: List(OptionItem),
  index: Int,
) -> Result(#(Int, String), String) {
  case list.drop(options, index) {
    [opt, ..] if index >= 0 -> Ok(#(index, opt.label))
    _ -> Error("option index out of range: " <> int.to_string(index))
  }
}

fn normalize_text_answer(
  q: Question,
  text: String,
) -> Result(AnswerEntry, String) {
  use trimmed <- result.try(check_custom(text))
  case trimmed {
    "" -> Ok(blank_answer())
    _ ->
      case q.options {
        [] ->
          Ok(AnswerEntry(
            selected: [],
            indices: [],
            custom: trimmed,
            skipped: False,
            note: "",
          ))
        options ->
          case find_option_by_label(options, trimmed) {
            Some(#(idx, label)) ->
              Ok(AnswerEntry(
                selected: [label],
                indices: [idx],
                custom: "",
                skipped: False,
                note: "",
              ))
            None ->
              Ok(AnswerEntry(
                selected: [],
                indices: [],
                custom: trimmed,
                skipped: False,
                note: "",
              ))
          }
      }
  }
}

fn normalize_index_answer(
  q: Question,
  idx: Int,
) -> Result(AnswerEntry, String) {
  use #(i, label) <- result.map(find_option_by_index(q.options, idx))
  AnswerEntry(
    selected: [label],
    indices: [i],
    custom: "",
    skipped: False,
    note: "",
  )
}

fn normalize_list_answer(
  q: Question,
  items: List(compat.InputSelection),
  extra_custom: String,
) -> Result(AnswerEntry, String) {
  use custom_init <- result.try(check_custom(extra_custom))
  use #(pairs, custom_parts) <- result.try(
    list.try_fold(items, #([], []), fn(acc, item) {
      accumulate_list_item(q.options, acc, item)
    }),
  )
  let deduped =
    list.reverse(pairs)
    |> list.fold([], fn(acc, pair) {
      case list.any(acc, fn(p: #(Int, String)) { p.0 == pair.0 }) {
        True -> acc
        False -> [pair, ..acc]
      }
    })
    |> list.reverse
  let picked = case q.multi {
    True -> deduped
    False -> list.take(deduped, 1)
  }
  let all_customs =
    list.reverse(custom_parts)
    |> list.append(case custom_init {
      "" -> []
      other -> [other]
    })
    |> list.unique
  use custom <- result.try(check_custom(string.join(all_customs, "; ")))
  // In single-select, custom takes precedence if no predefined option was picked,
  // or if selected is non-empty we keep selected unless selected is empty.
  let #(final_pairs, final_custom) = case q.multi, picked, custom {
    False, [_, ..], _ -> #(picked, "")
    _, _, _ -> #(picked, custom)
  }
  let indices = list.map(final_pairs, fn(p) { p.0 })
  let selected = list.map(final_pairs, fn(p) { p.1 })
  let skipped = selected == [] && final_custom == ""
  Ok(AnswerEntry(selected:, indices:, custom: final_custom, skipped:, note: ""))
}

fn accumulate_list_item(
  options: List(OptionItem),
  acc: #(List(#(Int, String)), List(String)),
  item: compat.InputSelection,
) -> Result(#(List(#(Int, String)), List(String)), String) {
  let #(pairs, customs) = acc
  case item {
    compat.InputSelectionInt(idx) -> {
      use pair <- result.map(find_option_by_index(options, idx))
      #([pair, ..pairs], customs)
    }
    compat.InputSelectionString(text) -> {
      use trimmed <- result.try(check_custom(text))
      use <- bool.guard(when: trimmed == "", return: Ok(acc))
      case find_option_by_label(options, trimmed) {
        Some(pair) -> Ok(#([pair, ..pairs], customs))
        None -> Ok(#(pairs, [trimmed, ..customs]))
      }
    }
  }
}

/// The answer a client's picks make: option indices in the question's
/// order, and the person's own text. A single-select keeps one option, and
/// an option wins over text given with it.
pub fn answer_from(
  q: Question,
  indices: List(Int),
  custom: String,
) -> Result(AnswerEntry, String) {
  normalize_list_answer(q, list.map(indices, compat.InputSelectionInt), custom)
}

fn normalize_object_answer(
  q: Question,
  selected: List(compat.InputSelection),
  custom: String,
) -> Result(AnswerEntry, String) {
  case selected, string.trim(custom) {
    [], "" -> Ok(blank_answer())
    [], _ -> {
      use trimmed <- result.map(check_custom(custom))
      AnswerEntry(
        selected: [],
        indices: [],
        custom: trimmed,
        skipped: trimmed == "",
        note: "",
      )
    }
    _, _ -> normalize_list_answer(q, selected, custom)
  }
}

/// Typed Python/JSON value for a single question's answer:
/// - skipped -> null
/// - multi -> array of strings (selected labels + custom if present)
/// - single / free-text -> string (selected label or custom)
fn answer_value(q: Question, entry: AnswerEntry) -> Dynamic {
  case entry.skipped, q.multi {
    True, _ -> dynamic.nil()
    False, True -> {
      let values = case entry.custom {
        "" -> entry.selected
        other -> list.append(entry.selected, [other])
      }
      dynamic.list(list.map(values, dynamic.string))
    }
    False, False ->
      case entry.selected, entry.custom {
        [first, ..], _ -> dynamic.string(first)
        [], "" -> dynamic.nil()
        [], other -> dynamic.string(other)
      }
  }
}

/// Human-readable single-line rendering of an answer entry (or None if blank).
pub fn answer_summary(entry: AnswerEntry) -> Option(String) {
  use <- bool.guard(when: entry.skipped, return: None)
  let parts = case entry.custom {
    "" -> entry.selected
    other -> list.append(entry.selected, [other])
  }
  case parts {
    [] -> None
    _ -> Some(string.join(parts, ", "))
  }
}

// --- JSON encoding / decoding for persistence and wire ---

pub fn questions_to_json(questions: List(Question)) -> Json {
  json.array(questions, fn(q) { wire.encode_question_item(wire_question(q)) })
}

fn wire_question(q: Question) -> wire.QuestionItem {
  wire.QuestionItem(
    id: q.id,
    label: q.label,
    question: q.question,
    options: list.map(q.options, fn(opt) {
      wire.QuestionOption(
        opt.label,
        opt.description,
        option.map(opt.start, wire_start),
      )
    }),
    multi: q.multi,
    recommended: q.recommended,
    placeholder: q.placeholder,
  )
}

fn wire_start(start: Start) -> wire.SuggestedStart {
  let #(state, at, session, error) = case start.state {
    Ready -> #(wire.SuggestedStartStateReady, None, None, "")
    Starting(at) -> #(wire.SuggestedStartStateStarting, Some(at), None, "")
    Started(session) -> #(
      wire.SuggestedStartStateStarted,
      None,
      Some(session),
      "",
    )
    Failed(error) -> #(wire.SuggestedStartStateFailed, None, None, error)
    Declined -> #(wire.SuggestedStartStateDeclined, None, None, "")
  }
  wire.SuggestedStart(
    task: start.task,
    model: start.model,
    effort: start.effort,
    tier: start.tier,
    role: start.role,
    cwd: start.cwd,
    worktree: start.worktree,
    state:,
    starting_at: at,
    session_id: session,
    error:,
    note: start.note,
  )
}

pub fn decode_stored_questions(raw: String) -> Result(List(Question), String) {
  let invalid = "corrupt stored questions_json"
  use stored <- result.try(
    json.parse(raw, compat.stored_questions_decoder())
    |> result.replace_error(invalid),
  )
  list.try_map(stored, stored_question)
  |> result.replace_error(invalid)
}

fn stored_question(value: compat.StoredQuestion) -> Result(Question, Nil) {
  use options <- result.map(
    option.unwrap(value.options, [])
    |> list.try_map(stored_option),
  )
  Question(
    id: value.id,
    label: value.label,
    question: value.question,
    options:,
    multi: option.unwrap(value.multi, False),
    recommended: option.unwrap(value.recommended, []),
    placeholder: option.unwrap(value.placeholder, ""),
  )
}

fn stored_option(value: compat.StoredOption) -> Result(OptionItem, Nil) {
  use start <- result.map(case value.start {
    None -> Ok(None)
    Some(start) -> result.map(stored_start(start), Some)
  })
  OptionItem(
    label: value.label,
    description: option.unwrap(value.description, ""),
    start:,
  )
}

fn stored_start(value: compat.StoredStart) -> Result(Start, Nil) {
  let state = wire.suggested_start_state_from_string(value.state)
  use state <- result.map(case state, value.starting_at, value.session_id {
    Ok(wire.SuggestedStartStateReady), _, _ -> Ok(Ready)
    Ok(wire.SuggestedStartStateStarting), Some(at), _ -> Ok(Starting(at))
    Ok(wire.SuggestedStartStateStarted), _, Some(session) ->
      Ok(Started(session))
    Ok(wire.SuggestedStartStateFailed), _, _ -> Ok(Failed(value.error))
    Ok(wire.SuggestedStartStateDeclined), _, _ -> Ok(Declined)
    _, _, _ -> Error(Nil)
  })
  Start(
    task: value.task,
    model: value.model,
    effort: value.effort,
    tier: value.tier,
    role: value.role,
    cwd: value.cwd,
    worktree: value.worktree,
    state:,
    note: value.note,
  )
}

fn wire_answers(
  questions: List(Question),
  answers: Dict(String, AnswerEntry),
) -> List(#(String, wire.QuestionAnswerEntry)) {
  use q <- list.map(questions)
  let entry = dict.get(answers, q.id) |> result.unwrap(blank_answer())
  #(
    q.id,
    wire.QuestionAnswerEntry(
      selected: entry.selected,
      indices: entry.indices,
      custom: entry.custom,
      skipped: entry.skipped,
      note: entry.note,
      value: answer_value(q, entry),
    ),
  )
}

pub fn answers_to_json(
  questions: List(Question),
  answers: Dict(String, AnswerEntry),
) -> Json {
  wire_answers(questions, answers)
  |> list.map(fn(pair) { #(pair.0, wire.encode_question_answer_entry(pair.1)) })
  |> json.object
}

pub fn values_to_json(
  questions: List(Question),
  answers: Dict(String, AnswerEntry),
) -> Json {
  wire_answers(questions, answers)
  |> list.map(fn(pair) {
    #(pair.0, albedo_wire.encode_dynamic({ pair.1 }.value))
  })
  |> json.object
}

pub fn decode_stored_answers(
  raw: Option(String),
) -> Result(Option(Dict(String, AnswerEntry)), String) {
  case raw {
    None -> Ok(None)
    Some(text) ->
      json.parse(text, compat.stored_answers_decoder())
      |> result.map(fn(entries) {
        Some(
          dict.map_values(entries, fn(_, entry) {
            AnswerEntry(
              selected: option.unwrap(entry.selected, []),
              indices: option.unwrap(entry.indices, []),
              custom: option.unwrap(entry.custom, ""),
              skipped: option.unwrap(entry.skipped, False),
              note: option.unwrap(entry.note, ""),
            )
          }),
        )
      })
      |> result.replace_error("corrupt stored answers_json")
  }
}

pub fn wire_set(set: QuestionSet) -> wire.QuestionSet {
  let answers =
    option.map(set.answers, fn(entries) {
      wire_answers(set.questions, entries) |> dict.from_list
    })
  wire.QuestionSet(
    id: set.id,
    session_id: set.session,
    asker_name: set.asker_name,
    target_session_id: set.target_session,
    target_name: set.target_name,
    title: set.title,
    blocking: set.blocking,
    status: wire_status(set.status),
    questions: list.map(set.questions, wire_question),
    answers:,
    resolved: option.map(
      answers,
      dict.map_values(_, fn(_, entry) { entry.value }),
    ),
    reason: set.reason,
    revision: set.revision,
    created_at: set.created_at,
    updated_at: set.updated_at,
    settled_at: set.settled_at,
    settled_via: set.settled_via,
  )
}

pub fn set_to_json(set: QuestionSet) -> Json {
  wire.encode_question_set(wire_set(set))
}
