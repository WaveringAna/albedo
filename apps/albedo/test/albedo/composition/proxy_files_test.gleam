//// The proxy's Files routes and the Messages requests that name what they
//// issued. An upload goes to the provider of the profile it names and comes
//// back as the provider's id; a Messages request naming that id reaches the
//// provider as a held picture. A request naming an id the proxy never
//// issued, one issued through another profile, or one whose route keeps no
//// files is refused before any provider hears of it. A file unused past the
//// kept window is deleted upstream by the sweep, and one whose deletion
//// fails stays for the next.

import albedo/kernel/jobs
import albedo/runtime
import albedo/session/inbox
import albedo/support/scratch
import albedo/workspace/locations
import albedo/workspace/worktree
import albedo_clock
import albedo_ext_proxy/extension as proxy
import albedo_ext_proxy/files
import albedo_model as types
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/profiles as configuration
import albedo_sdk/session_control
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http
import gleam/http/request
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import mist

const wire = "fixture-files"

/// A whole 2x3 PNG.
const png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"

const boundary = "fixture-boundary"

/// What the fixture provider was asked to do.
type Call {
  Uploaded(name: String, mime: String, bytes: Int)
  Deleted(id: String)
  Streamed(profile: String, input: List(types.Input))
}

pub fn an_uploaded_file_round_trips_through_messages_test() -> Nil {
  use daemon, calls <- with_proxy
  let assert Ok(bytes) = bit_array.base64_decode(png)
  let upload = fn(headers) {
    call(
      daemon,
      http.Post,
      ["v1", "files"],
      [
        #("content-type", "multipart/form-data; boundary=" <> boundary),
        ..headers
      ],
      multipart("shot.png", "image/png", bytes),
    )
  }
  // Two profiles keep files, so an upload must name one.
  let #(status, body) = upload([])
  assert status == 400
  assert string.contains(body, "x-albedo-profile")
  let #(status, body) = upload([#("x-albedo-profile", "held")])
  assert status == 200
  let assert Ok(id) = json.parse(body, decode.at(["id"], decode.string))
  assert process.receive(calls, 10_000)
    == Ok(Uploaded("shot.png", "image/png", bit_array.byte_size(bytes)))

  let #(status, body) = get(daemon, ["v1", "files", id])
  assert status == 200
  assert json.parse(body, decode.at(["mime_type"], decode.string))
    == Ok("image/png")
  let #(_, body) = get(daemon, ["v1", "files"])
  assert json.parse(
      body,
      decode.at(["data"], decode.list(decode.at(["id"], decode.string))),
    )
    == Ok([id])

  let #(status, _) = messages(daemon, "held/m", id)
  assert status == 200
  let assert Ok(Streamed("held", [types.UserImage("look", [picture])])) =
    process.receive(calls, 10_000)
  assert types.image_data(picture) == types.HeldData(id)
  assert types.image_meta(picture)
    == #("image/png", 2, 3, bit_array.byte_size(bytes))

  // No provider hears of an id the proxy never issued, one issued through
  // another profile, or one whose route keeps no files.
  let #(status, body) = messages(daemon, "held/m", "file_never_issued")
  assert status == 400
  assert string.contains(body, "file_never_issued")
  let #(status, body) = messages(daemon, "other/m", id)
  assert status == 400
  assert string.contains(body, "uploaded through profile held")
  let assert Ok(Nil) =
    files.record(
      daemon.storage,
      files.Held("file_plain", "plain", "p.png", "image/png", 67, 2, 3, 0),
    )
  let #(status, body) = messages(daemon, "plain/m", "file_plain")
  assert status == 400
  assert string.contains(body, "keeps no uploaded files")
  assert process.receive(calls, 100) == Error(Nil)

  let #(status, _) = call(daemon, http.Delete, ["v1", "files", id], [], <<>>)
  assert status == 200
  assert process.receive(calls, 10_000) == Ok(Deleted(id))
  assert get(daemon, ["v1", "files", id]).0 == 404
}

/// A chain gathers pictures the client sends once and never again, so only
/// the proxy can hold them to what the model takes.
pub fn a_chain_with_more_pictures_than_the_model_takes_is_answered_test() -> Nil {
  use daemon, calls <- with_proxy
  let ask = fn(previous) {
    let body =
      json.object([
        #("model", json.string("few/m")),
        #("previous_response_id", json.nullable(previous, json.string)),
        #(
          "input",
          json.preprocessed_array([
            json.object([
              #("role", json.string("user")),
              #(
                "content",
                json.preprocessed_array([
                  json.object([
                    #("type", json.string("input_image")),
                    #("image_url", json.string("data:image/png;base64," <> png)),
                  ]),
                ]),
              ),
            ]),
          ]),
        ),
      ])
    let #(status, body) =
      call(
        daemon,
        http.Post,
        ["v1", "responses"],
        [#("content-type", "application/json")],
        <<json.to_string(body):utf8>>,
      )
    assert status == 200
    let assert Ok(id) = json.parse(body, decode.at(["id"], decode.string))
    let assert Ok(Streamed("few", input)) = process.receive(calls, 10_000)
    #(Some(id), list.length(list.flat_map(input, pictures)))
  }
  let #(first, one) = ask(None)
  let #(second, two) = ask(first)
  let #(third, three) = ask(second)
  let #(_, four) = ask(third)
  assert [one, two, three, four] == [1, 2, 2, 2]
}

fn pictures(input: types.Input) -> List(types.Image) {
  case input {
    types.UserImage(_, images) | types.ToolOutput(_, _, images) -> images
    _ -> []
  }
}

pub fn the_sweep_deletes_unused_files_and_keeps_failed_ones_test() -> Nil {
  use daemon, _ <- with_proxy
  let now = albedo_clock.system_seconds()
  let held = fn(id, created) {
    files.Held(id, "held", id, "image/png", 1, 2, 3, created)
  }
  let stale = now - files.kept_seconds - 1
  let assert Ok(Nil) = files.record(daemon.storage, held("file_stale", stale))
  let assert Ok(Nil) = files.record(daemon.storage, held("file_stuck", stale))
  let assert Ok(Nil) = files.record(daemon.storage, held("file_fresh", now))
  let assert Ok(swept) =
    files.sweep(daemon.storage, now, fn(held) {
      case held.id {
        "file_stuck" -> Error("provider down")
        _ -> Ok(Nil)
      }
    })
  assert swept == ["file_stale"]
  assert files.find(daemon.storage, "file_stale") |> result.is_error
  let assert Ok(_) = files.find(daemon.storage, "file_stuck")
  let assert Ok(_) = files.find(daemon.storage, "file_fresh")
  // Naming a file is use: a stale file named now is kept.
  let assert Ok(_) = files.named(daemon.storage, ["file_stuck"], now)
  let assert Ok([]) = files.sweep(daemon.storage, now, fn(_) { Ok(Nil) })
  Nil
}

fn with_proxy(run: fn(extension.Daemon, Subject(Call)) -> Nil) -> Nil {
  let home = scratch.directory("proxy-files-")
  let _ =
    scratch.write(
      home,
      "config.json",
      "{\"accountsVersion\":2,\"providers\":{"
        <> string.join(
        list.map(["held", "other", "plain", "few"], profile),
        ",",
      )
        <> "}}",
    )
  let calls = process.new_subject()
  let assert Ok(host) =
    runtime.start_with_extensions(":memory:", [
      fixture(calls),
      proxy.extension(),
    ])
  run(daemon(home, host), calls)
  runtime.stop(host)
  scratch.cleanup(home)
}

fn profile(name: String) -> String {
  "\""
  <> name
  <> "\":{\"extension\":\""
  <> wire
  <> "\",\"model\":\"m\",\"protocol\":\"chat_completions\"}"
}

fn multipart(name: String, mime: String, bytes: BitArray) -> BitArray {
  bit_array.concat([
    <<"--", boundary:utf8, "\r\n">>,
    <<"content-disposition: form-data; name=\"file\"; filename=\"":utf8>>,
    <<name:utf8, "\"\r\ncontent-type: ":utf8, mime:utf8, "\r\n\r\n">>,
    bytes,
    <<"\r\n--", boundary:utf8, "--\r\n">>,
  ])
}

/// A Messages request through `model` showing the picture `id`.
fn messages(
  daemon: extension.Daemon,
  model: String,
  id: String,
) -> #(Int, String) {
  let body =
    json.object([
      #("model", json.string(model)),
      #("max_tokens", json.int(64)),
      #(
        "messages",
        json.preprocessed_array([
          json.object([
            #("role", json.string("user")),
            #(
              "content",
              json.preprocessed_array([
                json.object([
                  #("type", json.string("text")),
                  #("text", json.string("look")),
                ]),
                json.object([
                  #("type", json.string("image")),
                  #(
                    "source",
                    json.object([
                      #("type", json.string("file")),
                      #("file_id", json.string(id)),
                    ]),
                  ),
                ]),
              ]),
            ),
          ]),
        ]),
      ),
    ])
  call(
    daemon,
    http.Post,
    ["v1", "messages"],
    [#("content-type", "application/json")],
    <<json.to_string(body):utf8>>,
  )
}

fn get(daemon: extension.Daemon, path: List(String)) -> #(Int, String) {
  call(daemon, http.Get, path, [], <<>>)
}

fn call(
  daemon: extension.Daemon,
  method: http.Method,
  path: List(String),
  headers: List(#(String, String)),
  body: BitArray,
) -> #(Int, String) {
  let assert Ok(service) = extension.service([proxy.extension()], "proxy")
  let req =
    list.fold(headers, request.new(), fn(req, header) {
      request.set_header(req, header.0, header.1)
    })
    |> request.set_method(method)
    |> request.set_body(body)
  let response =
    service.handle(
      daemon,
      path,
      req,
      request.new() |> request.set_body(coerce(Nil)),
    )
  let assert mist.Bytes(tree) = response.body
  let assert Ok(text) = bit_array.to_string(bytes_tree.to_bit_array(tree))
  #(response.status, text)
}

/// Four profiles of one wire: `held` and `other` keep files, `plain` keeps
/// none, and `few` takes two pictures a request. Each reports what it is asked
/// to `calls`.
fn fixture(calls: Subject(Call)) -> extension.Extension {
  extension.Extension(
    wire,
    "a provider that keeps files and one that does not",
    [],
    [
      extension.ModelProviderPlugin(extension.ModelProvider(
        wire,
        fn(context) {
          use <- bool.guard(context.provider != wire, None)
          let store = case context.profile {
            "held" | "other" ->
              Some(
                extension.Files(
                  upload: fn(name, mime, bytes) {
                    let size = bit_array.byte_size(bytes)
                    process.send(calls, Uploaded(name, mime, size))
                    Ok("file_up_" <> int.to_string(size))
                  },
                  delete: fn(id) {
                    process.send(calls, Deleted(id))
                    Ok(Nil)
                  },
                ),
              )
            _ -> None
          }
          Some(Ok(upstream(context.profile, store, calls)))
        },
        None,
        None,
      )),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn upstream(
  profile: String,
  store: option.Option(extension.Files),
  calls: Subject(Call),
) -> extension.Upstream {
  extension.Upstream(
    endpoint: "https://fixture.invalid",
    protocol: types.ChatCompletions,
    stream: fn(request: types.Request, _) {
      process.send(calls, Streamed(profile, request.input))
      Ok(types.Turn(None, [], [], None, types.Complete, None, [], None))
    },
    explain: fn(_) { None },
    account: fn() { None },
    cache_marks: fn(_) { [] },
    images: case profile {
      "few" -> types.ImageLimits(..types.anthropic_images, max_images: Some(2))
      _ -> types.anthropic_images
    },
    output: extension.NoCeiling,
    resolved_effort: None,
    model_info: None,
    count: None,
    files: store,
    keeps_threads: False,
  )
}

/// A daemon whose upstreams and storage come from `host`, as the server
/// builds them.
fn daemon(home: String, host: runtime.Runtime) -> extension.Daemon {
  extension.Daemon(
    home,
    inbox.extension_inbox(),
    fn(profile, model, session) {
      use provider <- result.try(
        configuration.named(home, profile)
        |> result.map_error(configuration.explain),
      )
      runtime.upstream(
        host,
        session,
        home,
        profile,
        provider.extension,
        model,
        provider.protocol,
        None,
        None,
        False,
        None,
      )
      |> result.map_error(runtime.upstream_error_text)
    },
    fn(provider, endpoint) { runtime.model_names(host, provider, endpoint) },
    fn(snapshot) { runtime.profile_efforts_reader(host, home, snapshot) },
    fn(snapshot) { runtime.profile_model_info_reader(host, home, snapshot) },
    fn() { [] },
    fn() { Ok([]) },
    fn(_, _, _) { Nil },
    fn(_, _) { Nil },
    fn(_) { None },
    fn(session) {
      command.Context(
        fn(_) { panic as "no session state is read" },
        session,
        fn() { Error(Nil) },
      )
    },
    fn(_) { Ok(session_control.RunningState(True)) },
    fn() { Error(Nil) },
    jobs.capability(home),
    locations.capability(),
    worktree.origins(),
    fn(_) { dict.new() },
    extension.unscoped(runtime.ledger(host)),
  )
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b
