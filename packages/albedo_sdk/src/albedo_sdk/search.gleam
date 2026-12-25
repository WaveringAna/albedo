//// Finding transcript rows by their text: the one search behind
//// transcript_grep, lcm_grep, `h.search_messages`, and `agents.sessions`.
////
//// SQLite narrows the stored rows to candidates one window of rows at a
//// time, so no search holds the store for long, and only candidates are
//// decoded. A candidate's text, as retrieval tools show it, then decides,
//// case-insensitively. Core reads the windows from its transcript tables
//// (`core_tables.Transcript`); this module checks the caller's capabilities
//// and pages, decodes, and matches.

import albedo_bytes/scalars
import albedo_sdk/compaction
import albedo_sdk/core_tables
import albedo_sdk/history
import albedo_sdk/passages.{type Passage}
import albedo_sdk/storage
import albedo_sdk/tool
import albedo_sdk/transcript_codec
import gleam/bool
import gleam/dict
import gleam/float
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set.{type Set}
import gleam/string

fn transcript_of(ledger: storage.Storage) -> core_tables.Transcript {
  storage.core(ledger).transcript
}

/// A row whose text contains the needle.
pub type Match {
  Match(seq: Int, text: String)
}

/// `pattern` trimmed, checked, and lowercased for matching.
pub fn needle(pattern: String) -> Result(String, String) {
  let pattern = string.trim(pattern)
  case pattern != "" && scalars.length(pattern) <= 200 {
    True -> Ok(string.lowercase(pattern))
    False -> Error("search pattern must be 1..200 characters")
  }
}

/// Up to `count` of `session`'s rows whose text contains `needle`, newest
/// first. Paging stops once it has them.
pub fn newest(
  ledger: storage.Storage,
  session: String,
  needle: String,
  count: Int,
) -> Result(List(Match), String) {
  use _ <- result.try(permitted(ledger, "newest", session))
  use #(low, high) <- result.try(bounds(ledger, session))
  let scan =
    Scan(
      ledger,
      needle,
      probe(needle),
      session,
      low,
      high,
      False,
      fn(found) { list.length(found) < count },
      fn(found, match) { [match, ..found] },
    )
  pages(scan, high + 1, [])
  |> result.map(list.reverse)
}

/// The sessions that may hold a row whose text contains `needle`: those
/// with a row whose indexed text holds each of its trigrams, or a row the
/// index has not read yet. None when `needle` is shorter than a trigram,
/// which the index cannot look up, or when more than `candidate_rows` rows
/// may hold it, since walking the sessions fills a page sooner than
/// gathering that many.
pub fn candidates(
  ledger: storage.Storage,
  needle: String,
) -> Result(Option(Set(String)), String) {
  use _ <- result.try(storage.permit(ledger, "albedo_sdk/search", "candidates"))
  case index_terms(needle) {
    [] -> Ok(None)
    trigrams ->
      storage.reading(ledger, transcript_of(ledger).candidates(
        _,
        trigrams,
        candidate_rows,
      ))
      |> result.map(option.map(_, set.from_list))
  }
}

const candidate_rows = 50_000

const holding_rows = 5000

/// Up to `limit` of `session`'s rows that hold the most of `words`, a rare
/// word counting for more, best first and newer first among equals. The call
/// the session is running is left out. A word under three characters, or a
/// row the index has not read yet, counts for nothing.
pub fn ranked(
  ledger: storage.Storage,
  session: String,
  words: List(String),
  limit: Int,
) -> Result(List(Int), String) {
  use _ <- result.try(permitted(ledger, "ranked", session))
  use running <- result.try(running_call(ledger, session))
  let words =
    list.map(words, string.lowercase)
    |> list.unique
    |> list.map(index_terms)
    |> list.filter(fn(trigrams) { trigrams != [] })
  use scores <- result.map(
    list.try_fold(words, dict.new(), fn(scores, trigrams) {
      use rows <- result.map(
        storage.reading(ledger, transcript_of(ledger).holding(
          _,
          session,
          trigrams,
          holding_rows,
        )),
      )
      let weight =
        float.logarithm(
          1.0
          +. int.to_float(holding_rows)
          /. int.to_float(1 + list.length(rows)),
        )
        |> result.unwrap(0.0)
      list.fold(rows, scores, fn(scores, seq) {
        dict.upsert(scores, seq, fn(score) {
          option.unwrap(score, 0.0) +. weight
        })
      })
    }),
  )
  dict.to_list(scores)
  |> list.filter(fn(row) { running != Some(row.0) })
  |> list.sort(fn(a, b) {
    float.compare(b.1, a.1) |> order.break_tie(int.compare(b.0, a.0))
  })
  |> list.take(limit)
  |> list.map(fn(row) { row.0 })
}

/// A row, how many lines it has, and the passages of it that were picked, in
/// order.
pub type Picked {
  Picked(seq: Int, lines: Int, passages: List(Passage))
}

/// How many of the rows `ranked` puts first have their passages ranked. On 114
/// questions over real sessions, 100 rows lost five answers that 400 kept, and
/// more rows found no others.
const passage_rows = 400

/// The payload bytes those rows may add up to, so a session of huge outputs
/// cannot fill the daemon's memory.
const passage_bytes = 33_554_432

/// How much the best places of a list count for beyond those after them, when
/// ranks are added up. 60 is the constant reciprocal rank fusion was proposed
/// with.
const fusion = 60

/// The passages of `session`'s rows that match best, up to `bytes` of text, by
/// row and in order. `words` are stems, and `ranked` chooses the rows they are
/// looked for in. `near` are passages found another way, best first, each by
/// its row and its first line; a passage both find ranks above one that
/// either does.
pub fn passages(
  ledger: storage.Storage,
  session: String,
  words: List(String),
  near: List(#(Int, Int)),
  bytes: Int,
) -> Result(List(Picked), String) {
  use _ <- result.try(permitted(ledger, "passages", session))
  use running <- result.try(running_call(ledger, session))
  let near = list.filter(near, fn(place) { Some(place.0) != running })
  use worded <- result.try(ranked(ledger, session, words, passage_rows))
  let seqs =
    list.append(list.map(near, fn(place) { place.0 }), worded) |> list.unique
  use rows <- result.map(
    storage.reading(ledger, transcript_of(ledger).payloads(
      _,
      session,
      seqs,
      passage_bytes,
    )),
  )
  let cut = list.map(rows, cut_row)
  let every =
    list.flat_map(cut, fn(row) {
      list.map(row.1, fn(passage) { #(row.0, passage) })
    })
  let by_words =
    passages.relevance(list.map(every, fn(entry) { entry.1 }), words)
    |> list.zip(every)
    |> list.filter(fn(entry) { entry.0 >. 0.0 })
    |> list.sort(fn(a, b) { float.compare(b.0, a.0) })
    |> list.map(fn(entry) { place(entry.1) })
  let at =
    list.map(every, fn(entry) { #(place(entry), entry) }) |> dict.from_list
  let kept =
    fused([by_words, near])
    |> list.filter_map(dict.get(at, _))
    |> fitting(bytes, [])
    |> set.from_list
  list.reverse(cut)
  |> list.filter_map(fn(row) {
    let picked =
      list.filter(row.1, fn(passage) { set.contains(kept, #(row.0, passage)) })
    case picked {
      [] -> Error(Nil)
      _ -> Ok(Picked(row.0, line_count(row.1), picked))
    }
  })
}

fn cut_row(row: #(Int, BitArray)) -> #(Int, List(Passage)) {
  let text =
    transcript_codec.unpack(row.1, fn(_) { Error(Nil) })
    |> result.map(tool.row_text)
    |> result.unwrap("")
  #(row.0, passages.cut(text))
}

fn place(entry: #(Int, Passage)) -> #(Int, Int) {
  #(entry.0, { entry.1 }.line)
}

/// The places of every list, those near the top of the most lists first.
fn fused(lists: List(List(#(Int, Int)))) -> List(#(Int, Int)) {
  list.fold(lists, dict.new(), fn(scores, places) {
    use scores, place, rank <- list.index_fold(places, scores)
    use score <- dict.upsert(scores, place)
    option.unwrap(score, 0.0) +. 1.0 /. int.to_float(fusion + rank)
  })
  |> dict.to_list
  |> list.sort(fn(a, b) { float.compare(b.1, a.1) })
  |> list.map(fn(scored) { scored.0 })
}

/// Which way `walk` goes from its cursor.
pub type Direction {
  Newer
  Older
}

/// Up to `count` of `session`'s rows past `cursor`, nearest first, with the
/// passages of each. Empty at the end of the transcript.
pub fn walk(
  ledger: storage.Storage,
  session: String,
  cursor: Int,
  direction: Direction,
  count: Int,
) -> Result(List(#(Int, List(Passage))), String) {
  use _ <- result.try(permitted(ledger, "walk", session))
  use #(low, high) <- result.try(bounds(ledger, session))
  let window =
    core_tables.Window(
      session,
      low,
      high,
      cursor,
      direction == Newer,
      count,
      "",
    )
  storage.reading(ledger, transcript_of(ledger).window(_, window))
  |> result.map(fn(hits) { list.map(hits.rows, cut_row) })
}

/// The last row of `session`, or 0 when it has none.
pub fn last_row(
  ledger: storage.Storage,
  session: String,
) -> Result(Int, String) {
  use _ <- result.try(permitted(ledger, "last_row", session))
  bounds(ledger, session) |> result.map(fn(bounds) { bounds.1 })
}

fn line_count(passages: List(Passage)) -> Int {
  list.fold(passages, 0, fn(sum, passage) { sum + list.length(passage.lines) })
}

/// The entries before the first that `room` cannot hold.
fn fitting(
  entries: List(#(Int, Passage)),
  room: Int,
  kept: List(#(Int, Passage)),
) -> List(#(Int, Passage)) {
  case entries {
    [] -> kept
    [entry, ..rest] -> {
      let size =
        list.fold({ entry.1 }.lines, 0, fn(size, line) {
          size + string.code_unit_size(line)
        })
      case size > room {
        True -> kept
        False -> fitting(rest, room - size, [entry, ..kept])
      }
    }
  }
}

/// Distinct trigrams of a lowercased search string.
pub fn index_terms(needle: String) -> List(String) {
  list.unique(trigrams(string.to_utf_codepoints(needle)))
}

/// Each run of three code points in `points`, as the trigram tokenizer
/// splits text.
fn trigrams(points: List(UtfCodepoint)) -> List(String) {
  case points {
    [first, ..rest] ->
      case rest {
        [second, third, ..] -> [
          string.from_utf_codepoints([first, second, third]),
          ..trigrams(rest)
        ]
        _ -> []
      }
    [] -> []
  }
}

type Scan(a) {
  Scan(
    ledger: storage.Storage,
    needle: String,
    probe: String,
    session: String,
    low: Int,
    high: Int,
    ascending: Bool,
    wants: fn(a) -> Bool,
    step: fn(a, Match) -> a,
  )
}

const window_rows = 2048

fn bounds(
  ledger: storage.Storage,
  session: String,
) -> Result(#(Int, Int), String) {
  storage.reading(ledger, transcript_of(ledger).bounds(_, session))
}

/// Page the session's rows before filtering candidates, so a rare probe
/// cannot make one store call scan the whole transcript. The cursor advances
/// even when no row in the page contains the probe. A page selects seqs
/// alone, and payloads are read only for rows the probe picks. Paging stops
/// at the scan's bound or once it wants no more matches.
fn pages(scan: Scan(a), cursor: Int, acc: a) -> Result(a, String) {
  let window =
    core_tables.Window(
      scan.session,
      scan.low,
      scan.high,
      cursor,
      scan.ascending,
      window_rows,
      scan.probe,
    )
  use hits <- result.try(
    storage.reading(scan.ledger, transcript_of(scan.ledger).window(_, window)),
  )
  case hits {
    core_tables.Hits(last: -1, ..) -> Ok(acc)
    core_tables.Hits(last: next, rows:) -> {
      let acc = list.fold(rows, acc, fn(acc, row) { visit(scan, acc, row) })
      let last = case scan.ascending {
        True -> next >= scan.high
        False -> next <= scan.low
      }
      case last || !scan.wants(acc) {
        True -> Ok(acc)
        False -> pages(scan, next, acc)
      }
    }
  }
}

pub type Page {
  Page(count: Int, matches: List(Match))
}

/// Count every confirmed match while retaining only the chronological page.
/// Exact counts still require scanning every candidate inside the range.
pub fn page(
  ledger: storage.Storage,
  session: String,
  needle: String,
  first: Int,
  last: Int,
  offset: Int,
  limit: Int,
) -> Result(Page, String) {
  use _ <- result.try(permitted(ledger, "page", session))
  page_without(ledger, session, needle, first, last, offset, limit, None)
}

/// `page` that leaves row `skip` out of the matches and the count.
pub fn page_without(
  ledger: storage.Storage,
  session: String,
  needle: String,
  first: Int,
  last: Int,
  offset: Int,
  limit: Int,
  skip: Option(Int),
) -> Result(Page, String) {
  use _ <- result.try(permitted(ledger, "page_without", session))
  use snapshot <- result.try(history.snapshot(ledger, session))
  let scan =
    Scan(
      ledger,
      needle,
      probe(needle),
      session,
      first,
      int.min(last, snapshot.upper),
      True,
      fn(_) { True },
      fn(page: Page, match) {
        use <- bool.guard(skip == Some(match.seq), page)
        let matches = case page.count >= offset && page.count - offset < limit {
          True -> [match, ..page.matches]
          False -> page.matches
        }
        Page(page.count + 1, matches)
      },
    )
  pages(scan, first - 1, Page(0, []))
  |> result.map(fn(page) { Page(page.count, list.reverse(page.matches)) })
}

/// The seq of the row that issues the call `session` is running now: its
/// newest assistant row, if that one holds calls. A running call's row is
/// committed before the call runs and only results follow it, so a search the
/// session runs on itself would otherwise find the call that runs it.
pub fn running_call(
  ledger: storage.Storage,
  session: String,
) -> Result(Option(Int), String) {
  use _ <- result.try(permitted(ledger, "running_call", session))
  use rows <- result.try(
    storage.reading(ledger, transcript_of(ledger).newest(_, session, 32)),
  )
  let assistant =
    list.find_map(rows, fn(row) {
      let text =
        transcript_codec.unpack(row.1, fn(_) { Error(Nil) })
        |> result.map(tool.row_text)
        |> result.unwrap("")
      case string.starts_with(text, "[assistant]\n") {
        True -> Ok(#(row.0, string.contains(text, "\n[call ")))
        False -> Error(Nil)
      }
    })
  case assistant {
    Ok(#(seq, True)) -> Ok(Some(seq))
    _ -> Ok(None)
  }
}

/// `acc` stepped with `row` while the scan wants matches and its text holds
/// the needle. Packed rows also match on field names and tags, so the text
/// decides.
fn visit(scan: Scan(a), acc: a, row: #(Int, BitArray)) -> a {
  let #(seq, payload) = row
  use <- bool.guard(!scan.wants(acc), acc)
  case matching_text(payload, scan.needle) {
    Some(text) -> scan.step(acc, Match(seq, text))
    None -> acc
  }
}

/// Returns the rendered row only if it contains the lowercased needle.
pub fn matching_text(payload: BitArray, needle: String) -> Option(String) {
  use input <- option.then(
    transcript_codec.unpack(payload, fn(_) { Error(Nil) }) |> option.from_result,
  )
  let text = tool.row_text(input)
  case string.contains(string.lowercase(text), needle) {
    True -> Some(text)
    False -> None
  }
}

/// The longest ASCII stretch of `needle` that a stored row holds as it is
/// written: every row that contains the needle contains it, and SQLite folds
/// its case. A provider's JSON escapes quotes, backslashes and control
/// characters, so those end a stretch. "" (every row) when there is none.
fn probe(needle: String) -> String {
  let #(longest, _) =
    list.fold(string.to_graphemes(needle), #("", ""), fn(runs, grapheme) {
      let #(longest, current) = runs
      case string.code_unit_size(grapheme) == 1 && !escaped_in_json(grapheme) {
        False -> #(longest, "")
        True -> {
          let current = current <> grapheme
          case scalars.length(current) > scalars.length(longest) {
            True -> #(current, current)
            False -> #(longest, current)
          }
        }
      }
    })
  longest
}

fn escaped_in_json(grapheme: String) -> Bool {
  case string.to_utf_codepoints(grapheme) {
    [codepoint] -> {
      let code = string.utf_codepoint_to_int(codepoint)
      code < 32 || grapheme == "\"" || grapheme == "\\"
    }
    _ -> False
  }
}

/// The label of a rendered row: `user`, `assistant`, or `tool`.
pub fn kind(text: String) -> String {
  case text {
    "[" <> rest ->
      case string.split_once(rest, "]") {
        Ok(#(label, _)) ->
          case string.split_once(label, " ") {
            Ok(#(word, _)) -> word
            Error(_) -> label
          }
        Error(_) -> ""
      }
    _ -> ""
  }
}

/// Up to 400 graphemes of `text` from a little before the first place it
/// contains `needle`, case-insensitively.
pub fn preview(text: String, needle: String) -> String {
  let at = case string.split_once(string.lowercase(text), needle) {
    Ok(#(before, _)) -> scalars.length(before)
    Error(_) -> 0
  }
  case at > 120 {
    True -> "…" <> tool.excerpt(scalars.drop(text, at - 100), 400)
    False -> tool.excerpt(text, 400)
  }
}

/// The rows of `session`'s durable transcript whose text contains `pattern`,
/// case-insensitively: a page of at most 20 seqs with their kind and a
/// preview, oldest first, among the rows after `after` and before `before`.
/// A search of the session's own transcript (`own`) leaves out the call that
/// runs it.
pub fn transcript_grep(
  ledger: storage.Storage,
  session: String,
  pattern: String,
  limit: Int,
  offset: Int,
  after: Option(Int),
  before: Option(Int),
  own: Bool,
) -> Result(json.Json, String) {
  use _ <- result.try(permitted(ledger, "transcript_grep", session))
  use needle <- result.try(needle(pattern))
  use _ <- result.try(compaction.require(
    offset >= 0,
    "transcript search offset must be nonnegative",
  ))
  let limit = int.clamp(limit, 1, 20)
  use skip <- result.try(case own {
    True -> running_call(ledger, session)
    False -> Ok(None)
  })
  use page <- result.try(page_without(
    ledger,
    session,
    needle,
    option.map(after, fn(seq) { seq + 1 }) |> option.unwrap(0),
    option.map(before, fn(seq) { seq - 1 })
      |> option.unwrap(9_223_372_036_854_775_807),
    offset,
    limit,
    skip,
  ))
  let next = offset + limit
  Ok(
    json.object([
      #("pattern", json.string(string.trim(pattern))),
      #("offset", json.int(offset)),
      #("count", json.int(page.count)),
      #("next_offset", tool.next_offset(next, next < page.count)),
      #(
        "rows",
        json.array(page.matches, fn(match) {
          json.object([
            #("seq", json.int(match.seq)),
            #("kind", json.string(kind(match.text))),
            #("preview", json.string(preview(match.text, needle))),
          ])
        }),
      ),
    ]),
  )
}

/// `storage.permit_session` for this module's `function`, which reads
/// `session`'s stored history (`capability.session_functions`).
fn permitted(
  ledger: storage.Storage,
  function: String,
  session: String,
) -> Result(Nil, String) {
  storage.permit_session(ledger, "albedo_sdk/search", function, session)
}
