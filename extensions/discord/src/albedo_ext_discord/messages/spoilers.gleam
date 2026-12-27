//// Discord spoilers in text a session reads: each paired `||…||` and the text
//// between it becomes `[spoiler]`, before delivery and preview clipping. Escaped delimiters and delimiters that never pair
//// stay as written. The scan reads the message's segments once, so the cost
//// follows the message's length.

import gleam/list
import gleam/string

/// Stands in for a paired `||…||` and the text it hid.
const marker = "[spoiler]"

const pipe = "|"

const opener = "||"

/// Where the message has left the scan: outside a spoiler or inside one, how
/// many pipes it has read since the last other text, and the text it keeps
/// outside and inside the current spoiler.
type Scan {
  Scan(mode: Mode, pipes: Int, shown: List(String), hidden: List(String))
}

/// Whether a spoiler's delimiters are open.
type Mode {
  Outside
  Inside
}

/// `text` with each paired `||…||` replaced by `marker`, a pair holding
/// newlines included.
///
/// A `|` that an unescaped `\` precedes is literal, so `\||a||` hides nothing
/// and keeps its backslash. A `|` that never pairs stays as written, because
/// Discord shows that text too, and only hidden text is replaced. A run of
/// pipes holds one delimiter per pair of them, so `a||||b` keeps `b` and
/// `||a||||b||` hides both spoilers.
pub fn hide(text: String) -> String {
  text
  |> string.split(pipe)
  |> walk(Scan(Outside, 0, [], []))
}

/// The message's text between its pipes, one segment each: a pipe run is the
/// empty segments between two others.
fn walk(segments: List(String), state: Scan) -> String {
  case segments {
    [] -> finish(state)
    [segment] -> finish(keep(flush(state), segment))
    [segment, ..rest] -> {
      let state = case segment {
        "" -> state
        _ -> keep(flush(state), segment)
      }
      let state = case escapes_pipe(segment) {
        True -> keep(state, pipe)
        False -> Scan(..state, pipes: state.pipes + 1)
      }
      walk(rest, state)
    }
  }
}

/// One delimiter for each pair of pipes read, and the lone pipe of an odd run
/// left as written.
fn flush(state: Scan) -> Scan {
  let single = state.pipes % 2
  let state = toggle(Scan(..state, pipes: 0), state.pipes / 2)
  case single {
    0 -> state
    _ -> keep(state, pipe)
  }
}

/// Toggle the open spoiler once per delimiter in the run.
fn toggle(state: Scan, count: Int) -> Scan {
  case count {
    0 -> state
    _ ->
      case state.mode {
        Outside -> toggle(Scan(..state, mode: Inside, hidden: []), count - 1)
        Inside ->
          toggle(
            keep(Scan(..state, mode: Outside, hidden: []), marker),
            count - 1,
          )
      }
  }
}

fn keep(state: Scan, piece: String) -> Scan {
  case state.mode {
    Outside -> Scan(..state, shown: [piece, ..state.shown])
    Inside -> Scan(..state, hidden: [piece, ..state.hidden])
  }
}

fn finish(state: Scan) -> String {
  let Scan(mode:, shown:, hidden:, ..) = flush(state)
  let shown = string.concat(list.reverse(shown))
  case mode {
    Outside -> shown
    // An opener with no closer hid nothing, so the message keeps the text it
    // was written with.
    Inside -> shown <> opener <> string.concat(list.reverse(hidden))
  }
}

/// Whether the pipe after `segment` is escaped: its last backslash run ends on
/// an unpaired backslash, and each pair of them escapes the other.
fn escapes_pipe(segment: String) -> Bool {
  string.ends_with(segment, "\\") && trailing_backslashes(segment) % 2 == 1
}

fn trailing_backslashes(segment: String) -> Int {
  segment
  |> string.split("\\")
  |> list.drop(1)
  |> list.reverse
  |> count_empty(0)
}

fn count_empty(parts: List(String), count: Int) -> Int {
  case parts {
    ["", ..rest] -> count_empty(rest, count + 1)
    _ -> count
  }
}
