//// Exercises interrupted file/receipt boundaries that E2E cannot stop at
//// deterministically, and checks snapshot validation before any target
//// writes.

import albedo/support/scratch
import albedo_bytes/ids
import albedo_ext_memory/files.{Snapshot}
import albedo_file
import albedo_protect
import gleam/int
import gleam/list
import gleam/string

pub fn merge_retry_test() -> Nil {
  use w, root <- fixture
  let assert Ok(_) = files.save(w, "target")
  let s =
    Snapshot("host:/missing/source", [
      #("memory.md", "source"),
      #("journal/2026-01-01.md", "day"),
    ])
  let assert Ok(Nil) = import_(w, "t", s)
  let assert Ok(merged) = files.read(w)
  assert string.contains(
    merged,
    "target\n\n## imported from host:/missing/source on 1970-01-01\n\nsource",
  )
  assert albedo_file.read(albedo_file.join(root, "journal/2026-01-01.md"))
    == Ok(<<"day">>)
  let assert Ok(Nil) = import_(w, "t", s)
  assert files.read(w) == Ok(merged)
  let assert Error(_) = import_(w, "t", Snapshot("host:/missing/source", []))
  let assert Error(_) = import_(w, "t", Snapshot("different-source", []))
  let changed = Snapshot("host:/missing/source", [#("memory.md", "changed")])
  let assert Error(_) = import_(w, "t", changed)
  let assert Ok(_) = files.save(w, "curated")
  let assert Ok(Nil) = import_(w, "t", s)
  assert files.read(w) == Ok("curated")
  let assert Ok(Nil) = import_(w, "new-transfer", changed)
  Nil
}

pub fn recovery_test() -> Nil {
  use w, root <- fixture
  let path = albedo_file.join(root, "memory.md")
  let receipt = path <> ".imports"
  let assert Ok(_) = files.save(w, "before")
  let pending =
    files.encode_receipt(
      files.Pending([#(<<"key">>, <<"digest">>)], <<"before">>, <<"after">>),
    )
  scratch.write_bytes(receipt, pending)
  let assert Ok(_) = files.append(w, "note")
  assert files.read(w) == Ok("after\nnote\n")
  // Payload rename succeeded but receipt commit did not.
  scratch.write_bytes(path, <<"after">>)
  scratch.write_bytes(receipt, pending)
  let assert Ok(_) = files.save(w, "curated")
  assert files.read(w) == Ok("curated")
  // An external edit must not be overwritten during recovery, and a read
  // reports the conflict rather than guessing.
  scratch.write_bytes(receipt, pending)
  let assert Error(_) = files.save(w, "lost")
  let assert Error(_) = files.read(w)
  assert albedo_file.read(path) == Ok(<<"curated">>)
  scratch.write_bytes(receipt, <<"corrupt">>)
  let assert Error(_) = files.append(w, "lost")
  Nil
}

pub fn validation_test() -> Nil {
  use w, root <- fixture
  let memory = albedo_file.join(root, "memory.md")
  let good = #("memory.md", "first")
  [
    [good, #("../escape.md", "bad")],
    [good, good],
    [#("memory.md", unchecked_text(<<255>>))],
    [#("memory.md", string.repeat("x", 1_048_577))],
  ]
  |> list.each(fn(snapshot_files) {
    let assert Error(_) =
      import_(w, "invalid", Snapshot("source", snapshot_files))
    assert !albedo_file.is_regular(memory)
  })
  let huge =
    int.range(from: 1, to: 18, with: [], run: fn(acc, n) { [n, ..acc] })
    |> list.reverse
    |> list.map(fn(n) {
      #(
        "journal/2026-01-"
          <> string.pad_start(int.to_string(n), 2, "0")
          <> ".md",
        string.repeat("x", 1_048_576),
      )
    })
  let assert Error(_) = import_(w, "huge", Snapshot("source", huge))
  assert !albedo_file.is_regular(memory)
  let full = string.repeat("x", 1_048_576)
  let assert Ok(_) = files.save(w, full)
  let assert Error(_) = import_(w, "merged-limit", Snapshot("source", [good]))
  assert files.read(w) == Ok(full)
}

pub fn export_test() -> Nil {
  use w, root <- fixture
  assert files.export_snapshot(w) == Ok(Snapshot(w, []))
  let assert Ok(_) = files.journal(w, "2026-01-01", "day")
  scratch.write_bytes(albedo_file.join(root, "journal/other.md"), <<"ignore">>)
  assert files.export_snapshot(w)
    == Ok(Snapshot(w, [#("journal/2026-01-01.md", "day\n")]))
  let path = albedo_file.join(root, "journal/2026-01-02.md")
  scratch.write_bytes(
    path <> ".imports",
    files.encode_receipt(
      files.Pending([#(<<"key">>, <<"digest">>)], <<>>, <<"recovered">>),
    ),
  )
  let assert Ok(Snapshot(exported, [_, #("journal/2026-01-02.md", "recovered")])) =
    files.export_snapshot(w)
  assert exported == w
}

fn import_(
  w: String,
  transfer: String,
  snapshot: files.Snapshot,
) -> Result(Nil, String) {
  files.import_snapshot(w, "origin", transfer, snapshot, 0)
}

/// A workspace no other test names, and the memory root the extension keeps
/// for it under the shared home, removed afterwards.
fn fixture(run: fn(String, String) -> Nil) -> Nil {
  let w = "snapshot-test-host:/missing/" <> ids.random_hex(8)
  let root = files.directory(w)
  use <- albedo_protect.finally(after: fn() { scratch.cleanup(root) })
  run(w, root)
}

/// Bytes that are not UTF-8, as the String a snapshot carries off the wire.
@external(erlang, "gleam_stdlib", "identity")
fn unchecked_text(bytes: BitArray) -> String
