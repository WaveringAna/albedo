//// The renderer's report lines, as the Erlang parser before it read them.
//// Snapcompact and image fitting both stop on a line this misreads, and a
//// failure's error quotes a bounded prefix of the renderer's output.

import albedo_clock
import albedo_ports
import albedo_ports/subprocess
import albedo_property
import albedo_sdk/renderer.{Blank, Image, Unparseable}
import gleam/bit_array
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/string
import qcheck

pub fn report_lines_test() -> Nil {
  assert renderer.parse_line(<<>>) == Blank
  assert renderer.parse_line(<<"image /tmp/a b/frame.png 10x20">>)
    == Image("/tmp/a b/frame.png", 10, 20)
  // An empty path is still a path token.
  assert renderer.parse_line(<<"image  5x5">>) == Image("", 5, 5)
  // A signed size is an integer, as `binary_to_integer/1` reads it.
  assert renderer.parse_line(<<"image p +3x4">>) == Image("p", 3, 4)
  assert renderer.parse_line(<<"image 10x20">>) == Unparseable
  assert renderer.parse_line(<<"image p 0x5">>) == Unparseable
  assert renderer.parse_line(<<"image p 3x4x5">>) == Unparseable
  assert renderer.parse_line(<<"image p 3by4">>) == Unparseable
  assert renderer.parse_line(<<"frame p 3x4">>) == Unparseable
  assert renderer.parse_line(<<"image p 3x4", 255>>) == Unparseable
}

/// A failed renderer's error quotes only the start of its output, decoded
/// with U+FFFD, however much ill-formed output the document made it echo.
pub fn a_failed_renderer_quotes_a_bounded_prefix_test() -> Nil {
  let assert Ok(sh) = subprocess.on_path("sh")
  use size <- albedo_property.run(8, qcheck.bounded_int(0, 200_000))
  let script =
    "head -c " <> int.to_string(size) <> " /dev/zero | tr '\\0' '\\377'; exit 3"
  assert renderer.run_port(sh, ["-c", script], 10_000)
    == Error(
      "renderer failed: " <> string.repeat("\u{FFFD}", int.min(size, 2048)),
    )
}

/// The collector keeps the start of a program's output up to its budget and
/// drops the rest as it arrives, saying whether it dropped any.
pub fn the_collector_keeps_only_its_budget_test() -> Nil {
  let assert Ok(sh) = subprocess.on_path("sh")
  let gen =
    qcheck.tuple2(qcheck.bounded_int(0, 300_000), qcheck.bounded_int(0, 70_000))
  use #(size, budget) <- albedo_property.run(10, gen)
  let script = "head -c " <> int.to_string(size) <> " /dev/zero | tr '\\0' 'a'"
  let kept = int.min(size, budget)
  assert renderer.collect(sh, ["-c", script], budget, 10_000)
    == renderer.Finished(0, <<string.repeat("a", kept):utf8>>, size > budget)
}

/// A render that succeeds with more output than it may report is refused,
/// since its report would be cut.
pub fn an_oversized_successful_report_is_refused_test() -> Nil {
  let assert Ok(sh) = subprocess.on_path("sh")
  let assert Error(_) =
    renderer.run_port(sh, ["-c", "head -c 5000000 /dev/zero"], 10_000)
  assert renderer.run_port(sh, ["-c", "printf 'image p 3x4\\n'"], 10_000)
    == Ok(<<"image p 3x4\n">>)
}

/// The deadline bounds the whole run: output that keeps arriving does not
/// extend it.
pub fn a_chatty_renderer_still_times_out_test() -> Nil {
  let assert Ok(sh) = subprocess.on_path("sh")
  let script = "while :; do printf a; sleep 0.05; done"
  assert renderer.collect(sh, ["-c", script], 100, 300) == renderer.Unfinished
}

/// Output already queued when the deadline passes is not taken: a program
/// that writes faster than the collector reads, then exits, is still
/// unfinished at its deadline.
pub fn queued_output_does_not_outlast_the_deadline_test() -> Nil {
  let assert Ok(sh) = subprocess.on_path("sh")
  let port = albedo_ports.open(sh, [albedo_ports.Args(["-c", "exec cat"])])
  list.each(list.repeat(Nil, 1000), fn(_) {
    send(process.self(), #(port, #(atom.create("data"), <<"a">>)))
  })
  send(process.self(), #(port, #(atom.create("exit_status"), 0)))
  assert renderer.collect_port(port, 100, albedo_clock.monotonic_ms())
    == renderer.Unfinished
}

/// Each chunk adds at most one part, holding only bytes that fit the
/// budget, so a program that keeps writing past it adds nothing more.
pub fn the_kept_output_stops_growing_at_its_budget_test() -> Nil {
  let gen =
    qcheck.tuple2(
      qcheck.list_from(qcheck.bounded_int(0, 40)),
      qcheck.bounded_int(0, 200),
    )
  use #(sizes, budget) <- albedo_property.run(200, gen)
  let chunks =
    list.index_map(sizes, fn(size, index) {
      bit_array.concat(list.repeat(<<{ index % 256 }>>, size))
    })
  let kept =
    list.fold(chunks, renderer.Kept([], 0, budget, False), renderer.keep)
  let whole = bit_array.concat(chunks)
  let total = bit_array.byte_size(whole)
  let assert Ok(start) = bit_array.slice(whole, 0, int.min(total, budget))
  assert bit_array.concat(list.reverse(kept.parts)) == start
  assert kept.overflowed == { total > budget }
  assert list.all(kept.parts, fn(part) { bit_array.byte_size(part) > 0 })
}

@external(erlang, "erlang", "send")
fn send(to: process.Pid, message: a) -> a
