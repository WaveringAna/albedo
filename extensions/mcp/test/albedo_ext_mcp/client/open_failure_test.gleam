//// A failure's reason is what a user, a log and the model are shown, so it
//// must not repeat a value the server was sent, however the server wraps or
//// re-encodes it, nor any part of one, and must stay one bounded line. A
//// cheaper tier cannot see this: the reason is only ever built here.

import albedo_bytes/scalars
import albedo_ext_mcp/client/open_failure
import albedo_ext_mcp/protocol/progress
import albedo_property
import albedo_sdk/mcp_check
import gleam/list
import gleam/string
import gleam/uri
import qcheck

/// The characters secrets are drawn from. Neither the wrapping text, once
/// its escape codes are gone, nor "[redacted]" holds any of them in either
/// case, so any of them in a reason is part of a secret.
const alphabet = ["x", "y", "z", "X", "0", "1", "2", "7", "9", "+", "/"]

/// Two runs of at least two of `alphabet`, joined directly or by a tab or a
/// line break, which a reason shows as a space.
fn secret() -> qcheck.Generator(String) {
  let run = run(2, 12)
  let joint =
    qcheck.from_generators(qcheck.return(""), [
      qcheck.return("\t"),
      qcheck.return("\n"),
    ])
  qcheck.map3(run, joint, run, fn(left, joint, right) { left <> joint <> right })
}

/// What a server may put around or inside a secret: words, a line break,
/// colour codes, a terminal title, a long run that passes the 256-scalar
/// cut, and a run of escape codes that passes the 4,096 scalars read while
/// showing nothing.
fn wrapping() -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return("refused: "), [
    qcheck.return("bad token "),
    qcheck.return("\n"),
    qcheck.return("\u{1B}[4m"),
    qcheck.return("\u{1B}]title\u{07}"),
    qcheck.return("é"),
    qcheck.return(string.repeat("padding ", 40)),
    qcheck.return(string.repeat("\u{1B}[m", 700)),
  ])
}

/// A secret as a server may echo it: as sent, split by a colour code, in
/// upper case, or percent-encoded.
fn echoed(secret: String) -> qcheck.Generator(String) {
  qcheck.from_generators(qcheck.return(secret), [
    qcheck.return(
      string.drop_end(secret, 2)
      <> "\u{1B}[m"
      <> string.slice(secret, string.length(secret) - 2, 2),
    ),
    qcheck.return(string.uppercase(secret)),
    qcheck.return(uri.percent_encode(secret)),
  ])
}

/// A reason of wrapping and echoed secrets.
fn reason(secrets: List(String)) -> qcheck.Generator(String) {
  let piece = case secrets {
    [] -> wrapping()
    [first, ..rest] -> {
      let sent =
        qcheck.from_generators(
          qcheck.return(first),
          list.map(rest, qcheck.return),
        )
        |> qcheck.bind(echoed)
      qcheck.from_generators(wrapping(), [sent])
    }
  }
  qcheck.generic_list(piece, qcheck.bounded_int(0, 12))
  |> qcheck.map(string.concat)
}

pub fn a_reason_keeps_no_part_of_a_value_the_server_was_sent_test() -> Nil {
  let case_ =
    qcheck.generic_list(secret(), qcheck.bounded_int(1, 3))
    |> qcheck.bind(fn(secrets) {
      qcheck.map(reason(secrets), fn(reason) { #(secrets, reason) })
    })
  use #(secrets, reason) <- albedo_property.run(200, case_)
  let failure = open_failure.new(mcp_check.Refused, reason, secrets)
  assert failure.kind == mcp_check.Refused
  let shown = string.lowercase(failure.reason)
  assert !list.any(alphabet, fn(char) {
    string.contains(shown, string.lowercase(char))
  })
  assert scalars.length(failure.reason) <= progress.message_limit
  assert !string.contains(failure.reason, "\n")
  assert !string.contains(failure.reason, "\u{1B}")
}

/// Regression: shorter secrets inside one that reading cut grew into
/// "[redacted]" and pushed its start back under the tail that was dropped.
pub fn a_cut_secret_holding_a_shorter_one_leaves_nothing_test() -> Nil {
  let secret = "sk_live_1234_abcd_abcd_abcd_X"
  let reason = string.repeat("\u{1B}[0m", 1017) <> secret
  let failure = open_failure.new(mcp_check.Refused, reason, ["abcd", secret])
  assert !string.contains(failure.reason, "sk_live")
}

/// A long error with no secret in it keeps its words when a long value
/// was sent: only an end of what was read that begins a secret goes.
pub fn a_long_error_without_secrets_keeps_its_words_test() -> Nil {
  let reason = "the server said: " <> string.repeat("word ", 1000)
  let failure =
    open_failure.new(mcp_check.Refused, reason, [string.repeat("k", 5000)])
  assert string.starts_with(failure.reason, "the server said: word word")
}

/// Reading that stops where nothing begins a secret takes nothing away.
pub fn a_text_read_short_of_its_end_keeps_what_was_read_test() -> Nil {
  let reason = "the server said no" <> string.repeat("\u{1B}[m", 1400) <> "!"
  let failure = open_failure.new(mcp_check.Refused, reason, ["k-secret-value"])
  assert failure.reason == "the server said no"
}

/// A secret that holds another, or two that overlap, with reading stopping
/// inside the longer text: nothing of either is left.
pub fn secrets_cut_where_reading_stops_leave_nothing_test() -> Nil {
  let case_ = {
    use a <- qcheck.bind(run(4, 10))
    use b <- qcheck.bind(run(1, 6))
    use c <- qcheck.bind(run(4, 10))
    use nested <- qcheck.bind(qcheck.bool())
    let #(secrets, shown) = case nested {
      True -> #([a, a <> b <> a], a <> b <> a)
      False -> #([a <> b, b <> c], a <> b <> c)
    }
    use read <- qcheck.map(qcheck.bounded_int(1, scalars.length(shown) - 1))
    #(secrets, padding(progress.scanned - read) <> shown <> " and more")
  }
  use #(secrets, reason) <- albedo_property.run(200, case_)
  let failure = open_failure.new(mcp_check.Refused, reason, secrets)
  let shown = string.lowercase(failure.reason)
  assert !list.any(alphabet, fn(char) {
    string.contains(shown, string.lowercase(char))
  })
}

/// `count` scalars that show nothing of `alphabet`: escape codes, and "é"
/// for what three do not divide.
fn padding(count: Int) -> String {
  string.repeat("\u{1B}[m", count / 3) <> string.repeat("é", count % 3)
}

fn run(shortest: Int, longest: Int) -> qcheck.Generator(String) {
  let assert [first, ..rest] = alphabet
  qcheck.generic_string(
    qcheck.codepoint_from_strings(first, rest),
    qcheck.bounded_int(shortest, longest),
  )
}

/// Regression: escape codes that pass the 4,096 scalars read while showing
/// nothing cut a secret behind them in two, and its first half stayed.
pub fn a_secret_cut_where_reading_stops_leaves_nothing_test() -> Nil {
  let secret = "sk_live_abcdefgh12345678"
  let reason = string.repeat("\u{1B}[0m", 1020) <> secret
  let failure = open_failure.new(mcp_check.Refused, reason, [secret])
  assert !string.contains(failure.reason, "sk_live")
}

/// The cut to one line comes after the secrets go, so a secret across it
/// leaves nothing of its start.
pub fn a_secret_across_the_line_cut_leaves_nothing_test() -> Nil {
  let secret = "sk_live_0123456789"
  let reason = string.repeat("a", 250) <> secret
  let failure = open_failure.new(mcp_check.Refused, reason, [secret])
  assert !string.contains(failure.reason, "sk_")
}

/// Regression: a secret that begins a longer one, taken out first, left the
/// longer one's end behind.
pub fn a_longer_secret_goes_whole_test() -> Nil {
  let failure =
    open_failure.new(mcp_check.Refused, "bad token abcdefgh", [
      "abcd",
      "abcdefgh",
    ])
  assert failure.reason == "bad token [redacted]"
}

/// Copies of a secret that overlap go together, so neither leaves its end.
pub fn overlapping_copies_of_a_secret_go_whole_test() -> Nil {
  let failure = open_failure.new(mcp_check.Refused, "key xyxyxyx", ["xyxyx"])
  assert failure.reason == "key [redacted]"
}

/// A sent value that is part of "[redacted]" does not take apart the
/// placeholder another one left: every match goes in one pass.
pub fn a_secret_inside_the_placeholder_leaves_it_whole_test() -> Nil {
  let failure =
    open_failure.new(mcp_check.Refused, "bad token-secret acted", [
      "token-secret",
      "acted",
    ])
  assert failure.reason == "bad [redacted] [redacted]"
}

/// A value shorter than four bytes would take ordinary words out with it,
/// percent-encoded or not.
pub fn a_short_value_stays_test() -> Nil {
  let failure =
    open_failure.new(
      mcp_check.Unreachable,
      "the MCP server exited with status 1",
      ["1"],
    )
  assert failure.reason == "the MCP server exited with status 1"
  let failure =
    open_failure.new(mcp_check.Refused, "no file at a%2F here", ["a/"])
  assert failure.reason == "no file at a%2F here"
}

/// A server message that was nothing but escape codes leaves no dangling
/// colon, and a reason with nothing left says what kind of failure it was.
pub fn a_reason_with_nothing_left_still_says_why_test() -> Nil {
  let failure =
    open_failure.new(
      mcp_check.Refused,
      "the MCP server refused to initialize: \u{1B}[31m",
      [],
    )
  assert failure.reason == "the MCP server refused to initialize"
  let failure = open_failure.new(mcp_check.Refused, "\u{1B}[0m", [])
  assert failure.reason == "the MCP server refused the connection"
}
