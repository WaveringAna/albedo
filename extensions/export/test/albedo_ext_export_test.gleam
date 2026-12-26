//// The known-secret pass finds every credential of a home in every form it
//// can take in text. A trace value gives its free text in the order a
//// rebuild takes the replacements back, and a rebuild that would lose data
//// fails.

import albedo_ext_export/secrets
import albedo_ext_export/trace_value.{
  Collision, Fixed, Items, Members, Mismatch, Null, Placed, Text,
}
import albedo_file
import albedo_process
import albedo_protect
import gleam/bit_array
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/uri
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

const key = "sk-live/9f\"Q2+xLr7Tq1mZ0"

pub fn every_form_of_a_known_secret_is_marked_test() -> Nil {
  use known <- with_credentials(
    "{\"openai\":{\"api_key\":" <> quoted(key) <> "}}",
  )
  let bytes = <<key:utf8>>
  let forms = [
    key,
    string.drop_end(string.drop_start(quoted(key), 1), 1),
    bit_array.base64_encode(bytes, True),
    bit_array.base64_encode(bytes, False),
    bit_array.base64_url_encode(bytes, False),
    uri.percent_encode(key),
  ]
  use form <- list.each(forms)
  let text = "use " <> form <> " now"
  assert secrets.survives(known, text)
  let #(marked, _) = secrets.mark(known, secrets.numbering(), text)
  assert marked.text == "use [REDACTED:known_secret#1] now"
  assert marked.keeps
    == [secrets.Keep(start: 4, end: 29, marker: "[REDACTED:known_secret#1]")]
  assert !secrets.survives(known, marked.text)
}

/// A name, a model or a short value is not a credential.
pub fn ordinary_settings_are_not_secrets_test() -> Nil {
  use known <- with_credentials(
    "{\"openai\":{\"model\":\"a-very-long-model-name\",\"token\":\"short\"}}",
  )
  assert !secrets.survives(known, "a-very-long-model-name with short")
}

/// Offsets count Unicode scalars, and one value keeps its number.
pub fn marks_count_scalars_and_number_values_test() -> Nil {
  use known <- with_credentials(
    "{\"a\":{\"token\":\"first-secret\"},\"b\":{\"password\":\"other-secret\"}}",
  )
  let #(marked, _) =
    secrets.mark(
      known,
      secrets.numbering(),
      "é first-secret, other-secret, first-secret",
    )
  let numbers =
    list.map(marked.keeps, fn(keep) {
      let assert Ok(#(_, rest)) = string.split_once(keep.marker, "#")
      rest
    })
  let assert [first, other, again] = numbers
  assert first == again && first != other
  assert list.map(marked.keeps, fn(keep) { keep.start }) == [2, 29, 56]
}

/// A credential file that cannot be read must fail the export rather than
/// turn the pass off.
pub fn a_broken_credential_file_is_an_error_test() -> Nil {
  use home <- scratch
  let assert Ok(Nil) =
    albedo_file.write_private(home <> "/creds.json", <<"{\"a\":":utf8>>)
  assert secrets.load(home) == Error(Nil)
}

pub fn only_whole_objects_and_arrays_are_structured_test() -> Nil {
  assert trace_value.structured("{\"b\":[\"x\",null],\"a\":\"y\"}")
    |> option.map(trace_value.to_json)
    |> option.map(json.to_string)
    == Some("{\"a\":\"y\",\"b\":[\"x\",null]}")
  use text <- list.each(["plain", "\"text\"", "{\"a\":1} and more", "{\"a\":"])
  assert trace_value.structured(text) == None
}

pub fn a_rebuild_puts_each_replacement_where_its_text_was_test() -> Nil {
  let value =
    Members([
      #(Fixed("type"), Fixed("user")),
      #(Fixed("args"), Members([#(Text("a/b"), Items([Text("one"), Null]))])),
    ])
  assert trace_value.texts(value) == ["a/b", "one"]
  assert trace_value.rebuild(value, ["k~", "1"])
    == Ok(
      #(
        Members([
          #(Fixed("type"), Fixed("user")),
          #(Fixed("args"), Members([#(Text("k~"), Items([Text("1"), Null]))])),
        ]),
        [Placed("/args/k~0", True, 0), Placed("/args/k~0/0", False, 1)],
      ),
    )
}

/// Two keys redacted to one marker would silently drop a value.
pub fn a_rebuild_that_would_lose_data_fails_test() -> Nil {
  let value = Members([#(Text("a"), Null), #(Text("b"), Null)])
  assert trace_value.rebuild(value, ["same", "same"]) == Error(Collision)
  assert trace_value.rebuild(value, ["one"]) == Error(Mismatch)
  assert trace_value.rebuild(value, ["one", "two", "three"]) == Error(Mismatch)
}

/// A redacted number becomes text; any other keeps its type.
pub fn a_number_changes_only_when_redacted_test() -> Nil {
  let assert Some(value) = trace_value.structured("{\"n\":4155550132}")
  let rebuilt = fn(number) {
    let assert Ok(#(value, _)) = trace_value.rebuild(value, ["n", number])
    json.to_string(trace_value.to_json(value))
  }
  assert rebuilt("4155550132") == "{\"n\":4155550132}"
  assert rebuilt("[REDACTED:phone#1]") == "{\"n\":\"[REDACTED:phone#1]\"}"
}

pub fn text_over_the_limit_is_left_out_and_named_test() -> Nil {
  let long = string.repeat("x", trace_value.text_limit + 1)
  assert trace_value.bound(
      Members([#(Fixed("a"), Items([Text("kept"), Text(long)]))]),
    )
    == #(Members([#(Fixed("a"), Items([Text("kept"), Null]))]), ["/a/1"])
}

fn quoted(text: String) -> String {
  json.to_string(json.string(text))
}

fn with_credentials(creds: String, run: fn(secrets.Known) -> Nil) -> Nil {
  use home <- scratch
  let assert Ok(Nil) =
    albedo_file.write_private(home <> "/creds.json", <<creds:utf8>>)
  let assert Ok(known) = secrets.load(home)
  run(known)
}

fn scratch(run: fn(String) -> Nil) -> Nil {
  let home =
    "/tmp/albedo-export-test-"
    <> int.to_string(albedo_process.unique_positive_integer())
  let _ = albedo_file.delete_tree(home)
  let assert Ok(Nil) = albedo_file.make_directory(home)
  use <- albedo_protect.finally(fn() { run(home) })
  let _ = albedo_file.delete_tree(home)
  Nil
}
