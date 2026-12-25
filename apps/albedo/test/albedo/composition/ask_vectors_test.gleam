//// Finding transcript passages by meaning, over an embedding server that knows
//// only cats and ships. The defects: rows that never get a vector, a rewound or
//// deleted session that keeps some, a text two sessions share embedded twice or
//// lost with one of them, vectors of two models compared, and a question held up
//// by a slow or missing server.

import albedo/history/conversation
import albedo/runtime
import albedo/support/daemon_fixture
import albedo/support/fresh_vm
import albedo/support/poll
import albedo/support/scratch
import albedo/support/store_fixture
import albedo/workspace/worktree
import albedo_clock
import albedo_env
import albedo_ext_ask
import albedo_ext_ask/filler
import albedo_ext_ask/near
import albedo_ext_ask/vector
import albedo_ext_ask/vectors
import albedo_ext_models
import albedo_ext_openai
import albedo_model as types
import albedo_property
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/passages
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
    ledger: store.Store,
    storage: storage.Storage,
    filler: filler.Filler,
    embedders: fn() -> List(retrieval.Embedder),
    /// The texts of every request to embed documents.
    sent: Subject(List(String)),
  )
}

/// Its runtime start can outlast eunit's default limit.
pub fn passages_are_found_by_meaning_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  fresh_vm.run("'albedo@composition@ask_vectors_test':isolated()", [])
}

/// Runs in the VM the test starts, because the choice of model is read from
/// `ALBEDO_HOME`.
pub fn isolated() -> Nil {
  rows_get_vectors_after_the_first_question_and_as_turns_end()
  a_text_is_embedded_once_and_kept_while_a_session_holds_it()
  a_rewind_and_another_model_leave_nothing_behind()
  a_rewind_during_a_request_leaves_no_vector()
  a_slow_or_missing_server_does_not_hold_the_question()
}

fn rows_get_vectors_after_the_first_question_and_as_turns_end() -> Nil {
  use world <- with_world
  row(world, "a", 1, "the kitten slept")
  row(world, "a", 2, "a frigate left port")
  // Nothing is chosen yet.
  assert ask(world, "a", "feline") == Ok([])
  choose("meaning", "one")
  assert ask(world, "a", "feline") == Ok([])
  finds(world, "a", "feline", [1, 2])
  finds(world, "a", "vessel", [2, 1])

  row(world, "a", 4, "the harbour was full of ships")
  row(world, "b", 5, "nobody asked about this kitten")
  filler.turn_ended(world.filler, "a")
  filler.turn_ended(world.filler, "b")
  assert poll.eventually(30_000, 20, fn() { count(world, "ask_places") == 3 })
  let assert Ok([first, second, 1]) = asked_rows(world, "a", "vessel")
  assert list.sort([first, second], int.compare) == [2, 4]
}

fn a_text_is_embedded_once_and_kept_while_a_session_holds_it() -> Nil {
  use world <- with_world
  choose("meaning", "one")
  row(world, "a", 1, "the kitten slept")
  row(world, "a", 2, "a frigate left port")
  row(world, "b", 3, "the kitten slept")
  covers(world, "a", 1, 2)
  let _first = drain(world.sent)
  covers(world, "b", 3, 3)
  assert drain(world.sent) == []
  assert count(world, "ask_vectors") == 2

  delete(world, "a")
  filler.turn_ended(world.filler, "c")
  assert poll.eventually(30_000, 20, fn() { count(world, "ask_places") == 1 })
  assert count(world, "ask_vectors") == 1
  finds(world, "b", "feline", [3])
  delete(world, "b")
  filler.turn_ended(world.filler, "c")
  assert poll.eventually(30_000, 20, fn() { count(world, "ask_vectors") == 0 })
  assert poll.eventually(30_000, 20, fn() { count(world, "ask_dropped") == 0 })
}

/// The session is rewound while its rows are being embedded.
fn a_rewind_during_a_request_leaves_no_vector() -> Nil {
  use world <- with_world
  let model = vectors.Model("meaning", "one")
  let assert Ok(Nil) = vectors.begin(world.storage, "a", model, 2)
  let assert Ok(Some(before)) = vectors.progress(world.storage, "a", model)
  let rows = [#(2, [passages.Passage(0, ["a frigate left port"])])]
  assert vectors.cover(
      world.storage,
      model,
      before,
      vectors.Progress(..before, low: 1),
      rows,
      fn(_) {
        run(world, "UPDATE ask_sessions SET high=1, low=1")
        Ok([[1.0, 0.0]])
      },
    )
    == Ok(Nil)
  assert count(world, "ask_vectors") == 0
}

fn a_rewind_and_another_model_leave_nothing_behind() -> Nil {
  use world <- with_world
  choose("meaning", "one")
  row(world, "a", 1, "the kitten slept")
  row(world, "a", 2, "a frigate left port")
  covers(world, "a", 1, 2)
  let assert Ok(Nil) =
    storage.writing(world.storage, fn(db) {
      vectors.follow(
        follow.Context(db, worktree.origins()),
        follow.Truncated("a", 1),
      )
    })
  assert count(world, "ask_vectors") == 1
  run(world, "DELETE FROM transcript WHERE seq=2")
  row(world, "a", 3, "another kitten")
  filler.turn_ended(world.filler, "a")
  assert poll.eventually(30_000, 20, fn() { count(world, "ask_places") == 2 })

  choose("meaning", "two")
  // The question finds none of the first model's vectors, and replaces them.
  assert ask(world, "a", "feline") == Ok([])
  finds(world, "a", "feline", [3, 1])
  assert count(world, "ask_sessions") == 1
  choose("meaning", "three")
  filler.changed(world.filler)
  assert poll.eventually(30_000, 20, fn() { count(world, "ask_vectors") == 0 })
}

fn a_slow_or_missing_server_does_not_hold_the_question() -> Nil {
  use world <- with_world
  choose("meaning", "one")
  row(world, "a", 1, "the kitten slept")
  covers(world, "a", 1, 1)
  // The same vectors, asked for through a server that has since slowed down.
  albedo_env.set("ASK_TEST_SERVER", "slow")
  let started = albedo_clock.monotonic_ms()
  assert ask(world, "a", "feline")
    == Error("the embedding model took over half a second")
  assert albedo_clock.monotonic_ms() - started < 2500
  albedo_env.set("ASK_TEST_SERVER", "down")
  assert poll.eventually(30_000, 20, fn() {
    case ask(world, "a", "feline") {
      Error("the endpoint answered HTTP 503" <> _) -> True
      _ -> False
    }
  })
  albedo_env.set("ASK_TEST_SERVER", "up")
  finds(world, "a", "feline", [1])
  choose("gone", "one")
  assert ask(world, "a", "feline")
    == Error("no profile called gone embeds text")
}

fn ask(
  world: World,
  session: String,
  question: String,
) -> Result(List(#(Int, Int)), String) {
  near.find(world.storage, session, world.embedders, world.filler, question)
}

fn asked_rows(
  world: World,
  session: String,
  question: String,
) -> Result(List(Int), String) {
  ask(world, session, question)
  |> result.map(list.map(_, fn(place) { place.0 }))
}

/// Waits until the rows found are `rows`, best first.
fn finds(
  world: World,
  session: String,
  question: String,
  rows: List(Int),
) -> Nil {
  assert poll.eventually(30_000, 20, fn() {
    asked_rows(world, session, question) == Ok(rows)
  })
}

/// Asks about `session` and waits until its rows `first` through `last` are
/// covered.
fn covers(world: World, session: String, first: Int, last: Int) -> Nil {
  let assert Ok(_) = ask(world, session, "feline")
  assert poll.eventually(30_000, 20, fn() {
    case
      vectors.progress(world.storage, session, vectors.Model("meaning", "one"))
    {
      Ok(Some(progress)) -> progress.high == last && progress.low < first
      _ -> False
    }
  })
}

fn choose(profile: String, model: String) -> Nil {
  let _ =
    scratch.write(
      albedo_env.get("ALBEDO_HOME"),
      "extensions.json",
      json.to_string(
        json.object([
          #(
            "ask",
            json.object([
              #(
                "embeddings",
                json.object([
                  #("profile", json.string(profile)),
                  #("model", json.string(model)),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    )
  Nil
}

fn row(world: World, session: String, seq: Int, text: String) -> Nil {
  let assert Ok(_) =
    store_fixture.write(
      world.ledger,
      "INSERT INTO transcript(seq,session,payload,row_class) VALUES(?,?,?,'user')",
      [
        sqlight.int(seq),
        sqlight.text(session),
        sqlight.blob(transcript_codec.pack(types.User(text))),
      ],
    )
  Nil
}

fn delete(world: World, session: String) -> Nil {
  run(world, "DELETE FROM transcript WHERE session='" <> session <> "'")
  run(world, "DELETE FROM sessions WHERE id='" <> session <> "'")
}

fn run(world: World, sql: String) -> Nil {
  let assert Ok(_) = store_fixture.write(world.ledger, sql, [])
  Nil
}

fn count(world: World, table: String) -> Int {
  let assert Ok([count]) =
    store_fixture.read(
      world.ledger,
      "SELECT count(*) FROM " <> table,
      [],
      decode.field(0, decode.int, decode.success),
    )
  count
}

fn with_world(test_body: fn(World) -> Nil) -> Nil {
  let home = scratch.directory("ask-vectors-")
  let sent = process.new_subject()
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
              #(
                "meaning",
                json.object([
                  #("extension", json.string("openai")),
                  #("baseUrl", json.string(serve(sent))),
                  #("model", json.string("one")),
                  #("protocol", json.string("chat_completions")),
                ]),
              ),
            ]),
          ),
        ]),
      ),
    )
  albedo_env.set("ALBEDO_HOME", home)
  albedo_env.set("ASK_TEST_SERVER", "up")
  let ask_extension = albedo_ext_ask.extension()
  let assert Ok(host) =
    runtime.start_with_extensions(home <> "/state.db", [
      albedo_ext_models.extension(),
      ask_extension,
      albedo_ext_openai.extension(),
    ])
  let ledger = runtime.ledger(host)
  let assert Ok(_) = conversation.initialise(ledger)
  list.each(["a", "b", "c"], session(ledger, _))
  let storage = extension.storage_of(ask_extension, ledger)
  let assert Ok(filler) = filler.start(storage)
  let daemon = daemon_fixture.daemon(home, host)
  test_body(World(
    ledger:,
    storage:,
    filler:,
    embedders: fn() { daemon.embedders() |> result.unwrap([]) },
    sent:,
  ))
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
    Ok(texts) -> [texts, ..drain(sent)]
    Error(Nil) -> []
  }
}

/// Embeds a text as how feline and how nautical it is.
fn serve(sent: Subject(List(String))) -> String {
  let bound = process.new_subject()
  let assert Ok(_) =
    mist.new(fn(request: request.Request(mist.Connection)) {
      let assert Ok(request) = mist.read_body(request, 1_000_000)
      let assert Ok(body) = bit_array.to_string(request.body)
      let assert Ok(texts) =
        json.parse(body, decode.at(["input"], decode.list(decode.string)))
      case string.contains(body, "\"document\"") {
        True -> process.send(sent, texts)
        False -> Nil
      }
      let #(status, answer) = case albedo_env.get("ASK_TEST_SERVER") {
        "down" -> #(503, "try again later")
        "slow" -> {
          albedo_clock.sleep(3000)
          #(200, embedded(texts))
        }
        _ -> #(200, embedded(texts))
      }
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

fn embedded(texts: List(String)) -> String {
  let rows =
    list.index_map(texts, fn(text, index) {
      let about = fn(words) {
        use <- bool.guard(list.any(words, string.contains(text, _)), 1.0)
        0.1
      }
      let numbers = [
        about(["kitten", "feline"]),
        about(["frigate", "ship", "vessel"]),
      ]
      json.object([
        #("index", json.int(index)),
        #("embedding", json.string(packed(numbers))),
      ])
    })
  json.object([#("data", json.preprocessed_array(rows))]) |> json.to_string
}

fn packed(numbers: List(Float)) -> String {
  list.map(numbers, fn(number) { <<number:float-32-little>> })
  |> bit_array.concat
  |> bit_array.base64_encode(True)
}

pub fn a_packed_vector_keeps_its_direction_test() -> Nil {
  let vector = list.repeat([0.5, -0.25, 0.0], 100) |> list.flatten
  let assert <<_:float-32, 127, -64:signed, 0, _:bits>> = vector.pack(vector)
  assert bit_array.byte_size(vector.pack(vector)) == 4 + vector.numbers
  let same = vector.similarity(vector.pack(vector), vector.target(vector))
  assert same >. 0.9999 && same <. 1.0001
  let away = list.map(vector, fn(number) { 0.0 -. number })
  assert vector.similarity(vector.pack(away), vector.target(vector)) <. -0.9999
  assert vector.similarity(vector.pack([0.0]), vector.target(vector)) == 0.0
}
