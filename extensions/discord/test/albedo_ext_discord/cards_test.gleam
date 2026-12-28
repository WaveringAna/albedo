//// Question cards against Discord's limits and the questions ledger's
//// answer rules, for generated sets and click sequences. A card that breaks a
//// limit is refused by Discord whole, so the person sees nothing: the daemon
//// suite's fake cannot tell, and only the widest sets reach the limits.

import albedo_ext_discord/actions/cards.{
  type Action, type Draft, Choose, Decline, Dismiss, Go, Prompt, Redraw, Select,
  Send, Submit, Write, Wrote,
}
import albedo_ext_discord/generated/discord_api/bot as bot_wire
import albedo_property
import albedo_questions/types.{
  type QuestionSet, Open, OptionItem, Question, QuestionSet,
}
import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

/// One component of a card, as far as the limits care.
type Node {
  Node(
    kind: Int,
    content: String,
    custom_id: Option(String),
    label: String,
    children: List(Node),
    options: List(#(String, String, String)),
  )
}

fn node() -> decode.Decoder(Node) {
  use <- decode.recursive
  use kind <- decode.field("type", decode.int)
  use content <- decode.optional_field("content", "", decode.string)
  use custom_id <- decode.optional_field(
    "custom_id",
    None,
    decode.optional(decode.string),
  )
  use label <- decode.optional_field("label", "", decode.string)
  use components <- decode.optional_field("components", [], decode.list(node()))
  use accessory <- decode.optional_field(
    "accessory",
    None,
    decode.optional(node()),
  )
  use options <- decode.optional_field(
    "options",
    [],
    decode.list({
      use label <- decode.field("label", decode.string)
      use value <- decode.field("value", decode.string)
      use description <- decode.optional_field("description", "", decode.string)
      decode.success(#(label, value, description))
    }),
  )
  decode.success(Node(
    kind,
    content,
    custom_id,
    label,
    list.append(components, option.values([accessory])),
    options,
  ))
}

fn flatten(nodes: List(Node)) -> List(Node) {
  list.flat_map(nodes, fn(node) { [node, ..flatten(node.children)] })
}

fn text(longest: Int) -> Generator(String) {
  // Wide runes, so a limit counted in bytes would cut far too early and one
  // not applied at all would overflow.
  qcheck.map2(
    // Mostly at the limit, where a missing clip shows.
    qcheck.from_generators(qcheck.return(longest), [
      qcheck.return(longest),
      qcheck.bounded_int(0, longest),
    ]),
    qcheck.from_generators(qcheck.return("w"), [qcheck.return("界")]),
    fn(length, rune) { string.repeat(rune, length) },
  )
}

fn set() -> Generator(QuestionSet) {
  let option =
    qcheck.map2(text(119), text(400), fn(label, description) {
      OptionItem("o" <> label, description, None)
    })
  let question =
    qcheck.map4(
      text(999),
      qcheck.generic_list(option, qcheck.bounded_int(0, 6)),
      qcheck.bool(),
      qcheck.generic_list(qcheck.bounded_int(0, 5), qcheck.bounded_int(0, 2)),
      fn(body, options, multi, recommended) {
        Question("", "", "q" <> body, options, multi, recommended, "")
      },
    )
  qcheck.map3(
    qcheck.generic_list(question, qcheck.bounded_int(1, 8)),
    text(160),
    qcheck.bool(),
    fn(questions, title, blocking) {
      let assert Ok(questions) = types.validate_questions(questions)
      QuestionSet(
        id: "q_0123456789abcdef",
        session: "s",
        asker_name: "",
        target_session: None,
        target_name: "",
        title:,
        blocking:,
        status: Open,
        questions:,
        answers: None,
        reason: "",
        revision: 1,
        created_at: 0,
        updated_at: 0,
        settled_at: None,
        settled_via: "",
      )
    },
  )
}

fn action() -> Generator(Action) {
  let index = qcheck.bounded_int(-1, 9)
  qcheck.from_generators(qcheck.map2(index, index, Choose), [
    qcheck.map2(
      index,
      qcheck.generic_list(index, qcheck.bounded_int(0, 7)),
      Select,
    ),
    qcheck.map(index, Write),
    qcheck.map2(index, text(4100), Wrote),
    qcheck.map(index, Go),
    qcheck.return(Send),
    qcheck.return(Dismiss),
  ])
}

fn settle(set: QuestionSet, actions: List(Action)) -> Draft {
  list.fold(actions, cards.new(), fn(draft, action) {
    case cards.apply(set, draft, action) {
      Redraw(next) | Submit(next) -> next
      Prompt(_) | Decline -> draft
    }
  })
}

pub fn a_card_stays_inside_discords_limits_and_its_own_ids_test() -> Nil {
  use #(set, actions) <- albedo_property.run(
    300,
    qcheck.tuple2(
      set(),
      qcheck.generic_list(action(), qcheck.bounded_int(0, 12)),
    ),
  )
  let draft = settle(set, actions)
  let assert Ok(top) =
    cards.message(set, draft)
    |> json.array(bot_wire.encode_component)
    |> json.to_string
    |> json.parse(decode.list(node()))
  let nodes = flatten(top)
  assert list.length(nodes) <= 40
  assert list.fold(nodes, 0, fn(sum, node) { sum + string.length(node.content) })
    <= 4000
  let ids =
    list.filter_map(nodes, fn(node) { option.to_result(node.custom_id, Nil) })
  assert list.unique(ids) == ids
  list.each(ids, fn(id) {
    assert string.length(id) <= 100
    let assert Ok(#(named, _)) = cards.parse(id, [], "")
    assert named == set.id
  })
  list.each(nodes, fn(node) {
    assert string.length(node.label) <= 80
    assert list.length(node.options) <= 25
    case node.kind {
      // An action row holds five buttons or one select.
      1 -> {
        assert list.length(node.children) <= 5
      }
      _ -> Nil
    }
    list.each(node.options, fn(option) {
      assert string.length(option.0) <= 100
      assert option.0 != ""
      assert string.length(option.2) <= 100
    })
  })
}

pub fn a_draft_survives_storage_and_always_answers_test() -> Nil {
  use #(set, actions) <- albedo_property.run(
    300,
    qcheck.tuple2(
      set(),
      qcheck.generic_list(action(), qcheck.bounded_int(0, 12)),
    ),
  )
  let draft = settle(set, actions)
  assert cards.draft_from_json(json.to_string(cards.draft_to_json(draft)))
    == draft
  // Whatever was clicked, Send has something the ledger accepts.
  let assert Ok(answers) = cards.answers(set, draft)
  list.each(set.questions, fn(question) {
    let assert Ok(entry) = dict.get(answers, question.id)
    let options = list.length(question.options)
    assert list.all(entry.indices, fn(index) { index >= 0 && index < options })
    assert list.length(entry.selected) == list.length(entry.indices)
    case question.multi {
      True -> Nil
      // One answer: an option or the person's own text, never both.
      False -> {
        assert list.length(entry.selected) <= 1
        assert entry.selected == [] || entry.custom == ""
      }
    }
    assert entry.skipped == { entry.selected == [] && entry.custom == "" }
  })
}

pub fn a_click_changes_only_the_question_it_names_test() -> Nil {
  use #(set, actions, last) <- albedo_property.run(
    300,
    qcheck.tuple3(
      set(),
      qcheck.generic_list(action(), qcheck.bounded_int(0, 8)),
      action(),
    ),
  )
  let before = settle(set, actions)
  let count = list.length(set.questions)
  let touched = case last {
    Choose(index, _) | Select(index, _) | Wrote(index, _) -> Some(index)
    Write(_) | Go(_) | Send | Dismiss -> None
  }
  case cards.apply(set, before, last) {
    Redraw(after) | Submit(after) ->
      list.index_map(set.questions, fn(question, index) {
        case touched == Some(index) {
          True -> Nil
          False -> {
            assert dict.get(after.picks, question.id)
              == dict.get(before.picks, question.id)
          }
        }
      })
      |> list.each(fn(_) { Nil })
    Prompt(_) | Decline -> Nil
  }
  // A question the set does not have changes nothing at all.
  case touched {
    Some(index) if index < 0 || index >= count -> {
      let assert Redraw(after) = cards.apply(set, before, last)
      assert after.picks == before.picks
    }
    _ -> Nil
  }
}

pub fn a_modal_fits_and_carries_the_text_already_written_test() -> Nil {
  use #(set, written, index) <- albedo_property.run(
    200,
    qcheck.tuple3(set(), text(4100), qcheck.bounded_int(0, 7)),
  )
  let count = list.length(set.questions)
  let assert Redraw(draft) =
    cards.apply(set, cards.new(), Wrote(index, written))
  case cards.apply(set, draft, Write(index)) {
    Prompt(modal) -> {
      assert index < count
      assert string.length(modal.title) <= 45
      assert string.length(modal.label) <= 45
      assert string.length(modal.description) <= 100
      assert string.length(modal.value) <= 4000
      assert modal.value == string.slice(string.trim(written), 0, 4000)
      let assert Ok(#(named, Wrote(back, "typed"))) =
        cards.parse(modal.custom_id, [], "typed")
      assert named == set.id
      assert back == index
    }
    _ -> {
      assert index >= count
    }
  }
}

pub fn an_id_this_module_did_not_write_is_refused_test() -> Nil {
  use junk <- albedo_property.run(
    200,
    qcheck.from_generators(qcheck.string(), [
      qcheck.map(qcheck.bounded_int(-3, 3), fn(n) {
        "q:set:go:" <> int.to_string(n) <> ":x"
      }),
      qcheck.map(qcheck.string(), fn(text) { "q:set:pick:" <> text }),
      qcheck.map(qcheck.string(), fn(text) { "x:" <> text }),
    ]),
  )
  // Parsing is total: junk is refused or read, never a crash.
  let _ = cards.parse(junk, [], "")
  let assert Ok(#("set", Go(2))) = cards.parse("q:set:go:2", [], "")
  let assert Ok(#("set", Select(1, [0, 3]))) =
    cards.parse("q:set:menu:1", ["0", "x", "3"], "")
  let assert Error(Nil) = cards.parse("q:set:go:two", [], "")
  Nil
}
