import albedo_questions/types.{type Question, OptionItem, Question}
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleeunit
import gleeunit/should

pub fn main() -> Nil {
  gleeunit.main()
}

fn sample_questions() -> List(Question) {
  let assert Ok(qs) =
    types.validate_questions([
      Question(
        id: "auth",
        label: "Auth",
        question: "Which auth flow?",
        options: [
          OptionItem("Device code", "Works headless", None),
          OptionItem("Local callback", "Browser redirect", None),
        ],
        multi: False,
        recommended: [0, 99],
        placeholder: "",
      ),
      Question(
        id: "scopes",
        label: "Scopes",
        question: "Which scopes?",
        options: [
          OptionItem("Read sessions", "", None),
          OptionItem("Manage webhooks", "", None),
        ],
        multi: True,
        recommended: [0, 1],
        placeholder: "",
      ),
      Question(
        id: "",
        label: "",
        question: "Extra notes?",
        options: [],
        multi: False,
        recommended: [],
        placeholder: "optional",
      ),
    ])
  qs
}

pub fn validate_questions_defaults_and_bounds_test() -> Nil {
  let qs = sample_questions()
  let assert [q1, _q2, q3] = qs
  // Out-of-range recommendation dropped; single-select keeps at most one.
  q1.recommended |> should.equal([0])
  // Auto-generated id and label for omitted fields.
  q3.id |> should.equal("q3")
  q3.label |> should.equal("q3")

  // Empty questions rejected.
  types.validate_questions([]) |> should.be_error

  // Duplicate ids rejected.
  let _ =
    types.validate_questions([
      Question("dup", "A", "First?", [], False, [], ""),
      Question("dup", "B", "Second?", [], False, [], ""),
    ])
    |> should.be_error
  Nil
}

pub fn normalize_answers_supports_labels_indices_custom_and_blank_test() -> Nil {
  let qs = sample_questions()
  let raw_json =
    "{\"auth\": \"device code\", \"scopes\": [0, \"deploy:preview\"]}"
  let assert Ok(raw_dyn) = json.parse(raw_json, decode.dynamic)
  let assert Ok(answers) = types.normalize_answers(qs, raw_dyn)

  let assert Ok(auth) = dict.get(answers, "auth")
  auth.selected |> should.equal(["Device code"])
  auth.indices |> should.equal([0])
  auth.custom |> should.equal("")
  auth.skipped |> should.be_false

  let assert Ok(scopes) = dict.get(answers, "scopes")
  scopes.selected |> should.equal(["Read sessions"])
  scopes.indices |> should.equal([0])
  scopes.custom |> should.equal("deploy:preview")
  scopes.skipped |> should.be_false

  // Omitted question q3 is recorded cleanly as skipped/blank.
  let assert Ok(notes) = dict.get(answers, "q3")
  notes.skipped |> should.be_true
  types.answer_summary(notes) |> should.equal(None)

  // Typed values JSON exposes str, list[str], and null.
  let values_str = json.to_string(types.values_to_json(qs, answers))
  string.contains(values_str, "\"auth\":\"Device code\"") |> should.be_true
  string.contains(
    values_str,
    "\"scopes\":[\"Read sessions\",\"deploy:preview\"]",
  )
  |> should.be_true
  string.contains(values_str, "\"q3\":null") |> should.be_true
}

pub fn normalize_answers_structured_object_and_unknown_id_test() -> Nil {
  let qs = sample_questions()
  let raw_json =
    "{\"auth\": {\"selected\": [], \"custom\": \"PKCE fallback\"}, \"q3\": \"keep it fast\"}"
  let assert Ok(raw_dyn) = json.parse(raw_json, decode.dynamic)
  let assert Ok(answers) = types.normalize_answers(qs, raw_dyn)

  let assert Ok(auth) = dict.get(answers, "auth")
  auth.selected |> should.equal([])
  auth.custom |> should.equal("PKCE fallback")
  auth.skipped |> should.be_false
  types.answer_summary(auth) |> should.equal(Some("PKCE fallback"))

  let assert Ok(notes) = dict.get(answers, "q3")
  notes.custom |> should.equal("keep it fast")
  notes.skipped |> should.be_false

  // Unknown question id is rejected.
  let assert Ok(bad_dyn) = json.parse("{\"nope\": \"x\"}", decode.dynamic)
  let _ = types.normalize_answers(qs, bad_dyn) |> should.be_error
  Nil
}

pub fn parse_questions_accepts_string_options_and_scalar_recommended_test() -> Nil {
  let raw_json =
    "[{\"question\":\"Pick one\",\"options\":[\"Alpha\",\"Beta\"],\"recommended\":1}]"
  let assert Ok(raw_dyn) = json.parse(raw_json, decode.dynamic)
  let assert Ok([q]) = types.parse_questions(raw_dyn)
  q.id |> should.equal("q1")
  q.recommended |> should.equal([1])
  q.options
  |> should.equal([OptionItem("Alpha", "", None), OptionItem("Beta", "", None)])
}

/// A note must reach the agent beside a choice and without one, and must not
/// be taken for the answer.
pub fn a_note_stands_beside_an_answer_or_alone_test() -> Nil {
  let qs = sample_questions()
  let assert Ok(raw) =
    json.parse(
      "{\"auth\": {\"selected\": [\"Device code\"], \"note\": \" not on CI \"},
        \"scopes\": {\"selected\": [], \"custom\": \"\", \"note\": \"ask me later\"}}",
      decode.dynamic,
    )
  let assert Ok(answers) = types.normalize_answers(qs, raw)
  let assert Ok(auth) = dict.get(answers, "auth")
  assert auth.selected == ["Device code"]
  assert auth.note == "not on CI" && !auth.skipped
  let assert Ok(scopes) = dict.get(answers, "scopes")
  assert scopes.note == "ask me later" && scopes.skipped
  assert types.answer_summary(scopes) == None
  let values = json.to_string(types.values_to_json(qs, answers))
  assert string.contains(values, "\"auth\":\"Device code\"")
  assert string.contains(values, "\"scopes\":null")
  let stored = json.to_string(types.answers_to_json(qs, answers))
  assert types.decode_stored_answers(Some(stored)) == Ok(Some(answers))
}

fn suggested(raw: String) -> Result(Question, String) {
  let assert Ok(value) = json.parse(raw, decode.dynamic)
  types.parse_suggestions(value)
}

/// What an agent suggests is what the daemon later runs, so it must survive
/// storage in every state, including the outcome of a start.
pub fn suggestions_survive_storage_in_every_state_test() -> Nil {
  let assert Ok(question) =
    suggested(
      "[{\"name\":\" Fix it \",\"task\":\"brief\",\"model\":\"p/m\",\"effort\":\"High\",\"worktree\":true},
        {\"name\":\"Read it\",\"task\":\"other\",\"model\":\"p/m\",\"tier\":\"\"}]",
    )
  let set =
    types.QuestionSet(
      id: "q",
      session: "s",
      asker_name: "",
      target_session: None,
      target_name: "",
      title: "",
      blocking: False,
      status: types.Open,
      questions: [question],
      answers: None,
      reason: "",
      revision: 1,
      created_at: 0,
      updated_at: 0,
      settled_at: None,
      settled_via: "",
    )
  assert types.suggests(set)
  let assert Ok(#(item, start)) = types.suggestion(set, 0)
  assert item.label == "Fix it"
  assert start.effort == Some("high") && start.worktree
  assert types.suggestion(set, 2) == Error(Nil)
  use state <- list.each([
    types.Ready,
    types.Starting(5),
    types.Started("new"),
    types.Failed("no model"),
    types.Declined,
  ])
  let questions =
    types.with_start(set, 1, fn(start) {
      types.Start(..start, state:, note: "only the tests")
    })
  let stored = json.to_string(types.questions_to_json(questions))
  assert types.decode_stored_questions(stored) == Ok(questions)
  assert !types.all_decided(questions)
}

pub fn suggestions_that_could_not_start_are_refused_test() -> Nil {
  use raw <- list.each([
    "[]",
    "[{\"name\":\"a\",\"task\":\" \",\"model\":\"m\"}]",
    "[{\"name\":\"a\",\"task\":\"t\",\"model\":\"\"}]",
    "[{\"name\":\"a\",\"task\":\"t\",\"model\":\"m\"},{\"name\":\"A\",\"task\":\"t\",\"model\":\"m\"}]",
  ])
  let assert Error(_) = suggested(raw)
  Nil
}
