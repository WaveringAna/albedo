//// Reader crashes and caller termination cannot be forced through provider
//// HTTP scenarios. Exercise the real upload owner with controlled readers.

import albedo/support/http_request
import albedo/support/scratch
import albedo/support/sdk_peer
import albedo/support/tcp
import albedo_clock
import albedo_file
import albedo_model as types
import albedo_process/memo
import albedo_protect
import albedo_sdk/anthropic_files as files
import gleam/bit_array
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string

/// The longest wait for an event a test expects.
const event_ms = 10_000

const cache_name = "claude-files.json"

pub fn reader_failure_keeps_success_test() -> Nil {
  use home <- with_home
  use endpoint <- sdk_peer.with_responses("ALBEDO_CLAUDE_FILES_FIXTURE", [
    #("/v1/files", 200, "{\"id\":\"file_good\"}"),
  ])
  let good = image("good", fn() { Ok("eA==") })
  let bad = image("bad", fn() { panic as "reader failed" })
  files.ensure(store(home), api(endpoint), "account", request([bad, good]))
  let assert Ok(body) =
    files.source(files.snapshot(store(home), "account"), types.image_data(good))
  assert json.parse(json.to_string(body), decode.at(["file_id"], decode.string))
    == Ok("file_good")
}

pub fn caller_death_stops_readers_test() -> Nil {
  use home <- with_home
  let reading = process.new_subject()
  let read = fn() {
    let gate = process.new_subject()
    process.send(reading, #(process.self(), gate))
    process.receive_forever(gate)
    Error(Nil)
  }
  let caller =
    process.spawn_unlinked(fn() {
      files.ensure(
        store(home),
        api("unused"),
        "account",
        request([image("blocked", read)]),
      )
    })
  use <- albedo_protect.finally(after: fn() { process.kill(caller) })
  let assert Ok(#(worker, _)) = process.receive(reading, event_ms)
    as "the reader did not start"
  let monitor = process.monitor(worker)
  use <- albedo_protect.finally(after: fn() {
    process.kill(worker)
    process.demonitor_process(monitor)
  })
  process.kill(caller)
  let assert Ok(_) = down(monitor) as "the reader survived its caller"
  // A dead batch also releases the shared file mutex.
  ensure(home, "unused", [])
}

/// These interleavings use controlled image readers. The provider transport
/// cannot hold a session at exactly the cache-read/upload boundary.
pub fn busy_upload_does_not_block_requests_test() -> Nil {
  use home <- with_home
  use endpoint <- sdk_peer.with_responses("ALBEDO_CLAUDE_FILES_MERGE_FIXTURE", [
    #("/v1/files", 200, "{\"id\":\"file_shared\"}"),
  ])
  let entry =
    json.object([#("id", json.string("file_cached")), #("bytes", json.int(1))])
  write_cache(
    home,
    json.object([
      #("account", json.object([#("cached", entry)])),
      #("other", json.object([#("cached", entry)])),
    ]),
  )
  let reading = process.new_subject()
  let first =
    spawn_monitor(fn() {
      ensure(home, endpoint, [image("first", gated_read(reading))])
    })
  let assert Ok(#(worker, release)) = process.receive(reading, event_ms)
    as "no reader started"
  let second =
    spawn_monitor(fn() {
      ensure(home, endpoint, [])
      ensure(home, endpoint, [
        image("cached", fn() { panic as "the cached image was read" }),
      ])
      files.ensure(store(home), api(endpoint), "other", request([]))
      // Busy optional uploads return inline, without starting a reader.
      ensure(home, endpoint, [
        image("second", fn() { panic as "a busy reader started" }),
      ])
      // A sibling purge must survive the earlier batch's merge.
      files.reject(store(home), "other", "file_id")
    })
  use <- albedo_protect.finally(after: fn() {
    stop(first)
    stop(second)
  })
  joined(second)
  assert process.is_alive(worker)
  process.send(release, Nil)
  joined(first)
  assert list.sort(dict.keys(cache_entries(home, "account")), string.compare)
    == ["cached", "first"]
  assert dict.size(cache_entries(home, "other")) == 0
  // A later attempt can acquire the released upload slot.
  ensure(home, endpoint, [image("second", fn() { Ok("eA==") })])
  let assert Ok(_) = source(home, "second")
  Nil
}

type Rejection {
  Purge
  FailedPurge
  GenerationLoss
}

pub fn rejection_fences_late_upload_test() -> Nil {
  list.each([Purge, FailedPurge, GenerationLoss], rejection_fences_late_upload)
}

fn rejection_fences_late_upload(mode: Rejection) -> Nil {
  use home <- with_home
  use endpoint <- sdk_peer.with_responses("ALBEDO_CLAUDE_FILES_REJECT_FIXTURE", [
    #("/v1/files", 200, "{\"id\":\"file_stale\"}"),
  ])
  let reading = process.new_subject()
  let upload =
    spawn_monitor(fn() {
      ensure(home, endpoint, [image("stale", gated_read(reading))])
    })
  let assert Ok(#(_, release)) = process.receive(reading, event_ms)
    as "no reader started"
  let path = albedo_file.join(home, cache_name)
  let reject =
    spawn_monitor(fn() {
      case mode {
        // Loss of generation storage cannot recreate an old ticket.
        GenerationLoss ->
          memo.remove(
            memo.new("albedo_sdk/anthropic_files.generations", decode.dynamic),
            json.to_string(json.array([home, "claude", "account"], json.string)),
          )
        FailedPurge -> {
          write(path, "unreadable JSON")
          files.reject(store(home), "account", "invalid file_id")
        }
        Purge -> files.reject(store(home), "account", "invalid file_id")
      }
    })
  use <- albedo_protect.finally(after: fn() {
    stop(upload)
    stop(reject)
  })
  joined(reject)
  case mode {
    Purge -> Nil
    _ -> write(path, "{\"account\":{}}")
  }
  process.send(release, Nil)
  joined(upload)
  assert dict.size(cache_entries(home, "account")) == 0
  assert source(home, "stale") == Error(Nil)
}

pub fn restart_expiry_and_quarantine_test() -> Nil {
  use home <- with_home
  let entry = fn(extra) {
    json.object([
      #("id", json.string("file_saved")),
      #("bytes", json.int(1)),
      ..extra
    ])
  }
  write_cache(
    home,
    json.object([
      #(
        "account",
        json.object([
          #("fresh", entry([])),
          #("expired", entry([#("expires_at", json.int(1))])),
          #("malformed_stamp", entry([#("expires_at", json.int(0))])),
        ]),
      ),
      #("other", json.object([#("fresh", entry([]))])),
      #(
        "unknown",
        json.object([
          #(
            "nested",
            json.preprocessed_array([json.int(1), json.bool(True), json.null()]),
          ),
        ]),
      ),
    ]),
  )
  // A new caller has no process-local snapshot, as after a restart.
  joined(
    spawn_monitor(fn() {
      let assert Ok(_) = source(home, "fresh")
      let assert Error(Nil) = source(home, "expired")
      let assert Ok(_) = source(home, "malformed_stamp")
      Nil
    }),
  )
  files.reject(store(home), "account", "ordinary validation error")
  let assert Ok(_) = source(home, "fresh")
  // A sibling rejection must invalidate a previously read local snapshot.
  joined(
    spawn_monitor(fn() {
      files.reject(store(home), "account", "bad file_0 handle")
    }),
  )
  assert source(home, "fresh") == Error(Nil)
  assert_unknown_kept(home)
  files.reject(store(home), "account", "bad file_0 handle")
  assert source(home, "fresh") == Error(Nil)
  assert dict.has_key(cache_entries(home, "other"), "fresh")
  // Quarantine belongs to this home as well as this caller/account.
  use another <- with_home
  write_cache(
    another,
    json.object([#("account", json.object([#("fresh", entry([]))]))]),
  )
  let assert Ok(_) = source(another, "fresh")
  Nil
}

/// A rejection quarantines the rejecting caller's account, not only its
/// saved handles: after the cache is written again, this caller still
/// sends images inline while another caller uses the handle.
pub fn rejection_quarantines_the_caller_beyond_the_purge_test() -> Nil {
  use home <- with_home
  let cache =
    json.object([
      #(
        "account",
        json.object([
          #(
            "fresh",
            json.object([
              #("id", json.string("file_saved")),
              #("bytes", json.int(1)),
            ]),
          ),
        ]),
      ),
    ])
  write_cache(home, cache)
  files.reject(store(home), "account", "bad file_0 handle")
  write_cache(home, cache)
  assert source(home, "fresh") == Error(Nil)
  joined(
    spawn_monitor(fn() {
      let assert Ok(_) = source(home, "fresh")
      Nil
    }),
  )
}

pub fn upload_limit_keeps_failures_inline_test() -> Nil {
  use home <- with_home
  use endpoint <- sdk_peer.with_responses("ALBEDO_CLAUDE_FILES_LIMIT_FIXTURE", [
    #("/v1/files", 500, "upload failed"),
  ])
  let reading = process.new_subject()
  let images =
    list.index_map(list.repeat(Nil, 5), fn(_, index) {
      image(int.to_string(index + 1), gated_read(reading))
    })
  let caller = spawn_monitor(fn() { ensure(home, endpoint, images) })
  use <- albedo_protect.finally(after: fn() { stop(caller) })
  let releases =
    list.map(list.repeat(Nil, 4), fn(_) {
      let assert Ok(#(_, release)) = process.receive(reading, event_ms)
        as "an admitted reader did not start"
      release
    })
  // All four admitted readers are still blocked. A fifth reader must not
  // have entered the batch yet.
  assert process.receive(reading, 0) == Error(Nil) as "uploads were not bounded"
  list.each(releases, process.send(_, Nil))
  let assert Ok(#(_, last)) = process.receive(reading, event_ms)
    as "the fifth reader did not start"
  process.send(last, Nil)
  joined(caller)
  assert source(home, "1") == Error(Nil)
}

pub fn multipart_partial_success_and_restart_reuse_test() -> Nil {
  use home <- with_home
  let assert Ok(listener) =
    tcp.listen(0, [
      tcp.Binary,
      tcp.Active(False),
      tcp.Packet(tcp.HttpBin),
      tcp.Ip(tcp.loopback),
    ])
  let endpoint = "http://127.0.0.1:" <> int.to_string(tcp.port(listener))
  let server = spawn_monitor(fn() { multipart_responses(listener, 2) })
  use <- albedo_protect.finally(after: fn() {
    let _ = tcp.close(listener)
    stop(server)
  })
  let good = image("good", fn() { Ok("Z29vZA==") })
  let bad = image("bad", fn() { Ok("YmFk") })
  ensure(home, endpoint, [good, bad, good])
  joined(server)
  let assert Ok(body) = source(home, "good")
  assert json.parse(json.to_string(body), decode.at(["file_id"], decode.string))
    == Ok("file_uploaded")
  assert source(home, "bad") == Error(Nil)
  let assert Ok(#(4, until)) =
    json.parse(read(home), {
      use bytes <- decode.subfield(["account", "good", "bytes"], decode.int)
      use until <- decode.subfield(
        ["account", "good", "expires_at"],
        decode.int,
      )
      decode.success(#(bytes, until))
    })
  assert until > albedo_clock.system_ms()
  // Reuse in a fresh caller must not read the payload or contact an
  // endpoint, and must observe the compatible on-disk format.
  joined(
    spawn_monitor(fn() {
      ensure(home, "unreachable", [
        image("good", fn() { panic as "the cache missed" }),
      ])
      let assert Ok(_) = source(home, "good")
      Nil
    }),
  )
  // File read/JSON failures fall back without overwriting the cache.
  write(albedo_file.join(home, cache_name), "broken")
  ensure(home, endpoint, [good])
  assert source(home, "good") == Error(Nil)
  assert read(home) == "broken"
}

/// Answers `count` uploads: a file id for the content `good`, a failure for
/// `bad`. Each must carry the Files API headers and one multipart part.
fn multipart_responses(listener: tcp.Socket, count: Int) -> Nil {
  case count {
    0 -> Nil
    _ -> {
      let assert Ok(socket) = tcp.accept_within(listener, event_ms)
      albedo_protect.finally(run: fn() { answer_upload(socket) }, after: fn() {
        let _ = tcp.close(socket)
        Nil
      })
      multipart_responses(listener, count - 1)
    }
  }
}

fn answer_upload(socket: tcp.Socket) -> Nil {
  let assert Ok(request) = http_request.read(socket, event_ms)
  assert request.method == "POST"
  assert request.path == "/v1/files"
  let header = fn(name) { dict.get(request.headers, name) }
  assert header("authorization") == Ok("test")
  assert header("anthropic-version") == Ok("2023-06-01")
  assert header("anthropic-beta") == Ok("files-api-2025-04-14")
  let assert Ok("multipart/form-data; boundary=" <> boundary) =
    header("content-type")
  let assert Ok(body) = bit_array.to_string(request.body)
  let assert Ok(content) =
    string.split_once(
      body,
      "--"
        <> boundary
        <> "\r\ncontent-disposition: form-data; name=\"file\"; filename=\"image.png\"\r\ncontent-type: image/png\r\n\r\n",
    )
  let assert #("", content) = content
  let suffix = "\r\n--" <> boundary <> "--\r\n"
  let #(status, response) = case content {
    _ if content == "good" <> suffix -> #(
      200,
      "{\"id\":\"file_uploaded\",\"expires_at\":\"2999-01-01T00:00:00Z\"}",
    )
    _ if content == "bad" <> suffix -> #(500, "fixture upload failure")
    _ -> panic as { "unexpected upload: " <> content }
  }
  let assert Ok(Nil) =
    tcp.send(
      socket,
      http_request.response(status, [], bit_array.from_string(response)),
    )
  Nil
}

pub fn metadata_controls_inline_fallback_test() -> Nil {
  list.each(
    [
      #("{\"id\":\"\"}", False),
      #("{\"id\":42}", False),
      #(
        "{\"id\":\"file_expired\",\"expires_at\":\"2000-01-01T00:00:00Z\"}",
        False,
      ),
      #("{\"id\":\"file_numeric_expiry\",\"expires_at\":42}", True),
      #("{\"id\":\"file_malformed_expiry\",\"expires_at\":\"invalid\"}", True),
    ],
    fn(case_) {
      let #(response, cached) = case_
      use home <- with_home
      use endpoint <- sdk_peer.with_responses(
        "ALBEDO_CLAUDE_FILES_METADATA_FIXTURE",
        [#("/v1/files", 200, response)],
      )
      ensure(home, endpoint, [image("metadata", fn() { Ok("eA==") })])
      assert result.is_ok(source(home, "metadata")) == cached
    },
  )
}

pub fn failed_persistence_keeps_new_handle_inline_test() -> Nil {
  use home <- with_home
  use endpoint <- sdk_peer.with_responses(
    "ALBEDO_CLAUDE_FILES_PERSISTENCE_FIXTURE",
    [#("/v1/files", 200, "{\"id\":\"file_unsaved\"}")],
  )
  let path = albedo_file.join(home, cache_name)
  // Make atomic replacement fail after ensure has loaded the absent cache,
  // but before it attempts to save its upload.
  let image =
    image("unsaved", fn() {
      assert make_dir(path) == ok()
      Ok("eA==")
    })
  ensure(home, endpoint, [image])
  assert source(home, "unsaved") == Error(Nil)
  assert is_dir(path)
}

pub fn projection_snapshot_is_request_scoped_test() -> Nil {
  use home <- with_home
  write_cache(
    home,
    json.object([
      #(
        "account",
        json.object([
          #(
            "cached",
            json.object([
              #("id", json.string("file_cached")),
              #("bytes", json.int(1)),
            ]),
          ),
        ]),
      ),
    ]),
  )
  let snapshot = files.snapshot(store(home), "account")
  albedo_file.delete(albedo_file.join(home, cache_name))
  let data = unread_data("cached")
  // Projection uses its captured map even after the file disappears.
  list.each(list.repeat(Nil, 100), fn(_) {
    let assert Ok(_) = files.source(snapshot, data)
    Nil
  })
  // The next request must reload, rather than retain a process-local map.
  assert source(home, "cached") == Error(Nil)
}

const auth = #("authorization", "test")

fn request(images: List(types.Image)) -> types.Request {
  types.Request(
    "",
    None,
    [types.UserImage("", images)],
    [],
    None,
    types.defaults,
  )
}

fn image(key: String, read: fn() -> Result(String, Nil)) -> types.Image {
  let assert Ok(image) = types.stored_image("image/png", key, 4, read, 1, 1, 1)
  image
}

/// The stored data of `key`, whose payload must never be read.
fn unread_data(key: String) -> types.ImageData {
  types.image_data(image(key, fn() { panic as "an unexpected read" }))
}

/// A reader that reports its process and a release to `reading`, then
/// waits for the release before answering.
fn gated_read(
  reading: Subject(#(Pid, Subject(Nil))),
) -> fn() -> Result(String, Nil) {
  fn() {
    let release = process.new_subject()
    process.send(reading, #(process.self(), release))
    process.receive_forever(release)
    Ok("eA==")
  }
}

fn ensure(home: String, endpoint: String, images: List(types.Image)) -> Nil {
  files.ensure(store(home), api(endpoint), "account", request(images))
}

fn source(home: String, key: String) -> Result(json.Json, Nil) {
  files.source(files.snapshot(store(home), "account"), unread_data(key))
}

fn store(home: String) -> files.Store {
  files.Store(home, "claude")
}

fn api(endpoint: String) -> files.Api {
  files.Api(endpoint <> "/v1/files", [auth])
}

fn with_home(run: fn(String) -> Nil) -> Nil {
  let home = scratch.directory("albedo-files-")
  albedo_protect.finally(run: fn() { run(home) }, after: fn() {
    scratch.cleanup(home)
  })
}

fn write(path: String, content: String) -> Nil {
  let assert Ok(Nil) =
    albedo_file.write_private(path, bit_array.from_string(content))
  Nil
}

fn write_cache(home: String, cache: json.Json) -> Nil {
  write(albedo_file.join(home, cache_name), json.to_string(cache))
}

fn read(home: String) -> String {
  scratch.read(home, cache_name)
}

/// The saved entries of `account`.
fn cache_entries(home: String, account: String) -> dict.Dict(String, Dynamic) {
  let assert Ok(entries) =
    json.parse(
      read(home),
      decode.at([account], decode.dict(decode.string, decode.dynamic)),
    )
  entries
}

/// Checks that the saved `unknown.nested` is still `[1, true, null]`.
fn assert_unknown_kept(home: String) -> Nil {
  let assert Ok([number, flag, nothing]) =
    json.parse(
      read(home),
      decode.at(["unknown", "nested"], decode.list(decode.dynamic)),
    )
  assert decode.run(number, decode.int) == Ok(1)
  assert decode.run(flag, decode.bool) == Ok(True)
  assert decode.run(nothing, decode.optional(decode.int)) == Ok(None)
}

fn spawn_monitor(run: fn() -> Nil) -> #(Pid, Monitor) {
  let pid = process.spawn_unlinked(run)
  #(pid, process.monitor(pid))
}

/// Waits for a spawned worker to end normally.
fn joined(worker: #(Pid, Monitor)) -> Nil {
  case down(worker.1) {
    Ok(process.Normal) -> Nil
    Ok(reason) -> panic as { "the worker failed: " <> string.inspect(reason) }
    Error(Nil) -> panic as "the worker did not finish"
  }
}

/// How the monitored process ended, waiting up to 10 seconds.
fn down(monitor: Monitor) -> Result(process.ExitReason, Nil) {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) { down.reason })
  |> process.selector_receive(event_ms)
}

fn stop(worker: #(Pid, Monitor)) -> Nil {
  process.kill(worker.0)
  process.demonitor_process(worker.1)
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "filelib", "is_dir")
fn is_dir(path: String) -> Bool
