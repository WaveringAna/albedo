//// Which subscriptions a resource update reaches, and how its wake reads.

import albedo_ext_mcp/protocol/resources_wire
import albedo_property
import gleam/list
import gleam/string
import qcheck

/// A path of up to three segments, from an alphabet where one segment begins
/// another, so a string prefix that is not a path prefix comes up.
fn path() -> qcheck.Generator(List(String)) {
  qcheck.generic_list(
    elements_from: qcheck.from_generators(qcheck.return("a"), [
      qcheck.return("b"),
      qcheck.return("ab"),
    ]),
    length_from: qcheck.bounded_int(0, 3),
  )
}

fn uri(segments: List(String)) -> String {
  "file:///" <> string.join(segments, "/")
}

/// An update reaches a subscription exactly when the watched path is a
/// prefix of the updated one, segment by segment.
pub fn an_update_reaches_the_resource_and_the_ones_above_it_test() -> Nil {
  use #(watched, updated) <- albedo_property.run(
    300,
    qcheck.tuple2(path(), path()),
  )
  assert resources_wire.covers(uri(watched), uri(updated))
    == { list.take(updated, list.length(watched)) == watched }
}

pub fn a_wake_names_the_server_and_the_uri_on_its_first_line_test() -> Nil {
  assert resources_wire.render("fake", "file:///a \"b\"")
    == "[mcp:fake uri=\"file:///a \\\"b\\\"\"]\nresource updated"
}
