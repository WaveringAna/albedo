//// Code similarity, the daemon's side of the contract.
////
//// `similarity.at_least` reimplements `difflib.SequenceMatcher(None, a,
//// b).ratio() >= threshold`, with its autojunk heuristic, over Unicode
//// scalars, and repetition detection relies on it agreeing with the
//// documented difflib ratio. Only Python's difflib can say whether it does,
//// so the property sends each batch of generated pairs to
//// `test/contract/similarity.py` and compares the answers.

import albedo/agent/model_loop/similarity
import albedo/contract/peer.{type Peer}
import albedo_property
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/json
import gleam/list
import gleam/string
import qcheck.{type Generator}

pub const contract = "similarity"

/// Scalars from a small alphabet, so pairs share runs, plus multibyte ones.
fn text() -> Generator(String) {
  let scalar =
    qcheck.from_generators(qcheck.return("a"), [
      qcheck.return("b"),
      qcheck.return("c"),
      qcheck.return(" "),
      qcheck.return("\n"),
      qcheck.return("é"),
      qcheck.return("日"),
      qcheck.return("😀"),
    ])
  let chunk =
    qcheck.from_weighted_generators(
      #(4, qcheck.map(qcheck.list_from(scalar), string.concat)),
      [
        // A long run of one scalar makes it popular: past 200 scalars,
        // autojunk ignores scalars that make up more than 1% of the text.
        #(1, qcheck.map2(scalar, qcheck.bounded_int(150, 400), string.repeat)),
      ],
    )
  qcheck.generic_list(chunk, qcheck.bounded_int(0, 4))
  |> qcheck.map(string.concat)
}

/// A pair that is often nearly alike: `b` is `a` with an edit.
fn pair() -> Generator(#(String, String)) {
  let edited = {
    use a, cut, insert <- qcheck.map3(
      text(),
      qcheck.bounded_int(0, 400),
      text(),
    )
    let length = string.length(a)
    let at = case length {
      0 -> 0
      _ -> cut % { length + 1 }
    }
    #(a, string.slice(a, 0, at) <> insert <> string.drop_start(a, at + 3))
  }
  qcheck.from_weighted_generators(#(3, edited), [
    #(1, qcheck.tuple2(text(), text())),
  ])
}

pub fn at_least_agrees_with_difflib(peer: Peer) -> Nil {
  use pairs <- albedo_property.run(
    20,
    qcheck.generic_list(pair(), qcheck.bounded_int(1, 40)),
  )
  let ratios =
    peer.call(
      peer,
      contract,
      "ratios",
      list.map(pairs, fn(pair) {
        json.object([#("a", json.string(pair.0)), #("b", json.string(pair.1))])
      }),
    )
  list.zip(pairs, ratios)
  |> list.each(fn(entry) {
    let #(#(a, b), ratio) = entry
    let assert Ok(ratio) =
      decode.run(
        ratio,
        decode.one_of(decode.float, [decode.map(decode.int, int.to_float)]),
      )
    // At the ratio itself and just either side of it, plus thresholds
    // repetition uses. Settings keep thresholds within (0, 1].
    [ratio, ratio -. 1.0e-9, ratio +. 1.0e-9, 0.8, 0.5]
    |> list.filter(fn(threshold) { threshold >. 0.0 && threshold <=. 1.0 })
    |> list.each(fn(threshold) {
      assert similarity.at_least(a, b, threshold) == { ratio >=. threshold }
        as {
          "difflib ratio "
          <> float.to_string(ratio)
          <> " threshold "
          <> float.to_string(threshold)
          <> " for "
          <> string.inspect(#(a, b))
        }
    })
  })
}
