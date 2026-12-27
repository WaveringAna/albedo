//// Whether `difflib.SequenceMatcher(None, a, b).ratio() >= threshold`, over
//// Unicode scalars with autojunk on, as Python computes it. The cheap upper
//// bounds (`real_quick_ratio`, `quick_ratio`) answer first, as
//// `get_close_matches` does, so dissimilar code never pays for the full
//// match.

import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option

/// Whether `a` and `b` are at least `threshold` alike.
pub fn at_least(a: String, b: String, threshold: Float) -> Bool {
  let left = scalars(a)
  let right = scalars(b)
  let la = list.length(left)
  let lb = list.length(right)
  let total = la + lb
  let bound = fn(matches: Int) {
    total == 0
    || 2.0 *. int.to_float(matches) /. int.to_float(total) >=. threshold
  }
  bound(int.min(la, lb))
  && bound(common(left, right))
  && bound(matched(to_tuple(left), to_tuple(right), la, lb))
}

/// The text's Unicode scalar values.
@external(erlang, "unicode", "characters_to_list")
fn scalars(text: String) -> List(Int)

/// The size of the multiset intersection of `a` and `b`.
fn common(a: List(Int), b: List(Int)) -> Int {
  let counts =
    list.fold(b, dict.new(), fn(counts, scalar) {
      dict.upsert(counts, scalar, fn(count) { option.unwrap(count, 0) + 1 })
    })
  let #(_, shared) =
    list.fold(a, #(counts, 0), fn(state, scalar) {
      let #(counts, shared) = state
      case dict.get(counts, scalar) {
        Ok(count) if count > 0 -> #(
          dict.insert(counts, scalar, count - 1),
          shared + 1,
        )
        _ -> state
      }
    })
  shared
}

/// The total size of the matching blocks (`get_matching_blocks`).
fn matched(a: Scalars, b: Scalars, la: Int, lb: Int) -> Int {
  blocks(a, b, index(b, lb), [#(0, la, 0, lb)], 0)
}

/// `b2j`: each element of `b` to its ascending positions, without the
/// popular ones once `b` has 200 or more elements (autojunk).
fn index(b: Scalars, lb: Int) -> Dict(Int, List(Int)) {
  let positions =
    int.range(lb - 1, -1, dict.new(), fn(map, j) {
      dict.upsert(map, element(j + 1, b), fn(found) {
        [j, ..option.unwrap(found, [])]
      })
    })
  case lb >= 200 {
    False -> positions
    True -> {
      let popular = lb / 100 + 1
      dict.filter(positions, fn(_, js) { list.length(js) <= popular })
    }
  }
}

fn blocks(
  a: Scalars,
  b: Scalars,
  b2j: Dict(Int, List(Int)),
  queue: List(#(Int, Int, Int, Int)),
  sum: Int,
) -> Int {
  case queue {
    [] -> sum
    [#(alo, ahi, blo, bhi), ..queue] ->
      case longest(a, b, b2j, alo, ahi, blo, bhi) {
        #(_, _, 0) -> blocks(a, b, b2j, queue, sum)
        #(i, j, k) -> {
          let left = case alo < i && blo < j {
            True -> [#(alo, i, blo, j)]
            False -> []
          }
          let right = case i + k < ahi && j + k < bhi {
            True -> [#(i + k, ahi, j + k, bhi)]
            False -> []
          }
          blocks(a, b, b2j, list.flatten([left, right, queue]), sum + k)
        }
      }
  }
}

/// `find_longest_match` without an isjunk function: the longest run among
/// non-popular elements, then extended over equal neighbours of any kind.
fn longest(
  a: Scalars,
  b: Scalars,
  b2j: Dict(Int, List(Int)),
  alo: Int,
  ahi: Int,
  blo: Int,
  bhi: Int,
) -> #(Int, Int, Int) {
  let #(i, j, k) = scan(a, b2j, alo, ahi, blo, bhi, dict.new(), #(alo, blo, 0))
  let #(i, j, k) = back(a, b, alo, blo, i, j, k)
  #(i, j, forward(a, b, ahi, bhi, i, j, k))
}

fn scan(
  a: Scalars,
  b2j: Dict(Int, List(Int)),
  i: Int,
  ahi: Int,
  blo: Int,
  bhi: Int,
  lengths: Dict(Int, Int),
  best: #(Int, Int, Int),
) -> #(Int, Int, Int) {
  use <- bool.guard(when: i >= ahi, return: best)
  let js = get_or(element(i + 1, a), b2j, [])
  let #(next, best) = row(js, i, blo, bhi, lengths, dict.new(), best)
  scan(a, b2j, i + 1, ahi, blo, bhi, next, best)
}

fn row(
  js: List(Int),
  i: Int,
  blo: Int,
  bhi: Int,
  lengths: Dict(Int, Int),
  next: Dict(Int, Int),
  best: #(Int, Int, Int),
) -> #(Dict(Int, Int), #(Int, Int, Int)) {
  case js {
    [] -> #(next, best)
    [j, ..] if j >= bhi -> #(next, best)
    [j, ..js] if j < blo -> row(js, i, blo, bhi, lengths, next, best)
    [j, ..js] -> {
      let run_len = get_or(j - 1, lengths, 0) + 1
      let best = case run_len > best.2 {
        True -> #(i - run_len + 1, j - run_len + 1, run_len)
        False -> best
      }
      row(js, i, blo, bhi, lengths, dict.insert(next, j, run_len), best)
    }
  }
}

fn back(
  a: Scalars,
  b: Scalars,
  alo: Int,
  blo: Int,
  i: Int,
  j: Int,
  k: Int,
) -> #(Int, Int, Int) {
  use <- bool.guard(
    when: i <= alo || j <= blo || element(i, a) != element(j, b),
    return: #(i, j, k),
  )
  back(a, b, alo, blo, i - 1, j - 1, k + 1)
}

fn forward(
  a: Scalars,
  b: Scalars,
  ahi: Int,
  bhi: Int,
  i: Int,
  j: Int,
  k: Int,
) -> Int {
  use <- bool.guard(
    when: i + k >= ahi
      || j + k >= bhi
      || element(i + k + 1, a) != element(j + k + 1, b),
    return: k,
  )
  forward(a, b, ahi, bhi, i, j, k + 1)
}

/// The value at `key`, or `default`. Matching is the hot loop, and this
/// allocates no `Result`.
@external(erlang, "maps", "get")
fn get_or(key: k, map: Dict(k, v), default: v) -> v

/// The scalars as an Erlang tuple, for constant-time access by position.
type Scalars

@external(erlang, "erlang", "list_to_tuple")
fn to_tuple(scalars: List(Int)) -> Scalars

/// The scalar at 1-based `position`.
@external(erlang, "erlang", "element")
fn element(position: Int, scalars: Scalars) -> Int
