//// Which saved profiles score lines and embed text, over servers that answer
//// as Stencil's and an OpenAI-compatible one do. The defects: a failing
//// profile that hides the next one's answer, an embedding pick that quietly
//// becomes another model, a query sent as a document, and a profile that
//// cannot chat offered as one that can.

import albedo/runtime
import albedo/session/child_models
import albedo/settings/settings
import albedo/support/daemon_fixture
import albedo/support/fresh_vm
import albedo/support/scratch
import albedo_env
import albedo_ext_ask
import albedo_ext_ask/attention
import albedo_ext_models
import albedo_ext_openai
import albedo_ext_stencil
import albedo_property
import albedo_sdk/extension
import albedo_sdk/profiles
import albedo_sdk/retrieval
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import mist

type Fixture {
  Fixture(
    host: runtime.Runtime,
    daemon: extension.Daemon,
    home: String,
    /// The path and body of every request the servers were sent.
    sent: Subject(#(String, String)),
  )
}

const lines = ["alpha", "beta"]

/// Its runtime starts can outlast eunit's default limit.
pub fn saved_profiles_score_and_embed_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  fresh_vm.run("'albedo@composition@ask_test':isolated()", [])
}

/// Runs in the VM the test starts, because the profiles are read from
/// `ALBEDO_HOME`.
pub fn isolated() -> Nil {
  an_openai_profile_that_only_embeds_is_picked_and_never_chats()
  attention_falls_to_the_next_profile_in_the_chosen_order()
  one_model_embeds_and_only_once_it_has_answered()
  a_role_is_sent_and_a_server_that_refuses_it_still_embeds()
  a_profile_that_cannot_chat_is_not_offered_as_a_model()
}

fn attention_falls_to_the_next_profile_in_the_chosen_order() -> Nil {
  use fixture <- with_profiles
  let question = retrieval.Question("which?", "a file", lines)
  let score = fn() {
    let assert Ok(finders) = fixture.daemon.finders()
    attention.score(finders.attenders, question)
  }
  // `down` sorts first and refuses, so `up` answers.
  assert score() == Ok(Some([0.25, 1.0]))
  assert paths(fixture) == ["/down/spotlight", "/up/spotlight"]

  let assert #(200, _) =
    call(fixture, http.Post, ["attention", "up"], "{\"change\":\"up\"}")
  assert score() == Ok(Some([0.25, 1.0]))
  assert paths(fixture) == ["/up/spotlight"]

  let toggle = "{\"change\":\"toggle\"}"
  let assert #(200, _) = call(fixture, http.Post, ["attention", "up"], toggle)
  assert score() == Error("down: Stencil answered HTTP 429: slow down")

  let assert #(200, _) = call(fixture, http.Post, ["attention", "down"], toggle)
  assert score() == Ok(None)
}

fn one_model_embeds_and_only_once_it_has_answered() -> Nil {
  use fixture <- with_profiles
  let choose = fn(profile, model) {
    call(
      fixture,
      http.Post,
      ["embeddings", profile],
      json.to_string(
        json.object([#("model", json.nullable(model, json.string))]),
      ),
    )
  }
  assert picked(fixture) == [#("lenient", None), #("strict", None)]
  let assert #(200, _) = choose("lenient", Some("small"))
  let assert #(422, refusal) = choose("strict", Some("missing"))
  assert string.contains(refusal, "no such model")
  assert picked(fixture) == [#("lenient", Some("small")), #("strict", None)]

  // Turning off a profile that is not the pick leaves the pick.
  let assert #(200, _) = choose("strict", None)
  assert picked(fixture) == [#("lenient", Some("small")), #("strict", None)]
  let assert #(200, _) = choose("lenient", None)
  assert picked(fixture) == [#("lenient", None), #("strict", None)]
}

fn a_role_is_sent_and_a_server_that_refuses_it_still_embeds() -> Nil {
  use fixture <- with_profiles
  let assert Ok(retrieval.Finders(embedders: [lenient, strict], ..)) =
    fixture.daemon.finders()
  // The servers answer out of order, each vector led by its text's length.
  assert lenient.embed(
      "small",
      retrieval.Texts(retrieval.Query, 256, ["a", "bcd"]),
    )
    == Ok([[1.0, 0.5], [3.0, 0.5]])
  let assert [#("/lenient/embeddings", body)] = drain(fixture.sent)
  assert string.contains(body, "\"input_type\":\"query\"")

  assert strict.embed("small", retrieval.Texts(retrieval.Document, 256, ["a"]))
    == Ok([[1.0, 0.5]])
  let assert [#(_, refused), #(_, taken)] = drain(fixture.sent)
  assert string.contains(refused, "\"input_type\":\"document\"")
  assert !string.contains(taken, "input_type")
}

fn a_profile_that_cannot_chat_is_not_offered_as_a_model() -> Nil {
  use fixture <- with_profiles
  let assert Ok(chatting) = runtime.chat_profiles(fixture.host, fixture.home)
  assert list.map(chatting, fn(profile) { profile.name })
    == ["lenient", "strict"]
  assert child_models.qualified(chatting, "up/whiskers-1.0.0") == Error(Nil)
  let assert Ok(up) = profiles.named(fixture.home, "up")
  assert !fixture.daemon.chats(up)
  let assert Error(reason) =
    fixture.daemon.upstream("up", "whiskers-1.0.0", "session")
  assert reason == "up cannot chat; choose another profile in /model"
}

/// An embedding server is an `openai` profile like any chat endpoint. It was
/// offered in /model, since only its extension was asked whether it chats.
fn an_openai_profile_that_only_embeds_is_picked_and_never_chats() -> Nil {
  use fixture <- with_profiles
  let observed = fn() {
    let assert Ok(settings.GroupSnapshot(value, Some(tag))) =
      settings.observe_group(fixture.home, "providers", [], None, chats(
        fixture,
        _,
      ))
    #(value, tag)
  }
  let patch = fn(body) {
    settings.patch_group(
      fixture.home,
      "providers",
      observed().1,
      json.to_string(json.object(body)),
      ["openai", "stencil"],
      [],
      fn(_) { panic as "unused resolver" },
      fn(_, _) { panic as "unused defaults" },
      fn(_, publish) { publish() },
      [],
      None,
      runtime.key_environment(fixture.host),
      chats(fixture, _),
    )
  }
  let only_embeds = json.object([#("chat", json.bool(False))])
  let assert Ok(_) =
    patch([#("profiles", json.object([#("lenient", only_embeds)]))])
  assert patch([#("default_profile", json.string("lenient"))])
    == Error(#(
      409,
      "invalid_default_profile",
      "lenient cannot chat, so it cannot be the default",
    ))
  let shown = fn(name) {
    json.parse(observed().0, decode.at(["profiles", name, "chat"], decode.bool))
  }
  assert shown("lenient") == Ok(False)
  assert shown("strict") == Ok(True)

  let assert Ok(profiles) = runtime.chat_profiles(fixture.host, fixture.home)
  assert list.map(profiles, fn(profile) { profile.name }) == ["strict"]
  assert result.map(
      fixture.daemon.upstream("lenient", "small", "session"),
      fn(_) { Nil },
    )
    == Error("lenient cannot chat; choose another profile in /model")

  let assert #(200, _) =
    call(fixture, http.Post, ["embeddings", "lenient"], "{\"model\":\"small\"}")
  assert picked(fixture) == [#("lenient", Some("small")), #("strict", None)]
}

fn chats(fixture: Fixture, name: String) -> Bool {
  extension.runs_sessions(runtime.installed(fixture.host), name)
}

fn with_profiles(run: fn(Fixture) -> Nil) -> Nil {
  let home = scratch.directory("ask-")
  let sent = process.new_subject()
  let base = serve(sent)
  let profile = fn(extension, path) {
    json.object([
      #("extension", json.string(extension)),
      #("baseUrl", json.string(base <> path)),
      #("model", json.string("whiskers-1.0.0")),
      #("protocol", json.string("chat_completions")),
    ])
  }
  let _ =
    scratch.write(
      home,
      "config.json",
      json.to_string(
        json.object([
          #("accountsVersion", json.int(2)),
          #(
            "providers",
            json.object([
              #("down", profile("stencil", "/down")),
              #("up", profile("stencil", "/up")),
              #("lenient", profile("openai", "/lenient")),
              #("strict", profile("openai", "/strict")),
            ]),
          ),
        ]),
      ),
    )
  albedo_env.set("ALBEDO_HOME", home)
  let assert Ok(host) =
    runtime.start_with_extensions(":memory:", [
      albedo_ext_models.extension(),
      albedo_ext_ask.extension(),
      albedo_ext_openai.extension(),
      albedo_ext_stencil.extension(),
    ])
  run(Fixture(host, daemon_fixture.daemon(home, host), home, sent))
  runtime.stop(host)
  scratch.cleanup(home)
}

fn paths(fixture: Fixture) -> List(String) {
  list.map(drain(fixture.sent), fn(request) { request.0 })
}

fn drain(sent: Subject(a)) -> List(a) {
  case process.receive(sent, 0) {
    Ok(request) -> [request, ..drain(sent)]
    Error(Nil) -> []
  }
}

/// Each profile on the embeddings page with its chosen model.
fn picked(fixture: Fixture) -> List(#(String, option.Option(String))) {
  let assert #(200, body) = call(fixture, http.Get, ["embeddings"], "")
  let assert Ok(items) =
    json.parse(
      body,
      decode.at(
        ["items"],
        decode.list({
          use name <- decode.subfield(["value", "name"], decode.string)
          use model <- decode.subfield(
            ["value", "model"],
            decode.optional(decode.string),
          )
          decode.success(#(name, model))
        }),
      ),
    )
  items
}

fn call(
  fixture: Fixture,
  method: http.Method,
  path: List(String),
  body: String,
) -> #(Int, String) {
  let assert Ok(service) =
    extension.service(runtime.installed(fixture.host), "ask")
  let answer =
    service.handle(
      fixture.daemon,
      path,
      request.new()
        |> request.set_method(method)
        |> request.set_header("content-type", "application/json")
        |> request.set_body(bit_array.from_string(body)),
      request.new() |> request.set_body(coerce(Nil)),
    )
  let assert mist.Bytes(tree) = answer.body
  let assert Ok(body) = bit_array.to_string(bytes_tree.to_bit_array(tree))
  #(answer.status, body)
}

/// Four endpoints by path: `/down` and `/up` score lines or refuse to, and
/// `/lenient` and `/strict` embed, `/strict` refusing a field it does not know.
fn serve(sent: Subject(#(String, String))) -> String {
  let bound = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(request: request.Request(mist.Connection)) {
      let assert Ok(request) = mist.read_body(request, 1_000_000)
      let body = bit_array.to_string(request.body) |> result.unwrap("")
      process.send(sent, #(request.path, body))
      let #(status, answer) = answer(request.path, body)
      response.new(status)
      |> response.set_body(mist.Bytes(bytes_tree.from_string(answer)))
    })
    |> mist.bind("127.0.0.1")
    |> mist.port(0)
    |> mist.after_start(fn(port, _, _) { process.send(bound, port) })
    |> mist.start
  let assert Ok(port) = process.receive(bound, 5000)
  "http://127.0.0.1:" <> int.to_string(port)
}

fn answer(path: String, body: String) -> #(Int, String) {
  case path, string.contains(body, "input_type") {
    "/down/spotlight", _ -> #(429, "slow down")
    "/up/spotlight", _ -> #(
      200,
      "{\"answers\":{\"line\":{\"scores\":[0.25,1]}}}",
    )
    "/strict/embeddings", True -> #(400, "unknown field input_type")
    _, _ ->
      case string.contains(body, "missing") {
        True -> #(404, "no such model")
        False -> #(200, embedded(body))
      }
  }
}

fn embedded(body: String) -> String {
  let assert Ok(texts) =
    json.parse(body, decode.at(["input"], decode.list(decode.string)))
  let rows =
    list.index_map(texts, fn(text, index) {
      json.object([
        #("index", json.int(index)),
        #(
          "embedding",
          json.array([int.to_float(string.length(text)), 0.5], json.float),
        ),
      ])
    })
  json.object([#("data", json.preprocessed_array(list.reverse(rows)))])
  |> json.to_string
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
