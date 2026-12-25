//// The vectors of transcript passages, for finding them by meaning. A text two
//// sessions share is kept once. Each session's rows are covered in one
//// stretch, from `low` to `high`, that grows at both ends.
////
//// Deleting a session, or choosing another model, only deletes its row in
//// `ask_sessions`. `collect` deletes the rest a page at a time, because a long
//// session's vectors would hold the store's writer for seconds.

import albedo_bytes/digest
import albedo_ext_ask/generated/sql/vectors_sql
import albedo_ext_ask/vector
import albedo_sdk/follow
import albedo_sdk/passages.{type Passage}
import albedo_sdk/storage
import albedo_sqlite
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/float
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import gleam/string

pub const tables = [
  "ask_sessions",
  "ask_vectors",
  "ask_places",
  "ask_dropped",
]

/// The profile and model that make the vectors. Both are in a text's hash.
pub type Model {
  Model(profile: String, name: String)
}

/// The rows of a session that have vectors: those after `low`, through `high`.
pub type Progress {
  Progress(id: Int, low: Int, high: Int)
}

/// How many places one transaction deletes.
const collect_page = 128

const scan_page = 4096

pub fn initialise(storage: storage.Storage) -> Result(Nil, String) {
  storage.writing(storage, vectors_sql.initialise_schema)
}

/// Starts covering `session` with `model` from its last row, `seq`, unless it
/// already is, and drops every session another model covered.
pub fn begin(
  storage: storage.Storage,
  session: String,
  model: Model,
  seq: Int,
) -> Result(Nil, String) {
  use _ <- result.try(retire_others(storage, model))
  storage.writing(storage, vectors_sql.begin_session(
    db: _,
    session:,
    profile: model.profile,
    model: model.name,
    seq:,
  ))
}

/// How far `model` has covered `session`, None when it has not begun.
pub fn progress(
  storage: storage.Storage,
  session: String,
  model: Model,
) -> Result(Option(Progress), String) {
  use row <- result.map(
    storage.reading(storage, vectors_sql.progress(
      db: _,
      session:,
      profile: model.profile,
      model: model.name,
    ))
    |> albedo_sqlite.optional_first,
  )
  use row <- option.map(row)
  Progress(row.id, row.low, row.high)
}

/// Drops every session another model covered.
pub fn retire_others(
  storage: storage.Storage,
  model: Model,
) -> Result(Nil, String) {
  storage.writing(storage, vectors_sql.retire_others(
    db: _,
    profile: model.profile,
    model: model.name,
  ))
}

/// Deletes some of what dropped sessions left, and answers whether there may
/// be more.
pub fn collect(storage: storage.Storage) -> Result(Bool, String) {
  use dropped <- result.try(storage.reading(storage, vectors_sql.dropped))
  case dropped {
    [] -> Ok(False)
    [id, ..] -> {
      use db <- storage.writing(storage)
      use <- storage.transaction(db)
      use deleted <- result.try(vectors_sql.delete_dropped_places(
        db:,
        ask_session: id,
        page: collect_page,
      ))
      use _ <- result.map(case deleted {
        [] -> vectors_sql.forget_dropped(db:, id:)
        _ -> Ok(Nil)
      })
      True
    }
  }
}

/// A passage of a row, by the hash of its text.
type Place {
  Place(seq: Int, line: Int, hash: BitArray)
}

/// Gives the passages of `rows` vectors, `embed`ding the texts that have none
/// yet, and records `after` as the session's progress. Does nothing when the
/// progress is no longer `before`: the session was rewound or deleted
/// meanwhile.
pub fn cover(
  storage: storage.Storage,
  model: Model,
  before: Progress,
  after: Progress,
  rows: List(#(Int, List(Passage))),
  embed: fn(List(String)) -> Result(List(List(Float)), String),
) -> Result(Nil, String) {
  let #(places, texts) = placed(model, rows)
  use missing <- result.try(missing(storage, texts))
  use vectors <- result.try(embed(list.map(missing, fn(entry) { entry.1 })))
  let vectors =
    list.map2(missing, vectors, fn(entry, numbers) {
      json.array([entry.0, vector.pack(numbers)], hex)
    })
    |> encoded
  let places =
    list.map(places, fn(place) {
      json.preprocessed_array([
        json.int(place.seq),
        json.int(place.line),
        hex(place.hash),
      ])
    })
    |> encoded
  use db <- storage.writing(storage)
  use <- storage.transaction(db)
  use advanced <- result.try(vectors_sql.advance(
    db:,
    low: after.low,
    high: after.high,
    id: before.id,
    was_low: before.low,
    was_high: before.high,
  ))
  use <- bool.guard(advanced == [], Ok(Nil))
  use _ <- result.try(vectors_sql.insert_vectors(db:, vectors:))
  vectors_sql.insert_places(db:, ask_session: before.id, places:)
}

fn hex(bytes: BitArray) -> json.Json {
  json.string(bit_array.base16_encode(bytes))
}

fn encoded(entries: List(json.Json)) -> String {
  json.to_string(json.preprocessed_array(entries))
}

/// Where the passages of `rows` are and each distinct text. Blank ones are
/// left out.
fn placed(
  model: Model,
  rows: List(#(Int, List(Passage))),
) -> #(List(Place), Dict(BitArray, String)) {
  use found, #(seq, passages) <- list.fold(rows, #([], dict.new()))
  use #(places, texts), passage <- list.fold(passages, found)
  let text = string.join(passage.lines, "\n")
  use <- bool.guard(string.trim(text) == "", #(places, texts))
  let hash = hash(model, text)
  #([Place(seq, passage.line, hash), ..places], dict.insert(texts, hash, text))
}

/// Half a SHA-256, which is plenty to tell texts apart.
fn hash(model: Model, text: String) -> BitArray {
  let whole =
    digest.sha256(<<
      model.profile:utf8,
      0,
      model.name:utf8,
      0,
      text:utf8,
    >>)
  bit_array.slice(whole, 0, 16) |> result.unwrap(whole)
}

fn missing(
  storage: storage.Storage,
  texts: Dict(BitArray, String),
) -> Result(List(#(BitArray, String)), String) {
  let hashes = dict.keys(texts) |> list.map(hex) |> encoded
  use held <- result.map(
    storage.reading(storage, vectors_sql.held(db: _, hashes:)),
  )
  dict.drop(texts, held) |> dict.to_list
}

/// The `count` passages of a session nearest to `target`, best first, each by
/// its row and its first line.
pub fn nearest(
  storage: storage.Storage,
  progress: Progress,
  target: vector.Target,
  count: Int,
) -> Result(List(#(Int, Int)), String) {
  use best <- result.try(
    scan(storage, From(progress.id, target, count), #(0, 0), []),
  )
  list.try_map(best, fn(scored) { parse_place(scored.1) })
}

type From {
  From(id: Int, target: vector.Target, count: Int)
}

/// A score and the digits of a place.
type Scored =
  #(Float, BitArray)

/// Reads a page at a time, so a long session is never in memory whole.
fn scan(
  storage: storage.Storage,
  from: From,
  after: #(Int, Int),
  best: List(Scored),
) -> Result(List(Scored), String) {
  use page <- result.try(
    storage.reading(storage, vectors_sql.placed(
      db: _,
      ask_session: from.id,
      seq: after.0,
      line: after.1,
      page: scan_page,
    ))
    |> albedo_sqlite.first(missing: "could not read a page of vectors"),
  )
  case page.records, page.last {
    Some(records), Some(last) -> {
      use last <- result.try(parse_place(<<last:utf8>>))
      let size = bit_array.byte_size(records) / page.count - place_digits
      let worst = case list.length(best) == from.count, list.last(best) {
        True, Ok(#(score, _)) -> score
        _, _ -> -1.0
      }
      let best =
        better(records, size, from.target, worst, best)
        |> list.sort(fn(a, b) { float.compare(b.0, a.0) })
        |> list.take(from.count)
      scan(storage, from, last, best)
    }
    _, _ -> Ok(best)
  }
}

/// `best` with every record of a page that scores above `worst`.
fn better(
  records: BitArray,
  size: Int,
  target: vector.Target,
  worst: Float,
  best: List(Scored),
) -> List(Scored) {
  case records {
    <<place:bytes-size(place_digits), vector:bytes-size(size), records:bits>> -> {
      let score = vector.similarity(vector, target)
      case score >. worst {
        True -> better(records, size, target, worst, [#(score, place), ..best])
        False -> better(records, size, target, worst, best)
      }
    }
    _ -> best
  }
}

/// 16 digits of a row's seq and 8 of a line, as `placed.sql` writes them.
const place_digits = 24

fn parse_place(digits: BitArray) -> Result(#(Int, Int), String) {
  case digits {
    <<seq:bytes-size(16), line:bytes-size(8)>> -> {
      use seq <- result.try(parse_digits(seq))
      use line <- result.map(parse_digits(line))
      #(seq, line)
    }
    _ -> Error(Nil)
  }
  |> result.replace_error("a page of vectors has a malformed place")
}

fn parse_digits(digits: BitArray) -> Result(Int, Nil) {
  bit_array.to_string(digits) |> result.try(int.parse)
}

/// Forgets the rows a rewind removed. A branch begins on its own when it is
/// asked, and finds the vectors of the rows it copied by their text.
pub fn follow(
  context: follow.Context,
  change: follow.Change,
) -> Result(Nil, String) {
  case change {
    follow.Truncated(session, keep_through) -> {
      use _ <- result.try(vectors_sql.cut_places(
        db: context.db,
        session:,
        seq: keep_through,
      ))
      vectors_sql.cut_progress(db: context.db, session:, seq: keep_through)
    }
    follow.Forked(..) | follow.WorktreeRemoved(..) | follow.WorktreeCreated ->
      Ok(Nil)
  }
}
