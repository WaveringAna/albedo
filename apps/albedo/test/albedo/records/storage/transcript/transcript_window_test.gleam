import albedo/records/history/conversation
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_sdk/core_tables.{Window}
import albedo_sdk/storage
import albedo_sdk/store
import gleam/list
import sqlight

pub fn a_page_holds_the_rows_past_its_cursor_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let insert =
    "INSERT INTO transcript(seq,session,payload,row_class) VALUES(?,?,x'00','user')"
  let rows = [2, 3, 5, 6]
  list.each([#(4, "b"), ..list.map(rows, fn(seq) { #(seq, "a") })], fn(row) {
    let assert Ok(_) =
      store_fixture.write(ledger, insert, [
        sqlight.int(row.0),
        sqlight.text(row.1),
      ])
  })
  let bounds = [0, 1, 2, 3, 4, 5, 6, 7]
  use low <- list.each(bounds)
  use high <- list.each(bounds)
  use cursor <- list.each(bounds)
  let page = fn(ascending) {
    let window = Window("a", low, high, cursor, ascending, 2, "")
    let assert Ok(hits) =
      storage.reading(storage.host(ledger), store.tables(ledger).transcript.window(
        _,
        window,
      ))
    list.map(hits.rows, fn(row) { row.0 })
  }
  let inside = list.filter(rows, fn(seq) { low <= seq && seq <= high })
  assert page(True)
    == list.filter(inside, fn(seq) { seq > cursor }) |> list.take(2)
  assert page(False)
    == list.filter(inside, fn(seq) { seq < cursor })
    |> list.reverse
    |> list.take(2)
}
