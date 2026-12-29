//// Workspace locations: the spelling a client sends, the canonical key the
//// store keeps, and the forms the daemon refuses (robot-docs/workspaces.md,
//// "Locations"). A defect here gives one remote directory two keys, climbs
//// above `/`, or lets an ssh option through as a host or user. The parser is
//// pure, so every case runs here rather than as a session over HTTP.

import albedo_property
import albedo_sdk/location.{Local, Remote}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck.{type Generator}

/// A remote spelling built from parts whose canonical form the test knows.
type Spelled {
  Spelled(
    user: Option(String),
    host: String,
    bracketed: Bool,
    segments: List(String),
    trailing: Bool,
  )
}

pub fn remote_spellings_parse_to_their_canonical_key_test() -> Nil {
  use spelled <- albedo_property.run(400, spelled())
  let text = spell(spelled)
  let expected_path = canonical(spelled.segments)
  let assert Ok(Remote(user:, host:, path:) as parsed) = location.parse(text)
    as text
  assert user == spelled.user
  assert host == spelled.host
  assert path == expected_path
  // The stored key reads back as the same location, and is already canonical.
  let key = location.to_string(parsed)
  assert location.parse(key) == Ok(parsed)
  assert location.to_string(parsed) == key
  Nil
}

pub fn mesh_workspace_keeps_its_transport_and_pinned_machine_test() -> Nil {
  let target = "iroh://" <> string.repeat("ab", 32)
  let assert Ok(parsed) = location.parse(target <> "/a/../b c")
  assert parsed == Remote(None, target, "/b c")
  assert location.ssh_target(parsed) == Ok(target)
  assert location.to_string(parsed) == target <> "/b c"
  assert location.label(parsed, fn(_) { panic as "queried SSH for a mesh label" })
    == Some(target)
  let assert Error(_) = location.parse(target)
  Nil
}

pub fn local_paths_are_kept_verbatim_test() -> Nil {
  use path <- albedo_property.run(
    200,
    qcheck.map2(one_of(["/", "~", "~/"]), segments(), fn(start, parts) {
      start <> string.join(parts, "/")
    }),
  )
  assert location.parse(path) == Ok(Local(path))
}

/// Any text either parses to a location whose key reads back the same, or is
/// refused; neither crashes. A remote host or user never starts with an
/// option dash.
pub fn arbitrary_text_parses_to_a_stable_key_or_is_refused_test() -> Nil {
  use text <- albedo_property.run(
    1000,
    qcheck.from_generators(qcheck.string(), [
      qcheck.string_from(
        qcheck.codepoint_from_strings("a", [
          "-", "@", ":", "/", ".", "[", "]", "~", " ", "é", "1", "f",
        ]),
      ),
    ]),
  )
  case location.parse(text) {
    Error(_) -> Nil
    Ok(Local(path)) -> {
      assert path == text
      Nil
    }
    Ok(Remote(user:, host:, path:) as parsed) -> {
      assert string.starts_with(path, "/")
      assert !string.starts_with(host, "-")
      assert option.map(user, string.starts_with(_, "-")) != Some(True)
      assert location.parse(location.to_string(parsed)) == Ok(parsed)
      Nil
    }
  }
}

pub fn parent_segments_stop_at_the_root_test() -> Nil {
  assert location.parse("h:/../../one//two/.././")
    == Ok(Remote(None, "h", "/one"))
  assert location.parse("h:/one/../../") == Ok(Remote(None, "h", "/"))
}

pub fn unusable_locations_are_refused_test() -> Nil {
  list.each(
    [
      "", "h:proj", "h:", "h:~/proj", "-oProxyCommand=touch:/tmp", "-l@h:/srv",
      "iroh://alias/path", "iroh://user@host/path", "ssh://box/path",
      "relative/path", "dir/with:colon", "[zz]:/srv", "[::1]/srv", "us er@h:/x",
    ],
    fn(text) {
      let assert Error(_) = location.parse(text) as text
      Nil
    },
  )
}

fn spelled() -> Generator(Spelled) {
  use user <- qcheck.bind(qcheck.option_from(one_of(["mayer", "u1", "a.b-c"])))
  use #(host, bracketed) <- qcheck.bind(
    qcheck.from_generators(
      qcheck.map(one_of(["box", "h-1.example", "10.0.0.2"]), fn(h) {
        #(h, False)
      }),
      [
        qcheck.map(one_of(["::1", "fe80::2", "2001:db8::a"]), fn(h) {
          #(h, True)
        }),
      ],
    ),
  )
  use segments <- qcheck.bind(segments())
  use trailing <- qcheck.map(qcheck.bool())
  Spelled(user:, host:, bracketed:, segments:, trailing:)
}

/// Path segments from a small domain, so `.`, `..` and empty segments land
/// next to names and at the root often.
fn segments() -> Generator(List(String)) {
  qcheck.generic_list(
    one_of(["a", "b", "é", "..", ".", "", "c d"]),
    qcheck.bounded_int(0, 7),
  )
}

fn spell(spelled: Spelled) -> String {
  let host = case spelled.bracketed {
    True -> "[" <> spelled.host <> "]"
    False -> spelled.host
  }
  let user = case spelled.user {
    Some(user) -> user <> "@"
    None -> ""
  }
  let trailing = case spelled.trailing {
    True -> "/"
    False -> ""
  }
  user <> host <> ":/" <> string.join(spelled.segments, "/") <> trailing
}

/// The canonical path for segments under `/`: walk them left to right, a
/// name descends, `..` climbs unless already at the root, and `.` or empty
/// stays.
fn canonical(segments: List(String)) -> String {
  let names =
    list.fold(segments, [], fn(names, segment) {
      case segment, names {
        "", _ | ".", _ | "..", [] -> names
        "..", [_, ..above] -> above
        name, _ -> [name, ..names]
      }
    })
  "/" <> string.join(list.reverse(names), "/")
}

fn one_of(values: List(a)) -> Generator(a) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}
