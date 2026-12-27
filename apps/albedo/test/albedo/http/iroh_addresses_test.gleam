//// The relay and web addresses a user saves go into every invitation and
//// into the companion's command line, and paired-app and computer names go
//// on screen. A relay the companion's URL parser refuses stops pairing until
//// it is changed, and a web address with user information, a fragment, or
//// plain HTTP off this computer sends invitations somewhere unexpected.
//// Generated URLs from a grammar (schemes, user information, hosts of
//// letters, digits, hex and octal-looking labels, out-of-range octets,
//// brackets, trailing dots, ports from -1 to 70000, paths, queries,
//// fragments, whitespace, control and non-ASCII characters) and arbitrary
//// strings run through the validators in `http_iroh`, which are pure.

import albedo/http/http_iroh
import albedo/http/iroh/iroh
import albedo/http/iroh/iroh_relay
import albedo/http/iroh/pairing
import albedo_property
import gleam/bit_array
import gleam/bytes_tree
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri
import mist
import qcheck

fn pick(values: List(String)) -> qcheck.Generator(String) {
  let assert [first, ..rest] = values
  qcheck.from_generators(qcheck.return(first), list.map(rest, qcheck.return))
}

fn label() -> qcheck.Generator(String) {
  pick([
    "example", "a", "relay-1", "ABC", "xn--e1a", "xn--0", "1", "0", "255", "256",
    "999", "1000", "08", "010", "00", "0x1", "0X", "0xg", "-a", "a-", "", "é",
    "a_b", "localhost",
  ])
}

fn host() -> qcheck.Generator(String) {
  qcheck.from_weighted_generators(
    #(
      6,
      qcheck.map2(
        qcheck.generic_list(label(), qcheck.bounded_int(1, 5)),
        pick(["", "", "."]),
        fn(labels, dot) { string.join(labels, ".") <> dot },
      ),
    ),
    [
      #(
        2,
        pick([
          "[::1]", "::1", "[::ffff:1.2.3.4]", "localhost", "127.0.0.1",
          "1.2.3.4", "1.2.3.4.", "300.1.1.1", "1.2.3", "1.2.3.4.5",
        ]),
      ),
    ],
  )
}

fn port() -> qcheck.Generator(String) {
  qcheck.from_weighted_generators(#(3, qcheck.return("")), [
    #(
      3,
      qcheck.map(qcheck.bounded_int(-1, 70_000), fn(port) {
        ":" <> int.to_string(port)
      }),
    ),
    #(1, pick([":0", ":1", ":65535", ":65536", ":", ":abc", ":0443"])),
  ])
}

fn noise() -> qcheck.Generator(String) {
  pick([" ", "\t", "\n", "\u{0}", "\u{7f}", "\u{85}", "é", "\u{202e}", "%"])
}

/// A URL from the grammar, sometimes with one stray character inserted.
fn url() -> qcheck.Generator(String) {
  use #(scheme, userinfo, host, port) <- qcheck.bind(qcheck.tuple4(
    pick(["https", "https", "http", "HTTPS", "ftp", ""]),
    pick(["", "", "", "u@", "u:p@", "@"]),
    host(),
    port(),
  ))
  use #(path, query, fragment) <- qcheck.bind(qcheck.tuple3(
    pick(["", "", "/", "/", "/x", "//", "/a/b", "/%2e"]),
    pick(["", "", "", "?", "?a=b"]),
    pick(["", "", "", "#", "#x"]),
  ))
  let url =
    scheme <> "://" <> userinfo <> host <> port <> path <> query <> fragment
  qcheck.from_weighted_generators(#(5, qcheck.return(url)), [
    #(
      1,
      qcheck.map2(
        qcheck.bounded_int(0, string.length(url)),
        noise(),
        fn(at, stray) {
          string.slice(url, 0, at)
          <> stray
          <> string.slice(url, at, string.length(url))
        },
      ),
    ),
    #(1, qcheck.string()),
  ])
}

fn digits(label: String) -> Bool {
  label != ""
  && string.to_graphemes(label) |> list.all(string.contains("0123456789", _))
}

/// Whether the companion's URL parser (WHATWG) reads `host` as an IPv4
/// address: its last label, ignoring one trailing dot, is all digits or a
/// `0x` hexadecimal number.
fn numeric(host: String) -> Bool {
  let labels = case list.reverse(string.split(host, ".")) {
    ["", ..rest] if rest != [] -> rest
    reversed -> reversed
  }
  case labels {
    [last, ..] ->
      digits(last)
      || case last {
        "0x" <> hex | "0X" <> hex ->
          string.to_graphemes(hex)
          |> list.all(string.contains("0123456789abcdefABCDEF", _))
        _ -> False
      }
    [] -> False
  }
}

/// Four decimal octets from 0 to 255, written without leading zeros, so
/// every reader takes it for the same address.
fn dotted_ipv4(host: String) -> Bool {
  let labels = case string.ends_with(host, ".") {
    True -> string.drop_end(host, 1)
    False -> host
  }
  let labels = string.split(labels, ".")
  list.length(labels) == 4
  && list.all(labels, fn(label) {
    digits(label)
    && { label == "0" || !string.starts_with(label, "0") }
    && case int.parse(label) {
      Ok(value) -> value <= 255
      Error(Nil) -> False
    }
  })
}

fn in_range(port: option.Option(Int)) -> Bool {
  case port {
    Some(port) -> port >= 1 && port <= 65_535
    None -> True
  }
}

pub fn an_accepted_relay_is_a_bare_https_origin_test() -> Nil {
  albedo_property.run(4000, url(), fn(value) {
    case pairing.relay_origin(value) {
      Error(Nil) -> Nil
      Ok(origin) -> {
        let assert Ok(given) = uri.parse(value) as value
        let assert Ok(parsed) = uri.parse(origin) as origin
        assert given.userinfo == None && given.fragment == None as value
        assert given.query == None as value
        assert parsed.scheme == Some("https") as value
        assert parsed.userinfo == None && parsed.query == None as value
        assert parsed.fragment == None && parsed.path == "/" as value
        assert in_range(parsed.port) as value
        assert string.ends_with(origin, "/") && !string.ends_with(origin, "//")
          as value
        assert pairing.relay_origin(origin) == Ok(origin) as value
        let assert Some(host) = parsed.host
        assert !numeric(host) || dotted_ipv4(host) as value
      }
    }
  })
}

pub fn an_accepted_web_address_is_https_or_loopback_http_test() -> Nil {
  albedo_property.run(4000, url(), fn(value) {
    case pairing.web_address(value) {
      Error(Nil) -> Nil
      Ok(accepted) -> {
        // The scheme and host come back in lower case, as the API spells
        // them, and nothing else changes.
        assert string.lowercase(accepted) == string.lowercase(value) as value
        let assert Ok(original) = uri.parse(value) as value
        let assert Ok(parsed) = uri.parse(accepted) as value
        assert parsed.path == original.path && parsed.query == original.query
          as value
        assert string.starts_with(accepted, "https://")
          || string.starts_with(accepted, "http://")
          as value
        let assert Some(written) = parsed.host as value
        assert written == string.lowercase(written) as value
        assert pairing.web_address(accepted) == Ok(accepted) as value
        let assert Some(host) = parsed.host as value
        let loopback =
          list.contains(["localhost", "127.0.0.1", "::1", "[::1]"], host)
        assert parsed.scheme == Some("https")
          || { parsed.scheme == Some("http") && loopback }
          as value
        assert parsed.userinfo == None && parsed.fragment == None as value
        assert in_range(parsed.port) as value
        assert loopback || !numeric(host) || dotted_ipv4(host) as value
      }
    }
  })
}

pub fn a_plain_host_is_a_name_or_a_dotted_ipv4_address_test() -> Nil {
  let generator =
    qcheck.from_generators(host(), [
      qcheck.string(),
      qcheck.map(url(), fn(u) { u }),
    ])
  albedo_property.run(4000, generator, fn(host) {
    case pairing.plain_host(host) {
      False -> Nil
      True -> {
        assert host != ""
          && !string.starts_with(host, ".")
          && !string.starts_with(host, "-")
          as host
        assert string.to_graphemes(host)
          |> list.all(string.contains(
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.",
            _,
          ))
          as host
        assert !numeric(host) || dotted_ipv4(host) as host
      }
    }
  })
}

pub fn the_default_addresses_are_accepted_test() -> Nil {
  assert pairing.relay_origin(pairing.default_relay)
    == Ok(pairing.default_relay)
  assert pairing.web_address(pairing.default_web_url)
    == Ok(pairing.default_web_url)
}

/// Hosts the companion's URL parser reads as a number and refuses, or reads
/// as another address than written.
pub fn hosts_the_companion_reads_as_numbers_are_refused_test() -> Nil {
  list.each(
    ["a.1.", "a.0x1", "example.0X", "1.2.3.08", "1.2.3.010", "01.2.3.4"],
    fn(host) {
      assert !pairing.plain_host(host) as host
      assert pairing.relay_origin("https://" <> host <> "/") == Error(Nil)
        as host
    },
  )
  assert pairing.plain_host("1.2.3.4.")
  assert pairing.plain_host("relay.example.")
}

// ---- Names ----

fn text() -> qcheck.Generator(String) {
  let char =
    qcheck.from_weighted_generators(
      #(
        4,
        qcheck.map(qcheck.codepoint(), fn(c) { string.from_utf_codepoints([c]) }),
      ),
      [
        #(
          2,
          pick([
            " ", "\t", "\n", "\r", "\u{0}", "\u{1f}", "\u{7f}", "\u{80}",
            "\u{9f}", "\u{a0}", "\u{85}", "\u{202e}", "\u{2066}", "\u{200b}",
            "\u{feff}", "\u{3000}", "é", "名", "🙂",
          ]),
        ),
        #(
          1,
          qcheck.map(qcheck.uniform_codepoint(), fn(c) {
            string.from_utf_codepoints([c])
          }),
        ),
      ],
    )
  qcheck.from_weighted_generators(
    #(
      5,
      qcheck.map(
        qcheck.generic_list(char, qcheck.bounded_int(0, 30)),
        string.concat,
      ),
    ),
    [
      #(
        1,
        qcheck.map(
          qcheck.generic_list(char, qcheck.bounded_int(70, 100)),
          string.concat,
        ),
      ),
      // Around the 80-byte limit: plain letters, then a few more characters.
      #(
        2,
        qcheck.map3(
          qcheck.bounded_int(74, 82),
          qcheck.generic_list(char, qcheck.bounded_int(0, 2)),
          qcheck.bool(),
          fn(length, tail, padded) {
            let name = string.repeat("a", length) <> string.concat(tail)
            case padded {
              True -> " " <> name <> "\n"
              False -> name
            }
          },
        ),
      ),
    ],
  )
}

fn control(point: Int) -> Bool {
  point < 32 || { point >= 127 && point <= 159 }
}

/// The rule for a paired app's name: trimmed, 1 to 80 UTF-8 bytes, and no
/// C0, DEL, or C1 control character. Other marks, bidirectional controls
/// among them, are allowed.
pub fn a_paired_app_name_follows_its_rule_test() -> Nil {
  albedo_property.run(4000, text(), fn(raw) {
    let trimmed = string.trim(raw)
    let points =
      string.to_utf_codepoints(trimmed) |> list.map(string.utf_codepoint_to_int)
    let fits =
      trimmed != ""
      && string.code_unit_size(trimmed) <= 80
      && !list.any(points, control)
    let expected = case fits {
      True -> Ok(trimmed)
      False -> Error(Nil)
    }
    assert http_iroh.browser_name(raw) == expected as string.inspect(raw)
  })
}

/// The settings form trims and measures a name before it lets one through,
/// and test/fixtures/pairing-browser-names.json holds the cases it is tested
/// on. The daemon must keep and refuse the same names, or the form blocks a
/// name the daemon takes or passes one it refuses.
pub fn a_paired_app_name_is_trimmed_as_the_settings_form_expects_test() -> Nil {
  let assert Ok(text) =
    read_file("../../test/fixtures/pairing-browser-names.json")
  let case_ = {
    use about <- decode.field("about", decode.string)
    use name <- decode.field("name", decode.string)
    use trimmed <- decode.field("trimmed", decode.string)
    use fits <- decode.field("fits", decode.bool)
    decode.success(#(about, name, trimmed, fits))
  }
  let assert Ok(cases) =
    json.parse(text, decode.at(["cases"], decode.list(case_)))
  list.each(cases, fn(case_) {
    let #(about, name, trimmed, fits) = case_
    let expected = case fits {
      True -> Ok(trimmed)
      False -> Error(Nil)
    }
    assert http_iroh.browser_name(name) == expected as about
  })
}

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(String, decode.Dynamic)

/// A companion reports its relay as `RelayUrl::to_string` writes it. Refusing
/// one of these at readiness would keep pairing from ever starting.
pub fn relays_as_the_companion_reports_them_are_accepted_unchanged_test() -> Nil {
  list.each(
    [
      pairing.default_relay, "https://relay.example.org/",
      "https://relay.example.org:8443/", "https://1.2.3.4/",
      "https://1.2.3.4:8443/", "https://aps1-1.relay.n0.iroh.link/",
      "https://localhost:3340/",
    ],
    fn(relay) {
      assert pairing.relay_origin(relay) == Ok(relay) as relay
    },
  )
}

/// Two spellings of one relay save as the same origin, so saving the relay
/// already in use is not taken for a move.
pub fn one_relay_has_one_saved_spelling_test() -> Nil {
  list.each(
    [
      "https://relay.example.org", "https://relay.example.org/",
      "https://relay.example.org:443", "https://RELAY.Example.ORG:443/",
    ],
    fn(typed) {
      assert pairing.relay_origin(typed) == Ok("https://relay.example.org/")
        as typed
    },
  )
}

// ---- One invitation's web address ----

type Outcome {
  /// The handler asked the pairing actor for an invitation.
  Asked(iroh.Message)
  Answered(response.Response(mist.ResponseData))
}

fn invite_request(web_url: String) -> request.Request(BitArray) {
  request.new()
  |> request.set_method(http.Post)
  |> request.set_header("content-type", "application/json")
  |> request.set_body(<<
    json.to_string(json.object([#("web_url", json.string(web_url))])):utf8,
  >>)
}

/// What the handler did first: asked the pairing actor or answered.
fn next_outcome(
  owner: process.Subject(iroh.Message),
  answered: process.Subject(response.Response(mist.ResponseData)),
) -> Outcome {
  process.new_selector()
  |> process.select_map(owner, Asked)
  |> process.select_map(answered, Answered)
  |> process.selector_receive_forever
}

fn unchosen() -> pairing.Addresses {
  pairing.Addresses(
    web_url: pairing.default_web_url,
    relay: pairing.default_relay,
    source: pairing.UnchosenRelay,
    default_relay: None,
  )
}

fn listing(addresses: pairing.Addresses, measures: Bool) -> iroh.Listing {
  iroh.Listing(True, [], addresses, measures)
}

fn body_json(reply: response.Response(mist.ResponseData)) -> String {
  let assert mist.Bytes(tree) = reply.body
  let assert Ok(text) = bit_array.to_string(bytes_tree.to_bit_array(tree))
  text
}

/// A new invitation replaces the open one, so a web address for one
/// invitation that the daemon would not save, or that the pairing helper's
/// parser (a browser's) refuses, is refused before the pairing actor is
/// asked: the open invitation stays redeemable. An accepted address is the
/// one the response names.
pub fn an_invitation_web_address_is_checked_before_the_invitation_test() -> Nil {
  albedo_property.run(1000, url(), fn(value) {
    let owner = process.new_subject()
    let answered = process.new_subject()
    let handler =
      process.spawn_unlinked(fn() {
        let operation =
          http_iroh.operation(http.Post, ["server", "iroh", "invitations"])
        process.send(
          answered,
          http_iroh.handle(operation, owner, iroh.Local, invite_request(value)),
        )
      })
    let outcome = next_outcome(owner, answered)
    let checked = case pairing.web_address(string.trim(value)) {
      Error(Nil) -> Error(iroh_relay.Refused)
      Ok(accepted) -> iroh_relay.check_web(accepted) |> result.replace(accepted)
    }
    case checked, outcome {
      Error(iroh_relay.Refused), Answered(reply) -> {
        assert reply.status == 400 as value
        assert string.contains(body_json(reply), "\"invalid_request\"") as value
      }
      Error(iroh_relay.Unavailable), Answered(reply) -> {
        assert reply.status == 503 as value
      }
      Ok(accepted), Asked(iroh.Invite(reply:, ..)) -> {
        process.send(
          reply,
          Ok(pairing.Invitation(
            code: string.repeat("A", 43),
            expires_at: 2_000_000_000,
            endpoint: pairing.Endpoint(
              string.repeat("a", 64),
              pairing.default_relay,
            ),
            web_url: pairing.default_web_url,
            name: "",
          )),
        )
        let assert Ok(reply) = process.receive(answered, 5000) as value
        assert reply.status == 201 as value
        let assert Ok(sent) =
          json.parse(body_json(reply), decode.at(["web_url"], decode.string))
          as value
        assert sent == accepted as value
      }
      Error(_), Asked(_) -> {
        process.kill(handler)
        panic as { "the actor was asked for " <> string.inspect(value) }
      }
      Ok(_), _ -> panic as { "refused " <> string.inspect(value) }
    }
  })
}

/// A web address must survive a link reader that decodes its path: a stray
/// `%` is refused, and a valid escape is kept as written.
pub fn a_web_address_with_a_stray_percent_is_refused_test() -> Nil {
  list.each(
    [
      "https://example.org/%",
      "https://example.org/%2",
      "https://example.org/%zz/a",
    ],
    fn(value) {
      assert pairing.web_address(value) == Error(Nil) as value
    },
  )
  list.each(
    ["https://example.org/a%2Fb", "https://example.org/%e2%82%ac"],
    fn(value) {
      assert pairing.web_address(value) == Ok(value) as value
    },
  )
}

// ---- A relay reset ----

fn configure_request(body: String, tag: String) -> request.Request(BitArray) {
  request.new()
  |> request.set_method(http.Patch)
  |> request.set_header("content-type", "application/merge-patch+json")
  |> request.set_header("if-match", tag)
  |> request.set_body(<<body:utf8>>)
}

/// A reset moves the relay to `ALBEDO_IROH_RELAY`, which nothing checked when
/// it was set. One the pairing helper refuses is refused before the change
/// reaches the pairing actor, so the working relay and the open invitation
/// stay. `xn--0.example` passes `relay_origin` and only the helper's parser
/// refuses it. Without a helper the reset cannot be checked and is refused
/// too.
pub fn a_reset_onto_a_relay_the_helper_refuses_changes_nothing_test() -> Nil {
  let addresses =
    pairing.Addresses(
      web_url: pairing.default_web_url,
      relay: "https://relay.example.org/",
      source: pairing.SavedRelay,
      default_relay: Some("https://xn--0.example/"),
    )
  assert pairing.relay_origin("https://xn--0.example/")
    == Ok("https://xn--0.example/")
  let owner = process.new_subject()
  let answered = process.new_subject()
  let operation = http_iroh.operation(http.Patch, ["server", "iroh"])
  process.spawn(fn() {
    process.send(
      answered,
      http_iroh.handle(
        operation,
        owner,
        iroh.Local,
        configure_request("{\"relay\":null}", pairing.addresses_tag(addresses)),
      ),
    )
  })
  let assert Ok(iroh.ListBrowsers(_, reply)) = process.receive(owner, 5000)
  process.send(reply, Ok(listing(addresses, False)))
  let assert Ok(reply) = process.receive(answered, 10_000)
  let expected = case iroh_relay.executable() {
    Ok(_) -> #(400, "iroh_relay_refused")
    Error(Nil) -> #(503, "iroh_unavailable")
  }
  let assert Ok(code) =
    json.parse(body_json(reply), decode.at(["code"], decode.string))
  assert #(reply.status, code) == expected
  // Long enough for a Configure the handler sent before answering.
  assert process.receive(owner, 100) == Error(Nil)
}

// ---- When the relays are measured ----

type Asks {
  /// An invitation request.
  Invites
  /// An address change, made from these addresses.
  Configures(body: String, from: pairing.Addresses, tag: String)
}

/// What reached the pairing actor after the listing, and how often the
/// handler measured.
type Measured {
  Measured(message: iroh.Message, measurements: Int)
  Refused(status: Int, measurements: Int)
}

fn measured_by(asks: Asks, answer: option.Option(String)) -> Measured {
  let owner = process.new_subject()
  let answered = process.new_subject()
  let measurements = process.new_subject()
  let nearest = fn() {
    process.send(measurements, Nil)
    answer
  }
  let #(operation, req, addresses) = case asks {
    Invites -> #(
      http_iroh.operation(http.Post, ["server", "iroh", "invitations"]),
      request.new()
        |> request.set_method(http.Post)
        |> request.set_header("content-type", "application/json")
        |> request.set_body(<<"{}":utf8>>),
      None,
    )
    Configures(body, from, tag) -> #(
      http_iroh.operation(http.Patch, ["server", "iroh"]),
      configure_request(body, tag),
      Some(from),
    )
  }
  let handler =
    process.spawn_unlinked(fn() {
      process.send(
        answered,
        http_iroh.handle_measuring(operation, owner, iroh.Local, req, nearest),
      )
    })
  // A change reads the addresses first; an invitation asks the actor at once.
  case addresses {
    Some(addresses) -> {
      let assert Ok(iroh.ListBrowsers(_, reply)) = process.receive(owner, 5000)
      process.send(reply, Ok(listing(addresses, False)))
    }
    None -> Nil
  }
  let outcome =
    process.new_selector()
    |> process.select_map(owner, Asked)
    |> process.select_map(answered, Answered)
    |> process.selector_receive(5000)
  process.kill(handler)
  let count = count(measurements, 0)
  case outcome {
    Ok(Asked(message)) -> Measured(message, count)
    Ok(Answered(reply)) -> Refused(reply.status, count)
    Error(Nil) -> panic as "the handler neither asked nor answered"
  }
}

fn count(subject: process.Subject(Nil), seen: Int) -> Int {
  case process.receive(subject, 0) {
    Ok(Nil) -> count(subject, seen + 1)
    Error(Nil) -> seen
  }
}

/// A request measures the relays, once, only for a relay reset with no
/// `ALBEDO_IROH_RELAY` to reset to. The measured relay, or `None` when
/// measuring failed, goes to the pairing actor with the request. A reset to
/// the environment's relay, a web address change, and a stale change measure
/// nothing. An invitation never measures here: the first invitation's
/// measurement belongs to the pairing actor, so a disable can cancel it.
pub fn the_relays_are_measured_only_when_a_choice_is_due_test() -> Nil {
  let euc1 = Some("https://euc1-1.relay.n0.iroh.link/")
  let environment =
    pairing.Addresses(
      ..unchosen(),
      source: pairing.EnvironmentRelay,
      default_relay: Some(pairing.default_relay),
    )
  let current = pairing.addresses_tag(unchosen())
  let assert Measured(iroh.Invite(..), 0) = measured_by(Invites, euc1)
  let assert Measured(iroh.Configure(relay: pairing.Remeasured(chosen), ..), 1) =
    measured_by(Configures("{\"relay\":null}", unchosen(), current), euc1)
  assert chosen == euc1
  let assert Measured(iroh.Configure(relay: pairing.Remeasured(None), ..), 1) =
    measured_by(Configures("{\"relay\":null}", unchosen(), current), None)
  let assert Measured(iroh.Configure(relay: pairing.Reset, ..), 0) =
    measured_by(
      Configures(
        "{\"relay\":null}",
        environment,
        pairing.addresses_tag(environment),
      ),
      euc1,
    )
  let assert Measured(iroh.Configure(relay: pairing.Keep, ..), 0) =
    measured_by(Configures("{\"web_url\":null}", unchosen(), current), euc1)
  let assert Refused(412, 0) =
    measured_by(Configures("{\"relay\":null}", unchosen(), "\"stale\""), euc1)
  Nil
}

// ---- The listing ----

/// The listing carries the daemon's own decision whether the next invitation
/// measures the relays, so clients need not infer it from other fields.
pub fn the_listing_says_whether_the_next_invitation_measures_test() -> Nil {
  list.each([True, False], fn(measures) {
    let owner = process.new_subject()
    let answered = process.new_subject()
    let _ =
      process.spawn_unlinked(fn() {
        let operation =
          http_iroh.operation(http.Get, ["server", "iroh", "browsers"])
        process.send(
          answered,
          http_iroh.handle(
            operation,
            owner,
            iroh.Local,
            request.set_body(request.new(), <<>>),
          ),
        )
      })
    let assert Ok(iroh.ListBrowsers(_, reply)) = process.receive(owner, 5000)
    process.send(reply, Ok(listing(unchosen(), measures)))
    let assert Ok(reply) = process.receive(answered, 5000)
    assert reply.status == 200
    let assert Ok(sent) =
      json.parse(body_json(reply), decode.at(["measures_relay"], decode.bool))
    assert sent == measures
  })
}

// ---- An invitation's expiry ----

/// Both invitation writers pack the expiry in 32 bits, and a new invitation
/// replaces the open one. A clock set far off reports no expiry, 0, rather
/// than one no client can write.
pub fn an_invitation_expiry_always_fits_32_bits_test() -> Nil {
  let seconds =
    qcheck.from_generators(qcheck.bounded_int(-10_000, 10_000_000_000), [
      qcheck.bounded_int(-400, 400),
      qcheck.bounded_int(pairing.max_expiry - 400, pairing.max_expiry + 400),
    ])
  albedo_property.run(4000, seconds, fn(now) {
    let expires_at = pairing.wire_expiry(now)
    let fits = now + pairing.invitation_seconds
    case fits >= 1 && fits <= pairing.max_expiry {
      True -> {
        assert expires_at == fits as int.to_string(now)
      }
      False -> {
        assert expires_at == 0 as int.to_string(now)
      }
    }
  })
}
