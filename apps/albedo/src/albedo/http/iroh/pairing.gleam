//// Pairing decisions over explicit values: whom an invitation admits, what a
//// revoke, rename, pause, connection, or address change saves, and whom a
//// forwarded request is authorized for.
////
//// Nothing here reads a clock, a file, the environment, or a process. The
//// actor in `albedo/http/iroh/iroh` supplies those values, calls these
//// functions, saves what they return, and performs the effects they ask for,
//// such as restarting the companion.

import albedo/platform/refusal.{type Refusal}
import albedo/records/storage/iroh_grants.{
  type Browser, type Grants, Browser, Grants,
}
import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_web/etag
import gleam/bool
import gleam/dict
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/uri

/// How long an invitation can be redeemed after it is issued.
pub const invitation_seconds = 300

/// The site an invitation link opens unless the user saved another.
pub const default_web_url = "https://app.albedo.sh"

/// The relay used when nothing else chose one, and when measuring the
/// candidates fails. The daemon owns this default and always names the relay
/// when it starts the helper. See `addresses` for the order.
pub const default_relay = "https://use1-1.relay.n0.iroh.link/"

/// The relays the daemon measures to choose one automatically: n0's four
/// public relays, in the spelling `relay_origin` writes. n0 runs and
/// rate-limits them; a user who needs more saves or sets their own relay.
pub const candidate_relays = [
  default_relay,
  "https://usw1-1.relay.n0.iroh.link/",
  "https://euc1-1.relay.n0.iroh.link/",
  "https://aps1-1.relay.n0.iroh.link/",
]

pub type Endpoint {
  Endpoint(id: String, relay: String)
}

pub type Invitation {
  /// `name` labels this computer in the app that opens the invitation. It is
  /// empty when the host name is not a plain label. `expires_at` is wall-clock
  /// seconds from `wire_expiry`, shown to the reader only, or 0 for none.
  Invitation(
    code: String,
    expires_at: Int,
    endpoint: Endpoint,
    web_url: String,
    name: String,
  )
}

/// The open invitation, which a redeem names by `code`. `deadline` is a
/// monotonic time in milliseconds and is the only expiry that is enforced. `redeemed_by` is the one signer the
/// invitation admitted. `name` labels the app it pairs when the user chose
/// one.
pub type Pending {
  Pending(
    code: String,
    deadline: Int,
    redeemed_by: Option(String),
    name: Option(String),
  )
}

/// What the decisions read and change: the saved grants and the open
/// invitation.
pub type State {
  State(grants: Grants, invitation: Option(Pending))
}

/// The addresses in effect: the web client an invitation opens and the relay
/// the companion registers with, with where that relay came from.
/// `default_relay` is where a reset relay goes when that is known: the
/// `ALBEDO_IROH_RELAY` value. It is `None` when a reset measures the
/// candidates again. The listing, the ETag, and the check of a reset all read
/// these values.
pub type Addresses {
  Addresses(
    web_url: String,
    relay: String,
    source: RelaySource,
    default_relay: Option(String),
  )
}

/// Where the relay in effect came from, in the order `addresses` reads them.
pub type RelaySource {
  /// The user saved it.
  SavedRelay
  /// `ALBEDO_IROH_RELAY` names it.
  EnvironmentRelay
  /// The daemon chose it: the closest candidate, or `default_relay` when
  /// measuring failed. It stays until the relay is reset, because a relay
  /// that moved would cut off every paired app.
  AutomaticRelay
  /// Nothing chose a relay yet, so `default_relay` is in effect. Turning
  /// pairing on with no app paired measures the candidates.
  UnchosenRelay
}

/// One address in a configure request. `Reset` returns it to the default.
/// `Remeasured` resets the relay to the automatic choice and saves the closest
/// candidate as that choice: `measured`, or `default_relay` when measuring
/// failed. A `Reset` of the relay keeps the saved automatic choice.
pub type Change {
  Keep
  Reset
  Set(String)
  Remeasured(measured: Option(String))
}

/// The largest expiry an invitation can carry: both writers pack it in 32
/// bits.
pub const max_expiry = 4_294_967_295

/// The wall-clock expiry an invitation issued at `now_s` reports, or 0, the
/// value for none, when it does not fit the invitation's 32 bits. A clock set
/// far off must not issue an invitation that no client can write, since a
/// new invitation replaces the open one. The expiry is shown to the reader
/// only; the deadline that is enforced is monotonic.
pub fn wire_expiry(now_s: Int) -> Int {
  let expires_at = now_s + invitation_seconds
  case expires_at >= 1 && expires_at <= max_expiry {
    True -> expires_at
    False -> 0
  }
}

/// The invitation with `code` issued at monotonic time `now_ms`, redeemable
/// until `invitation_seconds` later.
pub fn pending(code: String, name: Option(String), now_ms: Int) -> Pending {
  Pending(code, now_ms + invitation_seconds * 1000, None, name)
}

pub type Redemption {
  /// Save `state.grants`, then keep `state` in effect.
  Granted(State)
  /// The signer already redeemed this invitation. Nothing changes.
  AlreadyGranted
}

/// Redeem the open invitation for `signer`. The exact code, a monotonic `now_ms`
/// before the deadline, and a signer that was never revoked are checked first,
/// so a caller without the live code is told only that the invitation is not
/// usable. Then an invitation that admitted another signer is refused as
/// used. `now_s` is wall-clock seconds, recorded as the pairing time only.
pub fn redeem(
  state: State,
  code: String,
  signer: String,
  offered_name: String,
  now_ms: Int,
  now_s: Int,
) -> Result(Redemption, Refusal) {
  let State(grants:, invitation:) = state
  use pending <- result.try(option.to_result(
    invitation,
    refusal.IrohInvitationForbidden,
  ))
  let live =
    now_ms < pending.deadline
    && digest.secure_equal(<<code:utf8>>, <<pending.code:utf8>>)
    && !list.contains(grants.revoked, signer)
  use <- bool.guard(!live, Error(refusal.IrohInvitationForbidden))
  case pending.redeemed_by {
    Some(peer) if peer == signer -> Ok(AlreadyGranted)
    Some(_) -> Error(refusal.IrohInvitationUsed)
    None -> {
      let browser =
        redeemed_browser(
          grants.browsers,
          signer,
          pending.name,
          offered_name,
          now_s,
        )
      Ok(
        Granted(State(
          grants: Grants(
            ..grants,
            browsers: dict.insert(grants.browsers, signer, browser),
          ),
          invitation: Some(Pending(..pending, redeemed_by: Some(signer))),
        )),
      )
    }
  }
}

fn redeemed_browser(
  browsers: dict.Dict(String, Browser),
  signer: String,
  pending_name: Option(String),
  offered_name: String,
  now_s: Int,
) -> Browser {
  case dict.get(browsers, signer) {
    Ok(browser) ->
      Browser(
        ..browser,
        last_connected_at: int.max(now_s, browser.last_connected_at),
      )
    Error(_) -> {
      let label = case pending_name, offered_name {
        Some(label), _ -> label
        None, "Browser" -> "Browser " <> scalars.slice(signer, 0, 8)
        None, label -> label
      }
      Browser(signer, label, now_s, now_s)
    }
  }
}

/// The grant a forwarded request from `signer` runs under: refused unless the
/// signer is paired now.
pub fn authorized(grants: Grants, signer: String) -> Result(Browser, Refusal) {
  dict.get(grants.browsers, signer)
  |> result.replace_error(refusal.IrohBrowserForbidden)
}

/// The grants to save after `signer` completed a connection handshake at
/// wall-clock `now_s`, or `None` when nothing changes: the signer is not
/// paired, or its record is not older.
pub fn record_connection(
  grants: Grants,
  signer: String,
  now_s: Int,
) -> Option(Grants) {
  case dict.get(grants.browsers, signer) {
    Ok(browser) if now_s > browser.last_connected_at ->
      Some(
        Grants(
          ..grants,
          browsers: dict.insert(
            grants.browsers,
            signer,
            Browser(..browser, last_connected_at: now_s),
          ),
        ),
      )
    _ -> None
  }
}

/// The grants to save after revoking `signer`, which is never admitted again,
/// or `None` when it is not paired.
pub fn revoke(grants: Grants, signer: String) -> Option(Grants) {
  use <- bool.guard(when: !dict.has_key(grants.browsers, signer), return: None)
  Some(remove_signer(grants, signer))
}

/// A visiting signer has no local browser record. An explicit revoke on
/// this computer still prevents a peer from introducing it again.
pub fn remove_signer(grants: Grants, signer: String) -> Grants {
  Grants(..grants, browsers: dict.delete(grants.browsers, signer), revoked: [
    signer,
    ..grants.revoked
  ])
}

/// The grants to save after renaming a paired app: `Error` when `signer` is
/// not paired, `Ok(None)` when it already has that name.
pub fn rename(
  grants: Grants,
  signer: String,
  name: String,
) -> Result(Option(Grants), Nil) {
  case dict.get(grants.browsers, signer) {
    Error(_) -> Error(Nil)
    Ok(browser) if browser.name == name -> Ok(None)
    Ok(browser) ->
      Ok(Some(
        Grants(
          ..grants,
          browsers: dict.insert(
            grants.browsers,
            signer,
            Browser(..browser, name:),
          ),
        ),
      ))
  }
}

/// Whether turning pairing on now measures the candidate relays: pairing is
/// off, no relay is saved or set by `environment_relay`, no automatic choice
/// is saved yet, and no app is paired. A paired app reaches the relay in
/// effect, so a choice made with one paired keeps that relay.
pub fn measures(grants: Grants, environment_relay: String) -> Bool {
  !grants.enabled
  && grants.relay == None
  && environment_relay == ""
  && grants.automatic_relay == None
  && dict.is_empty(grants.browsers)
}

/// The grants to save when an invitation is requested, or `None` when
/// pairing is already on. When the automatic relay is about to come into
/// effect with no choice saved, the choice is saved with it: `measured`, the
/// closest candidate, when `measures` holds, and otherwise the relay in effect
/// now, `default_relay`. The caller measures only when `measures` holds, and
/// passes `None` when measuring failed.
pub fn enable(
  grants: Grants,
  environment_relay: String,
  measured: Option(String),
) -> Option(Grants) {
  use <- bool.guard(grants.enabled, None)
  let automatic_relay = case
    grants.automatic_relay,
    grants.relay,
    environment_relay
  {
    None, None, "" ->
      Some(case measures(grants, environment_relay) {
        True -> choice(measured)
        False -> default_relay
      })
    _, _, _ -> grants.automatic_relay
  }
  Some(Grants(..grants, enabled: True, automatic_relay:, mesh_paused: False))
}

/// The automatic choice to save for a measurement: the measured relay when
/// it is a candidate, else `default_relay`.
fn choice(measured: Option(String)) -> String {
  case measured {
    Some(relay) ->
      case list.contains(candidate_relays, relay) {
        True -> relay
        False -> default_relay
      }
    None -> default_relay
  }
}

/// Pausing keeps every grant and drops the open invitation. `None` when
/// pairing is already paused.
pub fn disable(state: State) -> Option(State) {
  use <- bool.guard(!state.grants.enabled && state.grants.mesh_paused, None)
  Some(State(Grants(..state.grants, enabled: False, mesh_paused: True), None))
}

/// The addresses in effect for `grants`. `environment_relay` is the value of
/// `ALBEDO_IROH_RELAY`, or empty. The relay in effect is the saved one, else
/// the environment's, else the saved automatic choice, else `default_relay`.
/// A relay is read in the spelling `relay_origin` writes, as the companion
/// reports it, so two spellings of one relay never read as a move. A relay
/// `relay_origin` refuses is kept as written, so the companion's start can
/// name it.
pub fn addresses(grants: Grants, environment_relay: String) -> Addresses {
  let #(relay, source) = case
    grants.relay,
    environment_relay,
    grants.automatic_relay
  {
    Some(saved), _, _ -> #(canonical_relay(saved), SavedRelay)
    None, "", Some(chosen) -> #(canonical_relay(chosen), AutomaticRelay)
    None, "", None -> #(default_relay, UnchosenRelay)
    None, environment, _ -> #(canonical_relay(environment), EnvironmentRelay)
  }
  Addresses(
    web_url: option.unwrap(grants.web_url, default_web_url),
    relay:,
    source:,
    default_relay: case environment_relay {
      "" -> None
      environment -> Some(canonical_relay(environment))
    },
  )
}

/// The name of `source` in the API and in the ETag.
fn source_name(source: RelaySource) -> String {
  case source {
    SavedRelay -> "saved"
    EnvironmentRelay -> "environment"
    AutomaticRelay -> "automatic"
    UnchosenRelay -> "unchosen"
  }
}

/// `relay` as `relay_origin` writes it, or unchanged when it is refused.
fn canonical_relay(relay: String) -> String {
  result.unwrap(relay_origin(relay), relay)
}

/// The validator a client sends back to change the addresses it read. It
/// covers where the relay came from and where a reset relay goes, so a client
/// that reviewed one reset target cannot reset onto another after the
/// environment changed.
pub fn addresses_tag(addresses: Addresses) -> String {
  etag.strong(
    addresses.web_url
    <> "\n"
    <> addresses.relay
    <> "\n"
    <> source_name(addresses.source)
    <> "\n"
    <> option.unwrap(addresses.default_relay, ""),
  )
}

pub type Reconfiguration {
  /// `state` is in effect once `save` is done; with `save` False nothing
  /// changed. `restart` asks for the companion to move to the new relay.
  Reconfiguration(state: State, addresses: Addresses, save: Bool, restart: Bool)
}

/// Apply an address change made from the addresses whose tag is `observed`.
/// A change from older addresses is refused. Browsers paired through the old
/// relay cannot find the companion on a new one, so while pairing is on, a
/// relay change restarts the companion and drops the open invitation.
pub fn configure(
  state: State,
  environment_relay: String,
  observed: String,
  web_url: Change,
  relay: Change,
) -> Result(Reconfiguration, Refusal) {
  let grants = state.grants
  let before = addresses(grants, environment_relay)
  use <- bool.guard(
    observed != addresses_tag(before),
    Error(refusal.IrohAddressesChanged),
  )
  let next =
    Grants(
      ..grants,
      web_url: changed(web_url, grants.web_url),
      relay: changed(relay, grants.relay),
      automatic_relay: case relay {
        Remeasured(measured) -> Some(choice(measured))
        Keep | Reset | Set(_) -> grants.automatic_relay
      },
    )
  let chosen = addresses(next, environment_relay)
  let save = next != grants
  let restart = save && next.enabled && chosen.relay != before.relay
  let state = case restart {
    True -> State(next, None)
    False -> State(..state, grants: next)
  }
  Ok(Reconfiguration(state:, addresses: chosen, save:, restart:))
}

fn changed(change: Change, saved: Option(String)) -> Option(String) {
  case change {
    Keep -> saved
    Reset | Remeasured(_) -> None
    Set(value) -> Some(value)
  }
}

/// Whether `value` may be saved as the web address invitations open: an HTTPS
/// URL on a `plain_host` or loopback host, or an HTTP URL on a loopback host,
/// with no user information or fragment, a port from 1 to 65535 when one
/// is given, and a `%` in the path only as the start of an escape such as
/// `%2F`. An accepted value is returned with its scheme and host in lower
/// case, as browsers read them and as the API spells the scheme.
pub fn web_address(value: String) -> Result(String, Nil) {
  case uri.parse(value) {
    Ok(uri.Uri(
      scheme: Some(scheme),
      host: Some(host),
      userinfo: None,
      port:,
      path:,
      fragment: None,
      ..,
    )) -> {
      let loopback = is_loopback_host(host)
      let reachable = case scheme {
        "https" -> plain_host(host) || loopback
        "http" -> loopback
        _ -> False
      }
      // A link reader that decodes the path, such as Go's, refuses a stray `%`.
      case reachable && in_range(port) && escaped(<<path:utf8>>) {
        True -> Ok(lowercase_origin(value))
        False -> Error(Nil)
      }
    }
    _ -> Error(Nil)
  }
}

fn is_loopback_host(host: String) -> Bool {
  case host {
    "localhost" | "127.0.0.1" | "::1" | "[::1]" -> True
    _ -> False
  }
}

/// Whether `value` may be saved as the relay: an HTTPS origin on a
/// `plain_host`, with no user information, path other than `/`, query, or
/// fragment, and a port from 1 to 65535 when one is given. The companion
/// accepts only that. Returns the origin written as `https://host[:port]/`.
pub fn relay_origin(value: String) -> Result(String, Nil) {
  case uri.parse(value) {
    Ok(uri.Uri(
      scheme: Some("https"),
      host: Some(host),
      userinfo: None,
      port:,
      path:,
      query: None,
      fragment: None,
    ))
      if path == "" || path == "/"
    ->
      case plain_host(host) && in_range(port) {
        // Written as the companion reports it: a lowercase host, no
        // trailing dot after an IPv4 address, and no default port. Two
        // spellings of one relay must not read as a move.
        True ->
          Ok(
            "https://"
            <> address_host(string.lowercase(host))
            <> case port {
              Some(443) | None -> ""
              Some(port) -> ":" <> int.to_string(port)
            }
            <> "/",
          )
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

/// Whether `host` is a DNS name or an IPv4 address that the companion's URL
/// parser (WHATWG) reads as written. That parser drops one trailing dot and
/// then reads the host as an IPv4 address when its last label is all digits
/// or a `0x` hexadecimal number, refusing it unless it is one, and reads a
/// label with a leading zero as octal. So such a host is accepted only as four
/// decimal octets from 0 to 255 without leading zeros. A relay the companion
/// refuses would stop pairing until changed. IPv6 literals are not accepted
/// here.
pub fn plain_host(host: String) -> Bool {
  let named = valid_host_characters(host)
  let labels = case list.reverse(string.split(host, ".")) {
    ["", ..rest] if rest != [] -> list.reverse(rest)
    _ -> string.split(host, ".")
  }

  let address = list.length(labels) == 4 && list.all(labels, ipv4_octet)
  case list.last(labels) {
    Ok(last) -> named && { !numeric_host_label(last) || address }
    Error(Nil) -> False
  }
}

fn ipv4_octet(label: String) -> Bool {
  decimal_label(label)
  && string.code_unit_size(label) <= 3
  && { label == "0" || !string.starts_with(label, "0") }
  && result.unwrap(int.parse(label), 256) <= 255
}

fn valid_host_characters(host: String) -> Bool {
  host != ""
  && !string.starts_with(host, ".")
  && !string.starts_with(host, "-")
  && all_in(host, fn(code) {
    code == 45
    || code == 46
    || is_digit(code)
    || { code >= 65 && code <= 90 }
    || { code >= 97 && code <= 122 }
  })
}

fn numeric_host_label(label: String) -> Bool {
  decimal_label(label)
  || case label {
    "0x" <> hex | "0X" <> hex ->
      all_in(hex, fn(code) {
        is_digit(code)
        || { code >= 65 && code <= 70 }
        || { code >= 97 && code <= 102 }
      })
    _ -> False
  }
}

fn decimal_label(label: String) -> Bool {
  label != "" && all_in(label, is_digit)
}

/// `value`, a URL with no user information, with its scheme and authority
/// (host and port) in lower case. The path and query keep their case.
fn lowercase_origin(value: String) -> String {
  case string.split_once(value, "://") {
    Ok(#(scheme, rest)) -> {
      let #(before_path, path) = case string.split_once(rest, "/") {
        Ok(#(before, after)) -> #(before, "/" <> after)
        Error(Nil) -> #(rest, "")
      }
      let #(authority, tail) = case string.split_once(before_path, "?") {
        Ok(#(authority, query)) -> #(authority, "?" <> query <> path)
        Error(Nil) -> #(before_path, path)
      }
      string.lowercase(scheme) <> "://" <> string.lowercase(authority) <> tail
    }
    Error(Nil) -> value
  }
}

/// Whether every `%` in `path` starts an escape of two hexadecimal digits.
fn escaped(path: BitArray) -> Bool {
  case path {
    <<>> -> True
    <<"%":utf8, high, low, rest:bits>> ->
      hex_digit(high) && hex_digit(low) && escaped(rest)
    <<"%":utf8, _:bits>> -> False
    <<_, rest:bits>> -> escaped(rest)
    _ -> False
  }
}

fn hex_digit(code: Int) -> Bool {
  is_digit(code)
  || { code >= 65 && code <= 70 }
  || { code >= 97 && code <= 102 }
}

/// `host`, accepted by `plain_host`, without the trailing dot that the
/// companion drops from an IPv4 address. A name keeps its dot.
fn address_host(host: String) -> String {
  case list.reverse(string.split(host, ".")) {
    ["", last, ..rest] if last != "" ->
      case all_in(last, is_digit) {
        True -> string.join(list.reverse([last, ..rest]), ".")
        False -> host
      }
    _ -> host
  }
}

fn all_in(text: String, allowed: fn(Int) -> Bool) -> Bool {
  list.all(string.to_utf_codepoints(text), fn(point) {
    allowed(string.utf_codepoint_to_int(point))
  })
}

fn is_digit(code: Int) -> Bool {
  code >= 48 && code <= 57
}

fn in_range(port: Option(Int)) -> Bool {
  case port {
    Some(port) -> port >= 1 && port <= 65_535
    None -> True
  }
}
