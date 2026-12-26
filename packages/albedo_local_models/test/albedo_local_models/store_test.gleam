import albedo_bytes/digest
import albedo_env
import albedo_file
import albedo_http
import albedo_local_models.{
  Albedo, Checking, DiskFull, Downloading, File, Found, HuggingFace, Interrupted,
  Look, Mismatched, Model, Refused, Store,
} as models
import albedo_local_models/hub.{type Hub}
import gleam/bit_array
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{None, Some}

const revision = "0123abcd"

const repository = "someone/tagger"

fn model_bytes() -> BitArray {
  bit_array.concat(list.repeat(<<"model bytes ":utf8>>, 1000))
}

fn tokenizer_bytes() -> BitArray {
  <<"tokenizer":utf8>>
}

fn file(path: String, bytes: BitArray) -> models.File {
  File(path, bit_array.byte_size(bytes), digest.hex(digest.sha256(bytes)))
}

fn model() -> models.Model {
  Model(repository, revision, [
    file("onnx/model.onnx", model_bytes()),
    file("tokenizer.json", tokenizer_bytes()),
  ])
}

fn served() -> List(#(String, BitArray)) {
  let base = "/" <> repository <> "/resolve/" <> revision <> "/"
  [
    #(base <> "onnx/model.onnx", model_bytes()),
    #(base <> "tokenizer.json", tokenizer_bytes()),
  ]
}

/// Runs a test with a hub and an empty folder, then removes the folder. The
/// hub stops with the test that started it.
fn with_store(
  files: List(#(String, BitArray)),
  behaviour: hub.Behaviour,
  run: fn(models.Store, Hub) -> a,
) -> a {
  let folder =
    albedo_file.join_all([
      case albedo_env.get("TMPDIR") {
        "" -> "/tmp"
        set -> set
      },
      "albedo-local-models-" <> albedo_env.os_pid(),
      int.to_string(int.random(1_000_000_000)),
    ])
  let hub = hub.start(files, behaviour)
  let store =
    Store(
      folder: albedo_file.join(folder, "models"),
      caches: [albedo_file.join(folder, "hub")],
      origin: hub.origin,
      connection: albedo_http.options,
      free: fn(_) { Ok(1_000_000_000) },
    )
  let result = run(store, hub)
  let _ = albedo_file.delete_tree(folder)
  result
}

fn put(path: String, bytes: BitArray) -> Nil {
  let assert Ok(Nil) = albedo_file.make_parent(path)
  let assert Ok(Nil) = albedo_file.write(path, bytes)
  Nil
}

fn cached(store: models.Store, rest: List(String)) -> String {
  let assert [cache] = store.caches
  albedo_file.join_all([cache, "models--someone--tagger", ..rest])
}

fn own(store: models.Store, bytes: BitArray) -> String {
  albedo_file.join_all([
    store.folder,
    "someone--tagger",
    digest.hex(digest.sha256(bytes)),
  ])
}

fn quiet(_: models.Progress) -> Nil {
  Nil
}

pub fn a_first_use_downloads_and_the_next_does_not_test() -> Nil {
  use store, hub <- with_store(served(), hub.Whole)
  let seen = process.new_subject()
  let assert Ok(found) = models.ensure(store, model(), process.send(seen, _))
  assert list.map(found, fn(here) { albedo_file.read(here.path) })
    == [Ok(model_bytes()), Ok(tokenizer_bytes())]
  assert list.all(found, fn(here) { here.owner == Albedo })
  assert process.receive(seen, 0) == Ok(Checking)
  assert process.receive(seen, 0) == Ok(Downloading(0, 12_009))
  assert process.receive(seen, 0) == Ok(Downloading(12_000, 12_009))
  assert hub.asked(hub) == ["everything", "everything"]
  assert models.look(store, model()) == Look(found, 0)
  assert models.ensure(store, model(), quiet) == Ok(found)
  assert hub.asked(hub) == []
}

pub fn a_hugging_face_copy_is_used_and_left_alone_test() -> Nil {
  use store, hub <- with_store(served(), hub.Whole)
  let model = model()
  let assert [onnx, tokenizer] = model.files
  let blob = cached(store, ["blobs", onnx.sha256])
  let linked = cached(store, ["snapshots", revision, "tokenizer.json"])
  put(blob, model_bytes())
  put(linked, tokenizer_bytes())
  let found = [
    Found(onnx, blob, HuggingFace),
    Found(tokenizer, linked, HuggingFace),
  ]
  assert models.look(store, model) == Look(found, 0)
  assert models.ensure(store, model, quiet) == Ok(found)
  assert hub.asked(hub) == []
  assert models.remove(store, model) == Ok(Nil)
  assert albedo_file.read(blob) == Ok(model_bytes())
}

pub fn only_the_missing_file_is_downloaded_test() -> Nil {
  use store, hub <- with_store(served(), hub.Whole)
  let model = model()
  let assert [onnx, _] = model.files
  put(cached(store, ["blobs", onnx.sha256]), model_bytes())
  assert models.look(store, model).missing == 9
  let assert Ok([first, second]) = models.ensure(store, model, quiet)
  assert #(first.owner, second.owner) == #(HuggingFace, Albedo)
  assert hub.asked(hub) == ["everything"]
}

pub fn a_damaged_copy_is_replaced_test() -> Nil {
  use store, _ <- with_store(served(), hub.Whole)
  let assert Ok(damaged) = bit_array.slice(model_bytes(), 1, 11_999)
  let damaged = <<"M":utf8, damaged:bits>>
  let assert [onnx, _] = model().files
  put(own(store, model_bytes()), damaged)
  put(cached(store, ["blobs", onnx.sha256]), damaged)
  let assert Ok([first, _]) = models.ensure(store, model(), quiet)
  assert first.owner == Albedo
  assert albedo_file.read(first.path) == Ok(model_bytes())
}

pub fn a_transfer_that_breaks_off_continues_by_itself_test() -> Nil {
  use store, hub <- with_store(served(), hub.AtMost(5000))
  let assert Ok([first, _]) = models.ensure(store, model(), quiet)
  assert albedo_file.read(first.path) == Ok(model_bytes())
  assert hub.asked(hub)
    == ["everything", "bytes=5000-", "bytes=10000-", "everything"]
}

pub fn an_earlier_download_is_continued_test() -> Nil {
  use store, hub <- with_store(served(), hub.Whole)
  let assert Ok(start) = bit_array.slice(model_bytes(), 0, 7000)
  put(own(store, model_bytes()) <> ".partial", start)
  assert models.look(store, model()).missing == 5009
  let assert Ok(_) = models.ensure(store, model(), quiet)
  assert hub.asked(hub) == ["bytes=7000-", "everything"]
}

pub fn a_server_without_ranges_starts_again_test() -> Nil {
  use store, _ <- with_store(served(), hub.NoRanges)
  put(own(store, model_bytes()) <> ".partial", <<"stale":utf8>>)
  let assert Ok([first, _]) = models.ensure(store, model(), quiet)
  assert albedo_file.read(first.path) == Ok(model_bytes())
}

pub fn a_download_that_does_not_match_is_deleted_test() -> Nil {
  let wrong = bit_array.concat(list.repeat(<<"wrong bytes ":utf8>>, 1000))
  let longer = <<model_bytes():bits, "more":utf8>>
  use bytes <- list.each([wrong, longer])
  let assert [#(path, _), tokenizer] = served()
  use store, _ <- with_store([#(path, bytes), tokenizer], hub.Whole)
  assert models.ensure(store, model(), quiet)
    == Error(Mismatched("onnx/model.onnx"))
  assert !albedo_file.is_file(own(store, model_bytes()))
  assert !albedo_file.is_file(own(store, model_bytes()) <> ".partial")
}

pub fn a_full_disk_is_refused_before_the_download_test() -> Nil {
  use store, hub <- with_store(served(), hub.Whole)
  let store = Store(..store, free: fn(_) { Ok(100) })
  assert models.ensure(store, model(), quiet) == Error(DiskFull(12_009, 100))
  assert hub.asked(hub) == []
}

pub fn an_unreachable_or_refusing_server_is_named_test() -> Nil {
  use store, _ <- with_store(served(), hub.Status(503))
  assert models.ensure(store, model(), quiet) == Error(Refused(503))
  let offline = Store(..store, origin: "http://127.0.0.1:1")
  assert models.ensure(offline, model(), quiet) == Error(Interrupted)
}

pub fn a_redirect_stays_with_hugging_face_test() -> Nil {
  {
    use store, hub <- with_store(served(), hub.Redirect("/moved"))
    let assert Ok(_) = models.ensure(store, model(), quiet)
    assert list.length(hub.asked(hub)) == 4
  }
  use elsewhere <- list.each([
    "https://example.com", "http://huggingface.co", "https://nothf.co",
  ])
  use store, _ <- with_store(served(), hub.Redirect(elsewhere))
  assert models.ensure(store, model(), quiet) == Error(Refused(302))
}

pub fn two_callers_share_one_download_test() -> Nil {
  use store, hub <- with_store(served(), hub.Whole)
  let done = process.new_subject()
  list.each([1, 2], fn(_) {
    process.spawn(fn() {
      process.send(done, models.ensure(store, model(), quiet))
    })
  })
  let assert Ok(Ok(first)) = process.receive(done, 5000)
  assert process.receive(done, 5000) == Ok(Ok(first))
  assert list.length(hub.asked(hub)) == 2
}

pub fn a_new_revision_replaces_the_old_files_test() -> Nil {
  use store, _ <- with_store(served(), hub.Whole)
  let old = own(store, <<"old model":utf8>>)
  put(old, <<"old model":utf8>>)
  let assert Ok(_) = models.ensure(store, model(), quiet)
  assert !albedo_file.is_file(old)
}

pub fn removing_deletes_albedos_copy_test() -> Nil {
  use store, _ <- with_store(served(), hub.Whole)
  let assert Ok(_) = models.ensure(store, model(), quiet)
  assert models.remove(store, model()) == Ok(Nil)
  assert models.look(store, model()) == Look([], 12_009)
  assert models.remove(store, model()) == Ok(Nil)
}

pub fn caches_follow_the_setting_then_the_environment_test() -> Nil {
  assert models.caches(Some("~/models"), "/home/a", fn(name) {
      case name {
        "HF_HOME" -> Some("/data/hf")
        "HF_HUB_CACHE" -> Some("")
        _ -> None
      }
    })
    == ["/home/a/models", "/data/hf/hub", "/home/a/.cache/huggingface/hub"]
}
