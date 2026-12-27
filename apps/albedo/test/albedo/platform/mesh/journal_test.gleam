import albedo/platform/mesh/journal
import albedo_property
import gleam/list
import gleam/string
import qcheck

pub fn authority_revisions_fence_competing_writers_test() -> Nil {
  let writes =
    albedo_property.sequence(
      [
        #(1, qcheck.constant("{\"owner\":\"a\"}")),
        #(1, qcheck.constant("{\"owner\":\"b\"}")),
      ],
      1,
      24,
    )
  use values <- albedo_property.run(50, writes)
  let assert #(initial, #("committed", 1)) =
    journal.append(journal.new(), 1, 1, "s", "x", "pending", "{}", "")
  let pending = journal.query("s", "x", 1, "a", initial)
  assert journal.authority("s", initial) == #(0, "null")
  let #(last, _) =
    list.fold(values, #(initial, 0), fn(acc, value) {
      let #(state, version) = acc
      let assert #(next, #("committed", revision)) =
        journal.replace_authority(state, "s", version, value)
      assert revision == version + 1
      assert journal.authority("s", next) == #(revision, value)
      assert journal.authority("other", next) == #(0, "null")
      assert journal.replace_authority(next, "s", version, "{}")
        == #(next, #("stale authority revision", 0))
      assert journal.query("s", "x", 1, "a", next) == pending
      #(next, revision)
    })
  let assert #(done, #("committed", 2)) =
    journal.append(last, 2, 2, "s", "y", "receipt", "{}", "x")
  assert journal.authority("s", done) == journal.authority("s", last)
}

pub fn authority_payload_limit_counts_bytes_test() -> Nil {
  let full = "{\"id\":\"" <> string.repeat("é", 8187) <> "x\"}"
  let assert #(state, #("committed", 1)) =
    journal.replace_authority(journal.new(), "s", 0, full)
  assert journal.replace_authority(state, "s", 1, full <> " ")
    == #(state, #("proposal exceeds 16 KiB", 0))
}

pub fn leadership_changed_between_read_and_commit_test() -> Nil {
  let initial = journal.new()
  let result = journal.append(initial, 8, 7, "s", "e", "pending", "{}", "")
  assert result == #(initial, #("stale epoch", 0))
}

pub fn an_old_receipt_cannot_clear_a_later_effect_test() -> Nil {
  let pending = fn(state, key) {
    journal.append(state, 4, 4, "s", key, "pending", "{}", "")
  }
  let receipt = fn(state, key, effect) {
    journal.append(state, 5, 5, "s", key, "receipt", "{}", effect)
  }
  let assert #(first, #("committed", 1)) = pending(journal.new(), "a")
  assert pending(first, "b") == #(first, #("receipt required", 0))
  let assert #(done, #("committed", 2)) = receipt(first, "result", "a")
  let assert #(next, #("committed", 3)) =
    journal.append(done, 5, 5, "s", "b", "pending", "{}", "")
  assert receipt(next, "result", "a") == #(next, #("duplicate", 2))
  assert receipt(next, "result", "b") == #(next, #("key conflict", 0))
  assert receipt(next, "late", "a")
    == #(next, #("no matching pending effect", 0))
  let assert #(_, #("committed", 4)) = receipt(next, "fresh", "b")
  Nil
}
