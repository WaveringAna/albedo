//// How the transcript table holds its rows, for tests of what writes them.

import albedo/support/store_fixture
import albedo_sdk/store
import albedo_sdk/transcript_codec
import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}

/// Checks that `raw_bytes` is the decoded size of every compressed row and of
/// no other, and answers the seqs of the compressed ones.
pub fn compressed(ledger: store.Store) -> List(Int) {
  let assert Ok(rows) =
    store_fixture.read(
      ledger,
      "SELECT seq,body,raw_bytes FROM transcript_contents ORDER BY seq",
      [],
      {
        use seq <- decode.field(0, decode.int)
        use payload <- decode.field(1, decode.bit_array)
        use raw_bytes <- decode.field(2, decode.optional(decode.int))
        decode.success(#(seq, payload, raw_bytes))
      },
    )
  list.filter_map(rows, fn(row) {
    let #(seq, payload, raw_bytes) = row
    let assert Ok(packed) = transcript_codec.stored_row(payload)
    case packed == payload {
      True -> {
        assert raw_bytes == None
        Error(Nil)
      }
      False -> {
        assert raw_bytes == Some(bit_array.byte_size(packed))
        Ok(seq)
      }
    }
  })
}
