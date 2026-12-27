//// The ask extension over servers that answer as Stencil's and an
//// OpenAI-compatible one do. The defects: text sent before a model was picked,
//// a failing profile that hides the next one's answer, a session answered from
//// another's rows or left with vectors of rows it lost, a question held up by a
//// slow server, and a profile that cannot chat offered as one that can.

import albedo/records/history/conversation
import albedo/runtime
import albedo/support/daemon_fixture
import albedo/support/fresh_vm
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/workspace/worktree
import albedo_clock
import albedo_env
import albedo_ext_ask
import albedo_ext_ask/attention
import albedo_ext_ask/filler
import albedo_ext_ask/near
import albedo_ext_ask/vector
import albedo_ext_ask/vectors
import albedo_ext_models
import albedo_ext_openai
import albedo_ext_stencil
import albedo_model as types
import albedo_property
import albedo_property/poll
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/retrieval
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/bit_array
import gleam/bool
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
import sqlight

type World {
  World(
    host: runtime.Runtime,
    daemon: extension.Daemon,
    home: String,
    storage: storage.Storage,
    filler: filler.Filler,
    /// The path and body of every request the servers were sent.
    sent: Subject(#(String, String)),
  )
}

/// Its runtime starts can outlast eunit's default limit.
pub fn ask_over_real_servers_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  fresh_vm.run("'albedo@assembly@composition@tools@ask_test':isolated()", [])
}

/// Runs in the VM the test starts, because profiles and choices are read from
/// `ALBEDO_HOME`.
pub fn isolated() -> Nil {
  nothing_is_sent_until_a_model_that_answers_is_picked()
  attention_falls_to_the_next_profile_in_the_chosen_order()
  a_session_finds_its_own_rows_and_shares_only_vectors()
  a_rewind_and_another_model_leave_nothing_behind()
  a_slow_server_does_not_hold_the_question()
  a_profile_that_cannot_chat_is_not_offered_as_a_model()
}

fn nothing_is_sent_until_a_model_that_answers_is_picked() -> Nil {
  use world <- with_world
  let pick = fn(profile, model) {
    json.object([#("model", json.nullable(model, json.string))])
    |> json.to_string
    |> post(world, ["embeddings", profile], _)
  }
  row(world, "a", 1, "the kitten slept")
  let unpicked = fn() {
    assert ask(world, "a", "feline") == Ok([])
    filler.turn_ended(world.filler, "a")
    assert process.receive(world.sent, 200) == Error(Nil)
  }
  unpicked()
  assert pick("lenient", Some("missing")) == 422
  let _refused = drain(world.sent)
  unpicked()

  // `strict` refuses a field it does not know, and still embeds.
  assert pick("strict", Some("small")) == 200
  finds(world, "a", "feline", [1])
  assert pick("strict", None) == 200
  let _embedded = drain(world.sent)
  unpicked()
}

fn attention_falls_to_the_next_profile_in_the_chosen_order() -> Nil {
  use world <- with_world
  let score = fn() {
    let assert Ok(finders) = world.daemon.finders()
    let question = retrieval.Question("which?", "a file", ["alpha", "beta"])
    let score = attention.score(finders.attenders, question)
    #(score, list.map(drain(world.sent), fn(request) { request.0 }))
  }
  // `down` sorts first and refuses, so `up` answers.
  assert score()
    == #(Ok(Some([0.25, 1.0])), ["/down/spotlight", "/up/spotlight"])
  assert post(world, ["attention", "up"], "{\"change\":\"up\"}") == 200
  assert score() == #(Ok(Some([0.25, 1.0])), ["/up/spotlight"])

  let toggle = "{\"change\":\"toggle\"}"
  assert post(world, ["attention", "up"], toggle) == 200
  assert score()
    == #(Error("down: Stencil answered HTTP 429: slow down"), [
      "/down/spotlight",
    ])
  assert post(world, ["attention", "down"], toggle) == 200
  assert score() == #(Ok(None), [])
}

fn a_session_finds_its_own_rows_and_shares_only_vectors() -> Nil {
  use world <- with_world
  choose("lenient", "one")
  row(world, "a", 1, "the kitten slept")
  row(world, "a", 2, "a frigate left port")
  row(world, "b", 3, "the kitten slept")
  finds(world, "a", "feline", [1, 2])
  finds(world, "a", "vessel", [2, 1])
  row(world, "a", 4, "the harbour was full of ships")
  row(world, "b", 5, "a kitten on a ship")
  filler.turn_ended(world.filler, "a")
  filler.turn_ended(world.filler, "b")
  eventually(fn() { count(world, "ask_places") == 3 })

  finds(world, "b", "feline", [3, 5])
  assert count(world, "ask_vectors") == 4
  run(world, "DELETE FROM transcript WHERE session='a'")
  run(world, "DELETE FROM sessions WHERE id='a'")
  filler.turn_ended(world.filler, "c")
  eventually(fn() { count(world, "ask_vectors") == 2 })
  finds(world, "b", "feline", [3, 5])
}

fn a_rewind_and_another_model_leave_nothing_behind() -> Nil {
  use world <- with_world
  choose("lenient", "one")
  row(world, "a", 1, "the kitten slept")
  row(world, "a", 2, "a frigate left port")
  finds(world, "a", "feline", [1, 2])
  let assert Ok(Nil) =
    storage.writing(world.storage, fn(db) {
      vectors.follow(
        follow.Context(db, worktree.origins()),
        follow.Truncated("a", 1),
      )
    })
  assert count(world, "ask_vectors") == 1
  run(world, "DELETE FROM transcript WHERE seq=2")

  choose("lenient", "two")
  // The question finds none of the first model's vectors, and replaces them.
  assert ask(world, "a", "feline") == Ok([])
  finds(world, "a", "feline", [1])
  assert count(world, "ask_sessions") == 1
  choose("lenient", "three")
  filler.changed(world.filler)
  eventually(fn() { count(world, "ask_vectors") == 0 })
}

fn a_slow_server_does_not_hold_the_question() -> Nil {
  use world <- with_world
  choose("lenient", "one")
  row(world, "a", 1, "the kitten slept")
  finds(world, "a", "feline", [1])
  let started = albedo_clock.monotonic_ms()
  assert ask(world, "a", "slow feline")
    == Error("the embedding model took over half a second")
  assert albedo_clock.monotonic_ms() - started < 2500
}

/// `lines` is an `openai` profile saved as one that only embeds. It was offered
/// in /model when only its extension was asked whether it chats.
fn a_profile_that_cannot_chat_is_not_offered_as_a_model() -> Nil {
  use world <- with_world
  let assert Ok(chatting) = runtime.chat_profiles(world.host, world.home)
  assert list.map(chatting, fn(profile) { profile.name })
    == ["lenient", "strict"]
  use name <- list.each(["lines", "up"])
  assert world.daemon.upstream(name, "small", "a") |> result.replace(Nil)
    == Error(name <> " cannot chat; choose another profile in /model")
}

/// Vectors on people's machines are in this layout.
pub fn a_packed_vector_keeps_its_direction_test() -> Nil {
  let vector = list.repeat([0.5, -0.25, 0.0], 100) |> list.flatten
  let assert <<_:float-32, 127, -64:signed, 0, _:bits>> = vector.pack(vector)
  assert bit_array.byte_size(vector.pack(vector)) == 4 + vector.numbers
  let same = vector.similarity(vector.pack(vector), vector.target(vector))
  assert same >. 0.9999 && same <. 1.0001
  assert vector.similarity(vector.pack([0.0]), vector.target(vector)) == 0.0
}

fn ask(
  world: World,
  session: String,
  question: String,
) -> Result(List(Int), String) {
  near.find(
    world.storage,
    session,
    world.daemon.finders,
    world.filler,
    question,
  )
  |> result.map(list.map(_, fn(place) { place.0 }))
}

/// Waits until the rows found are `rows`, best first.
fn finds(
  world: World,
  session: String,
  question: String,
  rows: List(Int),
) -> Nil {
  use <- eventually
  ask(world, session, question) == Ok(rows)
}

fn eventually(holds: fn() -> Bool) -> Nil {
  assert poll.eventually(30_000, 20, holds)
}

/// Saves the model that embeds as people's extensions.json has it.
fn choose(profile: String, model: String) -> Nil {
  let _ =
    scratch.write(
      albedo_env.get("ALBEDO_HOME"),
      "extensions.json",
      "{\"ask\":{\"embeddings\":{\"profile\":\""
        <> profile
        <> "\",\"model\":\""
        <> model
        <> "\"}}}",
    )
  Nil
}

fn row(world: World, session: String, seq: Int, text: String) -> Nil {
  let assert Ok(_) =
    store_fixture.write(
      runtime.ledger(world.host),
      "INSERT INTO transcript(seq,session,payload,row_class) VALUES(?,?,?,'user')",
      [
        sqlight.int(seq),
        sqlight.text(session),
        sqlight.blob(transcript_codec.pack(types.User(text))),
      ],
    )
  Nil
}

fn run(world: World, sql: String) -> Nil {
  let assert Ok(_) = store_fixture.write(runtime.ledger(world.host), sql, [])
  Nil
}

fn count(world: World, table: String) -> Int {
  let assert Ok([count]) =
    store_fixture.read(
      runtime.ledger(world.host),
      "SELECT count(*) FROM " <> table,
      [],
      decode.field(0, decode.int, decode.success),
    )
  count
}

/// The status a change to a page answers.
fn post(world: World, path: List(String), body: String) -> Int {
  let assert Ok(service) =
    extension.service(runtime.installed(world.host), "ask")
  service.handle(
    world.daemon,
    path,
    request.new()
      |> request.set_method(http.Post)
      |> request.set_header("content-type", "application/json")
      |> request.set_body(bit_array.from_string(body)),
    request.new() |> request.set_body(coerce(Nil)),
  ).status
}

fn with_world(test_body: fn(World) -> Nil) -> Nil {
  let home = scratch.directory("ask-")
  let sent = process.new_subject()
  let base = serve(sent)
  let profile = fn(name, extension, chat) {
    #(
      name,
      json.object([
        #("extension", json.string(extension)),
        #("baseUrl", json.string(base <> "/" <> name)),
        #("model", json.string("whiskers-1.0.0")),
        #("protocol", json.string("chat_completions")),
        #("chat", json.bool(chat)),
      ]),
    )
  }
  let profiles =
    json.object([
      profile("down", "stencil", True),
      profile("up", "stencil", True),
      profile("lenient", "openai", True),
      profile("strict", "openai", True),
      profile("lines", "openai", False),
    ])
  let _ =
    json.object([#("accountsVersion", json.int(2)), #("providers", profiles)])
    |> json.to_string
    |> scratch.write(home, "config.json", _)
  albedo_env.set("ALBEDO_HOME", home)
  let ask = albedo_ext_ask.extension()
  let assert Ok(host) =
    runtime.start_with_extensions(home <> "/state.db", [
      albedo_ext_models.extension(),
      ask,
      albedo_ext_openai.extension(),
      albedo_ext_stencil.extension(),
    ])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  list.each(["a", "b", "c"], session(ledger, _))
  let storage = extension.storage_of(ask, ledger)
  let assert Ok(filler) = filler.start(storage)
  let daemon = daemon_fixture.daemon(home, host)
  test_body(World(host:, daemon:, home:, storage:, filler:, sent:))
  runtime.stop(host)
  scratch.cleanup(home)
}

fn session(ledger: store.Store, session: String) -> Nil {
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(
        session,
        "fixture",
        "/tmp",
        "fixture",
        "fixture",
        types.Responses,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  Nil
}

fn drain(sent: Subject(a)) -> List(a) {
  case process.receive(sent, 0) {
    Ok(request) -> [request, ..drain(sent)]
    Error(Nil) -> []
  }
}

fn serve(sent: Subject(#(String, String))) -> String {
  let bound = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(request: request.Request(mist.Connection)) {
      let assert Ok(request) = mist.read_body(request, 1_000_000)
      let assert Ok(body) = bit_array.to_string(request.body)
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
  let holds = string.contains(body, _)
  case path {
    "/down/spotlight" -> #(429, "slow down")
    "/up/spotlight" -> #(200, "{\"answers\":{\"line\":{\"scores\":[0.25,1]}}}")
    "/strict/embeddings" ->
      case holds("input_type") {
        True -> #(400, "unknown field input_type")
        False -> #(200, embedded(body))
      }
    _ -> {
      use <- bool.guard(holds("missing"), #(404, "no such model"))
      case holds("slow") {
        True -> albedo_clock.sleep(3000)
        False -> Nil
      }
      #(200, embedded(body))
    }
  }
}

/// Each text as how feline and how nautical it is, the last one first.
fn embedded(body: String) -> String {
  let assert Ok(texts) =
    json.parse(body, decode.at(["input"], decode.list(decode.string)))
  let rows =
    list.index_map(texts, fn(text, index) {
      let about = fn(words) {
        use <- bool.guard(list.any(words, string.contains(text, _)), 1.0)
        0.1
      }
      let numbers = <<
        about(["kitten", "feline"]):float-32-little,
        about(["frigate", "ship", "vessel"]):float-32-little,
      >>
      json.object([
        #("index", json.int(index)),
        #("embedding", json.string(bit_array.base64_encode(numbers, True))),
      ])
    })
  json.object([#("data", json.preprocessed_array(list.reverse(rows)))])
  |> json.to_string
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
