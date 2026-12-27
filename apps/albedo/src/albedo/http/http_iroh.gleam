//// Pairing management for local callers, and the authenticated callbacks of
//// the `albedo-iroh` companion.

import albedo/http/iroh/iroh.{type Caller, type Ingress, type Message}
import albedo/http/iroh/iroh_relay
import albedo/http/iroh/pairing
import albedo/platform/refusal
import albedo/records/storage/iroh_grants
import albedo_bytes/scalars
import albedo_clock
import albedo_sdk/http_api
import albedo_wire
import albedo_wire/server as wire_server
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http.{type Method}
import gleam/http/request.{type Request}
import gleam/http/response.{type Response}
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import mist.{type ResponseData}

/// The most characters a web address or relay may have, as `IrohWebUrl` and
/// `IrohRelay` in the OpenAPI document state.
const address_chars = 512

/// The most UTF-8 bytes a paired app's name may have, as `IrohBrowserName` in
/// the OpenAPI document states.
const name_bytes = 80

pub const signer_header = "x-albedo-iroh-signer"

/// Names the companion's stream that carries a forwarded request.
const stream_header = "x-albedo-iroh-stream"

/// Names the relay the forwarded request's connection came through.
const relay_header = "x-albedo-iroh-relay"

fn bearer(req: Request(body)) -> String {
  http_api.bearer(req) |> result.unwrap("")
}

pub opaque type Operation {
  Invite
  ListBrowsers
  RenameBrowser(id: String)
  RevokeBrowser(id: String)
  BrowserConnected(id: String)
  Disable
  Configure
  PrepareMove
  ConfirmMove(token: String)
  CompanionReady
  Redeem
  CheckBrowser(id: String)
  Delivered(stream: String)
  Unknown
}

pub fn operation(method: Method, path: List(String)) -> Operation {
  case router.route(http.method_to_string(method), path) {
    Ok(router.CreatePairingInvitation) -> Invite
    Ok(router.ListPairedBrowsers) -> ListBrowsers
    Ok(router.RenamePairedBrowser(id)) -> RenameBrowser(id)
    Ok(router.RecordPairedBrowserConnection(id)) -> BrowserConnected(id)
    Ok(router.RevokePairedBrowser(id)) -> RevokeBrowser(id)
    Ok(router.DisablePairing) -> Disable
    Ok(router.ConfigurePairing) -> Configure
    Ok(router.PreparePairingRelayMove) -> PrepareMove
    Ok(router.ConfirmPairingRelayMove(token)) -> ConfirmMove(token)
    Ok(router.RegisterIrohCompanion) -> CompanionReady
    Ok(router.RedeemPairingInvitation) -> Redeem
    Ok(router.CheckPairedBrowser(id)) -> CheckBrowser(id)
    Ok(router.ConfirmIrohDelivery(stream)) -> Delivered(stream)
    _ -> Unknown
  }
}

pub fn forbidden() -> Response(ResponseData) {
  ingress_failure(refusal.IrohBrowserForbidden)
}

/// Admits a request to `/server/iroh`. A companion callback must carry the
/// credential the pairing actor last published, so a wrong one is refused
/// here, without waiting behind the actor's grant writes. The actor checks
/// the credential again when it handles the callback.
pub fn preauthorize(
  operation: Operation,
  ingress: Ingress,
  req: Request(body),
  daemon_bearer: Bool,
) -> Result(Bool, Response(ResponseData)) {
  case operation {
    CompanionReady | Redeem | CheckBrowser(_) | BrowserConnected(_) ->
      case iroh.current(ingress, bearer(req)) {
        True -> Ok(True)
        False -> Error(ingress_failure(refusal.IrohAuthenticationRequired))
      }
    // Only a retiring companion sends this, and its credential no longer
    // authenticates.
    Delivered(_) ->
      case iroh.retiring(ingress, bearer(req)) {
        True -> Ok(True)
        False -> Error(ingress_failure(refusal.IrohAuthenticationRequired))
      }
    Invite
    | ListBrowsers
    | RenameBrowser(_)
    | RevokeBrowser(_)
    | Disable
    | Configure
    | PrepareMove
    | ConfirmMove(_)
    | Unknown -> Ok(daemon_bearer)
  }
}

/// Admits a request that the companion forwarded for a paired app, and
/// returns the caller that pairing management checks again before it applies
/// an operation. An admitted request is handled like one from the web
/// gateway, so a paired app can call every route the gateway page can. Under
/// `/server/iroh` it reaches the management operations and never the
/// companion's own callbacks.
pub fn forwarded(
  owner: Subject(Message),
  ingress: Ingress,
  req: Request(body),
  path: List(String),
  signer: String,
) -> Result(Caller, Response(ResponseData)) {
  use <- bool.guard(
    !endpoint_id(signer) || !paired_route(req.method, path),
    Error(forbidden()),
  )
  let credential = bearer(req)
  use <- bool.guard(
    !iroh.current(ingress, credential),
    Error(ingress_failure(refusal.IrohAuthenticationRequired)),
  )
  let stream = request.get_header(req, stream_header) |> result.unwrap("")
  let relay = request.get_header(req, relay_header) |> result.unwrap("")
  iroh.call(owner, iroh.Authorize(credential, signer, _))
  |> result.replace(iroh.Paired(signer:, credential:, stream:, relay:))
  |> result.map_error(ingress_failure)
}

/// Whether a paired app may ask for this route. Only the companion's
/// callbacks and unknown shapes under `/server/iroh` are refused.
pub fn paired_route(method: Method, path: List(String)) -> Bool {
  case path {
    ["server", "iroh", ..] ->
      case operation(method, path) {
        Invite
        | ListBrowsers
        | RenameBrowser(_)
        | RevokeBrowser(_)
        | Disable
        | Configure
        | PrepareMove
        | ConfirmMove(_) -> True
        CompanionReady
        | Redeem
        | CheckBrowser(_)
        | BrowserConnected(_)
        | Delivered(_)
        | Unknown -> False
      }
    _ -> True
  }
}

/// Handles an admitted pairing request. `caller` is `iroh.Local` for the
/// daemon's own clients and the caller `forwarded` returned for a paired app.
pub fn handle(
  operation: Operation,
  owner: Subject(Message),
  caller: Caller,
  req: Request(BitArray),
) -> Response(ResponseData) {
  handle_measuring(operation, owner, caller, req, fn() {
    option.from_result(iroh_relay.nearest())
  })
}

/// `handle`, with `nearest` measuring the candidate relays. It runs in the
/// request's own process, only when a relay reset chooses again. It returns
/// the closest candidate, or `None` when it could not measure. The first
/// invitation's measurement belongs to the pairing actor.
pub fn handle_measuring(
  operation: Operation,
  owner: Subject(Message),
  caller: Caller,
  req: Request(BitArray),
  nearest: fn() -> option.Option(String),
) -> Response(ResponseData) {
  let outcome = case operation {
    Invite -> invite_browser(owner, caller, req)
    ListBrowsers -> browser_listing(owner, caller, req)
    Configure -> configure_pairing(owner, caller, req, nearest)
    PrepareMove -> prepare_relay_move(owner, caller, req, nearest)
    ConfirmMove(token) -> {
      use _ <- result.try(paired_only(caller))
      use _ <- result.try(http_api.empty_body(req))
      use <- bool.guard(
        string.code_unit_size(token) > 64,
        Error(refusal.failure(refusal.IrohMoveNotFound)),
      )
      use addresses <- result.try(
        call(owner, iroh.ConfirmMove(caller, token, _)),
      )
      Ok(addresses_reply(addresses))
    }
    RenameBrowser(id) -> rename_browser(owner, caller, req, id)
    BrowserConnected(id) -> {
      use _ <- result.try(http_api.empty_body(req))
      use _ <- result.try(validate_id(id))
      use _ <- result.try(call(owner, iroh.Connected(bearer(req), id, _)))
      Ok(http_api.no_content())
    }
    RevokeBrowser(id) -> {
      use _ <- result.try(http_api.empty_body(req))
      use _ <- result.try(validate_id(id))
      use _ <- result.try(call(owner, iroh.Revoke(caller, id, _)))
      Ok(http_api.no_content())
    }
    Disable -> {
      use _ <- result.try(http_api.empty_body(req))
      use _ <- result.try(call(owner, iroh.Disable(caller, _)))
      Ok(http_api.no_content())
    }
    Delivered(stream) -> {
      use _ <- result.try(http_api.empty_body(req))
      use _ <- result.try(call(owner, iroh.Delivered(bearer(req), stream, _)))
      Ok(http_api.no_content())
    }
    CompanionReady -> {
      use submitted <- result.try(http_api.schema_body(
        req,
        wire_server.iroh_endpoint_decoder(),
      ))
      // The relay goes into invitations, whose reader accepts only an origin,
      // in the spelling the pairing addresses use, which clients compare with.
      use origin <- result.try(
        pairing.relay_origin(submitted.relay)
        |> result.replace_error(http_api.invalid(
          "request fields have invalid values",
        )),
      )
      let endpoint = pairing.Endpoint(submitted.endpoint_id, origin)
      use _ <- result.try(call(owner, iroh.Ready(bearer(req), endpoint, _)))
      Ok(http_api.no_content())
    }
    Redeem -> {
      use submitted <- result.try(http_api.schema_body(
        req,
        wire_server.iroh_redemption_decoder(),
      ))
      use name <- result.try(require_browser_name(submitted.name))
      use _ <- result.try(
        call(owner, iroh.Redeem(
          bearer(req),
          submitted.code,
          submitted.signer_id,
          name,
          _,
        )),
      )
      Ok(http_api.no_content())
    }
    CheckBrowser(id) -> {
      use _ <- result.try(http_api.empty_body(req))
      use _ <- result.try(validate_id(id))
      use _ <- result.try(call(owner, iroh.Authorize(bearer(req), id, _)))
      Ok(http_api.no_content())
    }
    Unknown ->
      Error(refusal.failure(refusal.RouteNotFound("pairing route not found")))
  }
  case outcome {
    Ok(reply) -> reply
    Error(reason) -> http_api.fail(reason)
  }
}

fn invite_browser(
  owner: Subject(Message),
  caller: Caller,
  req: Request(BitArray),
) -> Result(Response(ResponseData), http_api.Failure) {
  // The invitation's deadline counts from here, so it covers the web
  // address check below.
  let started = albedo_clock.monotonic_ms()
  use submitted <- result.try(http_api.schema_body(
    req,
    with_normalized_urls(["web_url"], wire_server.iroh_invite_request_decoder()),
  ))
  use name <- result.try(case submitted.name {
    None -> Ok(None)
    Some(raw) -> require_browser_name(raw) |> result.map(Some)
  })
  // A web address for this invitation only. It is checked before the
  // invitation is made, because a new invitation replaces the open one.
  use web_url <- result.try(case submitted.web_url {
    None -> Ok(None)
    Some(value) ->
      web_policy(value)
      |> result.try(helper_web_address)
      |> result.map(Some)
  })
  use invite <- result.try(
    iroh.invite(owner, caller, name, started)
    |> result.map_error(refusal.failure),
  )
  Ok(http_api.reply(
    201,
    wire_server.encode_iroh_invitation(wire_server.IrohInvitation(
      code: invite.code,
      endpoint_id: invite.endpoint.id,
      relay: invite.endpoint.relay,
      web_url: option.unwrap(web_url, invite.web_url),
      name: case invite.name {
        "" -> None
        name -> Some(name)
      },
      expires_at: invite.expires_at,
    )),
  ))
}

fn browser_listing(
  owner: Subject(Message),
  caller: Caller,
  req: Request(BitArray),
) -> Result(Response(ResponseData), http_api.Failure) {
  use _ <- result.try(http_api.empty_body(req))
  use listing <- result.try(call(owner, iroh.ListBrowsers(caller, _)))
  Ok(
    http_api.reply(
      200,
      wire_server.encode_iroh_browsers(wire_server.IrohBrowsers(
        web_url: listing.addresses.web_url,
        relay: listing.addresses.relay,
        relay_source: wire_relay_source(listing.addresses.source),
        default_relay: listing.addresses.default_relay,
        enabled: listing.enabled,
        measures_relay: listing.measures,
        browsers: list.map(listing.browsers, fn(browser: iroh_grants.Browser) {
          wire_server.IrohBrowser(
            id: browser.id,
            name: browser.name,
            paired_at: browser.paired_at,
            last_connected_at: browser.last_connected_at,
          )
        }),
      )),
    )
    |> response.set_header("etag", pairing.addresses_tag(listing.addresses)),
  )
}

fn configure_pairing(
  owner: Subject(Message),
  caller: Caller,
  req: Request(BitArray),
  nearest: fn() -> option.Option(String),
) -> Result(Response(ResponseData), http_api.Failure) {
  use submitted <- result.try(http_api.schema_body(
    req,
    with_normalized_urls(
      ["web_url", "relay"],
      wire_server.iroh_address_patch_decoder(),
    ),
  ))
  let web_url = patch_change(submitted.web_url)
  let relay = patch_change(submitted.relay)
  use web_url <- result.try(case web_url {
    pairing.Set(value) -> web_policy(value) |> result.map(pairing.Set)
    pairing.Keep | pairing.Reset | pairing.Remeasured(_) -> Ok(web_url)
  })
  use #(observed, relay) <- result.try(relay_request(
    owner,
    caller,
    http_api.decode_headers(req, params.decode_configure_pairing_headers)
      |> result.map(fn(headers) { headers.if_match }),
    relay,
    nearest,
  ))
  use web_url <- result.try(case web_url {
    pairing.Set(value) -> helper_web_address(value) |> result.map(pairing.Set)
    pairing.Keep | pairing.Reset | pairing.Remeasured(_) -> Ok(web_url)
  })
  use addresses <- result.try(
    call(owner, iroh.Configure(caller, observed, web_url, relay, _)),
  )
  Ok(addresses_reply(addresses))
}

fn prepare_relay_move(
  owner: Subject(Message),
  caller: Caller,
  req: Request(BitArray),
  nearest: fn() -> option.Option(String),
) -> Result(Response(ResponseData), http_api.Failure) {
  use _ <- result.try(paired_only(caller))
  use submitted <- result.try(http_api.schema_body(
    req,
    with_normalized_urls(["relay"], wire_server.iroh_move_request_decoder()),
  ))
  let relay = case submitted.relay {
    Some(value) -> pairing.Set(value)
    None -> pairing.Reset
  }
  use #(observed, relay) <- result.try(relay_request(
    owner,
    caller,
    http_api.decode_headers(
      req,
      params.decode_prepare_pairing_relay_move_headers,
    )
      |> result.map(fn(headers) { headers.if_match }),
    relay,
    nearest,
  ))
  use moving <- result.try(
    iroh.prepare_move(owner, caller, observed, relay)
    |> result.map_error(refusal.failure),
  )
  case moving {
    iroh.Moved(addresses) -> Ok(addresses_reply(addresses))
    iroh.Prepared(token:, relay:, expires_in:) ->
      Ok(http_api.reply(
        202,
        wire_server.encode_iroh_move(wire_server.IrohMove(
          move: token,
          relay:,
          expires_in:,
        )),
      ))
  }
}

fn rename_browser(
  owner: Subject(Message),
  caller: Caller,
  req: Request(BitArray),
  id: String,
) -> Result(Response(ResponseData), http_api.Failure) {
  use _ <- result.try(validate_id(id))
  use submitted <- result.try(http_api.schema_body(
    req,
    wire_server.iroh_rename_request_decoder(),
  ))
  use name <- result.try(require_browser_name(submitted.name))
  use found <- result.try(call(owner, iroh.Rename(caller, id, name, _)))
  case found {
    True -> Ok(http_api.no_content())
    False -> Error(refusal.failure(refusal.IrohBrowserNotFound))
  }
}

fn call(
  owner: Subject(Message),
  message: fn(Subject(Result(value, refusal.Refusal))) -> Message,
) -> Result(value, http_api.Failure) {
  iroh.call(owner, message) |> result.map_error(refusal.failure)
}

/// A staged relay move proves a paired app's own new connection, so only a
/// paired app can ask for one. The computer changes the relay at once.
fn paired_only(caller: Caller) -> Result(Nil, http_api.Failure) {
  case caller {
    iroh.Paired(..) -> Ok(Nil)
    iroh.Local ->
      Error(http_api.invalid(
        "Only a paired app moves the relay this way. Change it with PATCH /server/iroh.",
      ))
  }
}

fn ingress_failure(reason: refusal.Refusal) -> Response(ResponseData) {
  let reply =
    http_api.fail(refusal.failure(reason))
    |> response.set_header("connection", "close")
  case reason {
    refusal.IrohAuthenticationRequired ->
      response.set_header(reply, "www-authenticate", "Bearer")
    _ -> reply
  }
}

@internal
pub fn endpoint_id(value: String) -> Bool {
  string.code_unit_size(value) == 64
  && string.lowercase(value) == value
  && result.is_ok(bit_array.base16_decode(value))
}

fn validate_id(id: String) -> Result(Nil, http_api.Failure) {
  use <- bool.guard(when: endpoint_id(id), return: Ok(Nil))
  Error(http_api.invalid(
    "invalid browser ID; use the full ID from albedo pair list",
  ))
}

/// The addresses in effect, tagged for the next change's `If-Match`.
fn addresses_reply(addresses: pairing.Addresses) -> Response(ResponseData) {
  http_api.reply(
    200,
    wire_server.encode_iroh_addresses(wire_server.IrohAddresses(
      web_url: addresses.web_url,
      relay: addresses.relay,
      relay_source: wire_relay_source(addresses.source),
    )),
  )
  |> response.set_header("etag", pairing.addresses_tag(addresses))
}

fn wire_relay_source(
  source: pairing.RelaySource,
) -> wire_server.IrohRelaySource {
  case source {
    pairing.SavedRelay -> wire_server.IrohRelaySourceSaved
    pairing.EnvironmentRelay -> wire_server.IrohRelaySourceEnvironment
    pairing.AutomaticRelay -> wire_server.IrohRelaySourceAutomatic
    pairing.UnchosenRelay -> wire_server.IrohRelaySourceUnchosen
  }
}

/// JSON null returns an address to its default.
fn patch_change(value: albedo_wire.Patch(String)) -> pairing.Change {
  case value {
    albedo_wire.Keep -> pairing.Keep
    albedo_wire.Clear -> pairing.Reset
    albedo_wire.Set(address) -> pairing.Set(address)
  }
}

/// Clients may send mixed-case URL schemes or surrounding whitespace before
/// `pairing.web_address` / `pairing.relay_origin` canonicalise them. Normalise
/// only those spellings within the 512-character limit so the generated schema
/// patterns (`^https?://`, `^https://`) accept the same valid inputs.
fn with_normalized_urls(
  keys: List(String),
  decoder: decode.Decoder(a),
) -> decode.Decoder(a) {
  use raw <- decode.then(decode.dynamic)
  let normalized = case
    decode.run(raw, decode.dict(decode.string, decode.dynamic))
  {
    Ok(fields) ->
      dict.map_values(fields, fn(key, value) {
        case list.contains(keys, key), decode.run(value, decode.string) {
          True, Ok(text) -> dynamic.string(normalize_url_prefix(text))
          _, _ -> value
        }
      })
      |> dict.to_list
      |> list.map(fn(entry) { #(dynamic.string(entry.0), entry.1) })
      |> dynamic.properties
    Error(_) -> raw
  }
  case decode.run(normalized, decoder) {
    Ok(value) -> decode.success(value)
    Error(_) -> decoder
  }
}

fn normalize_url_prefix(raw: String) -> String {
  use <- bool.guard(scalars.length(raw) > address_chars, raw)
  let trimmed = string.trim(raw)
  case string.split_once(trimmed, "://") {
    Ok(#(scheme, rest)) -> string.lowercase(scheme) <> "://" <> rest
    Error(Nil) -> trimmed
  }
}

/// The `If-Match` tag of a request that changes the relay, and the change
/// as the helper writes it. A stale request is refused before the helper is
/// asked about the relay, and a reset is checked against its target. A reset
/// with no `ALBEDO_IROH_RELAY` measures the candidate relays here, and becomes
/// `Remeasured`. The actor compares the tag again when it applies the change,
/// because another change can land while the helper answers.
fn relay_request(
  owner: Subject(Message),
  caller: Caller,
  validator: Result(String, http_api.Failure),
  relay: pairing.Change,
  nearest: fn() -> option.Option(String),
) -> Result(#(String, pairing.Change), http_api.Failure) {
  use relay <- result.try(case relay {
    pairing.Set(value) ->
      pairing.relay_origin(value)
      |> result.map(pairing.Set)
      |> result.replace_error(http_api.invalid(
        "The relay must be an HTTPS origin such as https://relay.example.org, with nothing after the host and port.",
      ))
    pairing.Keep | pairing.Reset | pairing.Remeasured(_) -> Ok(relay)
  })
  use observed <- result.try(
    validator
    |> result.map_error(fn(failure) {
      case failure.status {
        428 -> refusal.failure(refusal.IrohPreconditionRequired)
        _ -> failure
      }
    }),
  )
  use listing <- result.try(call(owner, iroh.ListBrowsers(caller, _)))
  use <- bool.guard(
    observed != pairing.addresses_tag(listing.addresses),
    Error(refusal.failure(refusal.IrohAddressesChanged)),
  )
  helper_checked(relay, listing.addresses.default_relay, nearest)
  |> result.map(fn(relay) { #(observed, relay) })
}

const web_address_problem =
  "The web address must use HTTPS, or HTTP on this computer such as http://localhost:8080."

/// A relay the daemon accepts goes to the pairing helper's own parser before
/// it is saved, in the spelling the helper writes it. A reset is checked the
/// same way against `reset_target`, the `ALBEDO_IROH_RELAY` it moves to: a
/// reset onto one the helper refuses would drop a working relay and cancel
/// the open invitation for a companion that cannot start. With no
/// `reset_target`, a reset measures the candidate relays, which the pairing
/// address contract checks the helper accepts. A failed measurement still
/// resets, onto `pairing.default_relay`.
fn helper_checked(
  change: pairing.Change,
  reset_target: option.Option(String),
  nearest: fn() -> option.Option(String),
) -> Result(pairing.Change, http_api.Failure) {
  case change, reset_target {
    pairing.Set(value), _ ->
      helper_relay(value, "this relay") |> result.map(pairing.Set)
    pairing.Reset, None -> Ok(pairing.Remeasured(nearest()))
    // The built-in relay ships with the daemon rather than coming from a
    // user, and the pairing address contract checks that the helper accepts
    // it.
    pairing.Reset, Some(target) if target == pairing.default_relay -> Ok(change)
    pairing.Reset, Some(target) ->
      helper_relay(target, "the ALBEDO_IROH_RELAY setting")
      |> result.replace(change)
    pairing.Keep, _ | pairing.Remeasured(_), _ -> Ok(change)
  }
}

/// `value` in the spelling the daemon's web address policy accepts. The
/// policy is checked before the helper's parser, so its refusal keeps its own
/// detail.
fn web_policy(value: String) -> Result(String, http_api.Failure) {
  pairing.web_address(value)
  |> result.replace_error(http_api.invalid(web_address_problem))
}

/// `accepted`, a web address `web_policy` returned, once the helper's parser
/// accepts it too.
fn helper_web_address(accepted: String) -> Result(String, http_api.Failure) {
  case iroh_relay.check_web(accepted) {
    Ok(Nil) -> Ok(accepted)
    Error(iroh_relay.Refused) ->
      Error(http_api.invalid(
        "A browser cannot open this web address. Check the host name.",
      ))
    Error(iroh_relay.Unavailable) ->
      Error(helper_unavailable("the web address"))
  }
}

fn helper_relay(
  relay: String,
  named: String,
) -> Result(String, http_api.Failure) {
  case iroh_relay.check(relay) {
    Ok(relay) -> Ok(relay)
    Error(iroh_relay.Refused) ->
      Error(refusal.failure(refusal.IrohRelayRefused(named)))
    Error(iroh_relay.Unavailable) -> Error(helper_unavailable("the relay"))
  }
}

/// The helper could not check `checked`, so nothing is changed.
fn helper_unavailable(checked: String) -> http_api.Failure {
  refusal.failure(refusal.IrohUnavailable(checked))
}

/// The name a paired app is shown under: `raw` without surrounding
/// whitespace, accepted when that is 1 to `name_bytes` UTF-8 bytes with no
/// C0 control, DEL, or C1 control character. Other characters, such as bidirectional
/// formatting marks, are accepted.
pub fn browser_name(raw: String) -> Result(String, Nil) {
  let name = string.trim(raw)
  case
    name != ""
    && string.code_unit_size(name) <= name_bytes
    && list.all(string.to_utf_codepoints(name), fn(point) {
      let value = string.utf_codepoint_to_int(point)
      value >= 32 && !{ value >= 127 && value <= 159 }
    })
  {
    True -> Ok(name)
    False -> Error(Nil)
  }
}

fn require_browser_name(raw: String) -> Result(String, http_api.Failure) {
  browser_name(raw)
  |> result.replace_error(http_api.invalid("request fields have invalid values"))
}
