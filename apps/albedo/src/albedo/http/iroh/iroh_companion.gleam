//// Companion spawning, credential publication, line-protocol parsing, and
//// durable grants operations for `albedo/http/iroh/iroh`.

import albedo/http/iroh/browser_access.{type Access}
import albedo/http/iroh/pairing.{
  type Addresses, type Change, type Endpoint, type Invitation, Invitation,
}
import albedo/platform/host/environment
import albedo/platform/refusal.{type Refusal}
import albedo/records/storage/iroh_grants.{type Browser, type Grants, Grants}
import albedo/records/transfer/forwarding
import albedo_bytes/digest
import albedo_bytes/ids
import albedo_bytes/term
import albedo_clock
import albedo_env
import albedo_env/log
import albedo_file
import albedo_ports
import albedo_process/pinned
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/erlang/charlist
import gleam/erlang/port.{type Port}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Digests of the companion credentials the actor would accept now: the
/// running companion's, and the retiring one's, which may only confirm its
/// last delivery.
pub type Credentials {
  Credentials(active: Option(BitArray), retiring: Option(BitArray))
}

pub const no_credentials = Credentials(None, None)

/// Durable grants held by the pairing actor and whether their directory has
/// been synced since the file was put in place.
pub type GrantsState {
  GrantsState(grants: Result(Grants, Nil), unsynced: Bool)
}

/// One line reported by the running companion during a relay move.
pub type MoveReport {
  MoveOnline
  MoveOffline
  MoveIgnored
}

/// Outcome of applying a planned address reconfiguration to durable grants.
pub type ConfigureOutcome {
  ConfigureUnchanged(Addresses)
  ConfigureRefused(Refusal)
  ConfigureSaved(
    grants_state: GrantsState,
    invite: Option(pairing.Pending),
    addresses: Addresses,
    restart: Bool,
  )
}

/// Outcome of disabling pairing in durable grants.
pub type DisableOutcome {
  DisableUnchanged
  DisableFailed(Refusal)
  DisableSaveFailed(GrantsState, Refusal)
  DisableSaved(grants_state: GrantsState, invite: Option(pairing.Pending))
}

fn published() -> pinned.Pinned(Credentials) {
  pinned.new("albedo/http/iroh/iroh")
}

pub fn erase_credentials(key: String) -> Nil {
  pinned.erase(published(), key)
}

pub fn current_credential(key: String, token: String) -> Bool {
  case pinned.get(published(), key) {
    Ok(Credentials(active: Some(active), ..)) -> matches(active, token)
    _ -> False
  }
}

pub fn retiring_credential(key: String, token: String) -> Bool {
  case pinned.get(published(), key) {
    Ok(Credentials(retiring: Some(retiring), ..)) -> matches(retiring, token)
    _ -> False
  }
}

fn matches(published: BitArray, token: String) -> Bool {
  token != "" && digest.secure_equal(digest.sha256(<<token:utf8>>), published)
}

pub fn secure_token_equal(token: String, expected: String) -> Bool {
  digest.secure_equal(<<token:utf8>>, <<expected:utf8>>)
}

pub fn token_matches(signer: String, token: String, expected: String) -> Bool {
  signer != "" && secure_token_equal(token, expected)
}

pub fn sync_credentials(
  key: String,
  current: Credentials,
  active_token: Option(String),
  retiring_token: Option(String),
) -> Credentials {
  let hash = fn(token: String) { digest.sha256(<<token:utf8>>) }
  let credentials =
    Credentials(
      active: option.map(active_token, hash),
      retiring: option.map(retiring_token, hash),
    )
  use <- bool.guard(when: credentials == current, return: current)
  case credentials == no_credentials {
    True -> pinned.erase(published(), key)
    False -> pinned.put(published(), key, credentials)
  }
  credentials
}

/// The short host name, when the invitation's reader accepts it: 1 to 32
/// ASCII letters, digits, and hyphens. An address or any other name is left
/// out rather than shown altered.
pub fn computer_name(host: String) -> String {
  let plain =
    string.to_utf_codepoints(host)
    |> list.all(fn(point) {
      let code = string.utf_codepoint_to_int(point)
      code == 45
      || { code >= 48 && code <= 57 }
      || { code >= 65 && code <= 90 }
      || { code >= 97 && code <= 122 }
    })
  case plain && host != "" && string.code_unit_size(host) <= 32 {
    True -> host
    False -> ""
  }
}

pub fn warn_invalid_relay(relay: String) -> Nil {
  // A relay from the environment is not checked when it is set. Say so here,
  // or an unusable one only ever shows as pairing never becoming ready.
  case pairing.relay_origin(relay) {
    Ok(_) -> Nil
    Error(Nil) ->
      log.warning(
        "pairing: the relay "
        <> relay
        <> " is not an HTTPS origin albedo can use. Check ALBEDO_IROH_RELAY or run albedo pair config --relay default.",
      )
  }
}

pub fn spawn(
  executable: String,
  home: String,
  port: Int,
  relay: String,
) -> Result(#(Port, String), Nil) {
  let token = ids.random_url(32)
  let env =
    list.map(
      [
        #("ALBEDO_IROH_DAEMON_PORT", int.to_string(port)),
        #("ALBEDO_IROH_TOKEN", token),
      ],
      fn(pair) {
        #(
          charlist.from_string(pair.0),
          term.to_dynamic(charlist.from_string(pair.1)),
        )
      },
    )
  let inherited =
    environment.clean()
    |> list.filter(fn(entry) { !result.is_ok(list.key_find(env, entry.0)) })
  let env = list.append(inherited, env)
  let args = [
    "serve",
    "--state-dir",
    albedo_file.join(home, "iroh"),
    "--relay",
    relay,
  ]
  case
    albedo_ports.start(executable, [
      albedo_ports.Args(args),
      albedo_ports.Env(env),
      albedo_ports.Binary,
      // The helper reports on a relay move one line at a time.
      albedo_ports.Line(4096),
      albedo_ports.ExitStatus,
      albedo_ports.UseStdio,
    ])
  {
    Ok(port) -> Ok(#(port, token))
    Error(_) -> {
      log.error("could not start albedo-iroh")
      Error(Nil)
    }
  }
}

/// Parses one line written by the helper during a relay move.
pub fn parse_move_report(line: BitArray, expected_tag: Int) -> MoveReport {
  let report = bit_array.to_string(line) |> result.unwrap("")
  let expected = int.to_string(expected_tag)
  case string.split_once(report, " ") {
    Ok(#("online", tag)) if tag == expected -> MoveOnline
    Ok(#("offline", tag)) if tag == expected -> MoveOffline
    _ -> MoveIgnored
  }
}

pub fn load_grants(loaded: Result(iroh_grants.Loaded, Nil)) -> GrantsState {
  case loaded {
    Ok(iroh_grants.Loaded(grants:, settled:)) ->
      GrantsState(grants: Ok(grants), unsynced: !settled)
    Error(Nil) -> GrantsState(grants: Error(Nil), unsynced: False)
  }
}

pub fn grants(state: GrantsState) -> Result(Grants, Refusal) {
  state.grants
  |> result.replace_error(refusal.Unavailable(
    "Albedo could not read iroh-grants.json in its home folder, so pairing is off. Fix or remove the file, then restart the daemon.",
  ))
}

fn not_saved() -> Refusal {
  refusal.Unavailable("Albedo could not save the pairing change.")
}

/// Saves `next` and puts it in force. A save whose file is in place but not
/// yet durable is in force too, because a restart would read that file: it
/// answers `Ok` and marks the state unsynced, and `acknowledged` turns that
/// into a refusal for the caller.
pub fn save(
  state: GrantsState,
  next: Grants,
  save_fn: fn(Grants) -> Result(Nil, iroh_grants.SaveError),
  chose_fn: fn(String) -> Nil,
) -> #(GrantsState, Result(Nil, Refusal)) {
  case save_fn(next) {
    Ok(_) -> #(saved(state, next, False, chose_fn), Ok(Nil))
    Error(iroh_grants.NotDurable) -> #(
      saved(state, next, True, chose_fn),
      Ok(Nil),
    )
    Error(iroh_grants.NotSaved) -> #(state, Error(not_saved()))
  }
}

/// `next` in force. A new automatic choice is reported here, where it takes
/// effect, since it decides which relay every paired app uses.
fn saved(
  state: GrantsState,
  next: Grants,
  unsynced: Bool,
  chose_fn: fn(String) -> Nil,
) -> GrantsState {
  case next.automatic_relay, state.grants {
    Some(relay), Ok(Grants(automatic_relay: before, ..))
      if before != next.automatic_relay
    -> chose_fn(relay)
    _, _ -> Nil
  }
  GrantsState(grants: Ok(next), unsynced:)
}

/// Retries the directory sync of an earlier save before an operation, so no
/// later answer acknowledges a change a crash could still undo.
pub fn settled(
  state: GrantsState,
  sync_fn: fn() -> Result(Nil, Nil),
) -> Result(GrantsState, Refusal) {
  use <- bool.guard(when: !state.unsynced, return: Ok(state))
  case sync_fn() {
    Ok(Nil) -> Ok(GrantsState(..state, unsynced: False))
    Error(Nil) -> Error(not_saved())
  }
}

/// `outcome`, unless the change behind it is not yet durable.
pub fn acknowledged(
  state: GrantsState,
  outcome: Result(value, Refusal),
) -> Result(value, Refusal) {
  case state.unsynced, outcome {
    True, Ok(_) -> Error(not_saved())
    _, _ -> outcome
  }
}

pub fn addresses(grants: Grants) -> Addresses {
  pairing.addresses(grants, albedo_env.get("ALBEDO_IROH_RELAY"))
}

pub fn should_measure(state: GrantsState) -> Bool {
  case state.grants {
    Ok(grants) -> pairing.measures(grants, albedo_env.get("ALBEDO_IROH_RELAY"))
    Error(Nil) -> False
  }
}

pub fn browser_listing(
  state: GrantsState,
  serving: Bool,
) -> Result(#(Bool, List(Browser), Addresses, Bool), Refusal) {
  use current <- result.map(grants(state))
  let browsers =
    dict.values(current.browsers)
    |> list.sort(fn(left, right) { string.compare(left.id, right.id) })
  #(
    current.enabled || serving,
    browsers,
    addresses(current),
    !serving && pairing.measures(current, albedo_env.get("ALBEDO_IROH_RELAY")),
  )
}

/// The address change made from the addresses tagged `observed`, decided
/// against the grants, the open invitation, and the environment now.
pub fn plan(
  state: GrantsState,
  serving: Bool,
  invite: Option(pairing.Pending),
  observed: String,
  web_url: Change,
  relay: Change,
) -> Result(pairing.Reconfiguration, Refusal) {
  use current <- result.try(grants(state))
  use change <- result.map(pairing.configure(
    pairing.State(current, invite),
    albedo_env.get("ALBEDO_IROH_RELAY"),
    observed,
    web_url,
    relay,
  ))
  // An active mesh-only endpoint must move via the same handshake as a
  // local endpoint. Its addresses may change without enabling local pairing.
  let move = serving && change.addresses.relay != addresses(current).relay
  pairing.Reconfiguration(..change, restart: change.restart || move)
}

pub fn enable(
  state: GrantsState,
  measured: Option(String),
  find_fn: fn() -> Result(String, Nil),
  save_fn: fn(Grants) -> Result(Nil, iroh_grants.SaveError),
  chose_fn: fn(String) -> Nil,
) -> #(GrantsState, Option(String), Result(Nil, Refusal)) {
  let environment_relay = albedo_env.get("ALBEDO_IROH_RELAY")
  case
    result.map(grants(state), pairing.enable(_, environment_relay, measured))
  {
    Error(reason) -> #(state, None, Error(reason))
    Ok(None) -> #(state, None, Ok(Nil))
    Ok(Some(next)) ->
      case find_fn() {
        Error(Nil) -> #(
          state,
          None,
          Error(refusal.Unavailable(
            "albedo-iroh is not installed on the daemon host",
          )),
        )
        Ok(binary) -> {
          let #(state, outcome) = save(state, next, save_fn, chose_fn)
          case outcome {
            Ok(Nil) -> #(state, Some(binary), outcome)
            Error(_) -> #(state, None, outcome)
          }
        }
      }
  }
}

pub fn redeem(
  state: GrantsState,
  invite: Option(pairing.Pending),
  code: String,
  id: String,
  name: String,
  save_fn: fn(Grants) -> Result(Nil, iroh_grants.SaveError),
  chose_fn: fn(String) -> Nil,
) -> #(GrantsState, Option(pairing.Pending), Result(Nil, Refusal)) {
  let decided = {
    use current <- result.try(grants(state))
    pairing.redeem(
      pairing.State(current, invite),
      code,
      id,
      name,
      albedo_clock.monotonic_ms(),
      albedo_clock.system_seconds(),
    )
  }
  case decided {
    Error(reason) -> #(state, invite, Error(reason))
    Ok(pairing.AlreadyGranted) -> #(state, invite, Ok(Nil))
    Ok(pairing.Granted(next)) ->
      case save(state, next.grants, save_fn, chose_fn) {
        #(saved_state, Ok(Nil)) -> #(saved_state, next.invitation, Ok(Nil))
        #(_, Error(reason)) -> #(state, invite, Error(reason))
      }
  }
}

pub fn rename(
  state: GrantsState,
  id: String,
  name: String,
  save_fn: fn(Grants) -> Result(Nil, iroh_grants.SaveError),
  chose_fn: fn(String) -> Nil,
) -> #(GrantsState, Result(Bool, Refusal)) {
  case result.map(grants(state), pairing.rename(_, id, name)) {
    Error(reason) -> #(state, Error(reason))
    Ok(Error(Nil)) -> #(state, Ok(False))
    Ok(Ok(None)) -> #(state, Ok(True))
    Ok(Ok(Some(next))) -> {
      let #(state, outcome) = save(state, next, save_fn, chose_fn)
      #(state, result.replace(outcome, True))
    }
  }
}

pub fn revoke(
  state: GrantsState,
  access: Access,
  id: String,
  save_fn: fn(Grants) -> Result(Nil, iroh_grants.SaveError),
  chose_fn: fn(String) -> Nil,
) -> #(GrantsState, Bool, Result(Nil, Refusal)) {
  let decided =
    result.map(grants(state), fn(current) {
      case visiting(current, access, id) {
        True -> Some(pairing.remove_signer(current, id))
        False -> pairing.revoke(current, id)
      }
    })
  case decided {
    Error(reason) -> #(state, False, Error(reason))
    Ok(None) -> #(state, False, Ok(Nil))
    Ok(Some(next)) ->
      case save(state, next, save_fn, chose_fn) {
        #(saved_state, Ok(Nil)) -> #(saved_state, True, Ok(Nil))
        #(saved_state, Error(reason)) -> #(saved_state, False, Error(reason))
      }
  }
}

pub fn settled_for_mesh(
  access: Access,
  state: GrantsState,
  sync: fn() -> Result(Nil, Nil),
) -> GrantsState {
  use <- bool.guard(!browser_access.online(access), state)
  settled(state, sync) |> result.unwrap(state)
}

pub fn durable(state: GrantsState) -> Result(Grants, Nil) {
  use <- bool.guard(state.unsynced, Error(Nil))
  state.grants
}

pub type VisitorAction {
  KeepHelper
  StartHelper
  StopHelper
}

pub fn visitor_action(
  grants: Result(Grants, Nil),
  access: Access,
  running: Bool,
  retrying: Bool,
  measuring: Bool,
) -> VisitorAction {
  case grants, browser_access.active(access), running, retrying, measuring {
    Ok(Grants(enabled: False, ..)), True, False, False, False -> StartHelper
    Ok(Grants(enabled: False, ..)), False, True, _, _
    | Ok(Grants(enabled: False, ..)), False, _, True, _
    -> StopHelper
    _, _, _, _, _ -> KeepHelper
  }
}

pub fn active_relay(state: GrantsState) -> String {
  case state.grants {
    Ok(current) -> addresses(current).relay
    Error(Nil) -> pairing.default_relay
  }
}

pub fn needed_start_ms(state: GrantsState, online_ms: Int) -> Int {
  case state.grants {
    Ok(Grants(enabled: False, ..)) -> online_ms
    _ -> 1
  }
}

pub fn build_invitation(
  state: GrantsState,
  endpoint: Endpoint,
  name: Option(String),
) -> #(Invitation, pairing.Pending) {
  let web_url = case state.grants {
    Ok(current) -> addresses(current).web_url
    Error(Nil) -> pairing.default_web_url
  }
  let invite =
    Invitation(
      ids.random_url(32),
      pairing.wire_expiry(albedo_clock.system_seconds()),
      endpoint,
      web_url,
      computer_name(forwarding.hostname()),
    )
  let pending = pairing.pending(invite.code, name, albedo_clock.monotonic_ms())
  #(invite, pending)
}

fn visiting(grants: Grants, access: Access, id: String) -> Bool {
  !grants.mesh_paused
  && browser_access.visiting(access, id)
  && !list.contains(grants.revoked, id)
}

pub fn authorized_browser(
  state: GrantsState,
  access: Access,
  companion_token: Option(String),
  token: String,
  id: String,
) -> Result(Grants, Refusal) {
  use _ <- result.try(case companion_token {
    Some(expected) ->
      case secure_token_equal(token, expected) {
        True -> Ok(Nil)
        False -> Error(refusal.IrohAuthenticationRequired)
      }
    None -> Error(refusal.IrohAuthenticationRequired)
  })
  use current <- result.try(grants(state))
  let local = current.enabled && result.is_ok(pairing.authorized(current, id))
  use <- bool.guard(local, Ok(current))
  use <- bool.guard(visiting(current, access, id), Ok(current))
  Error(refusal.IrohBrowserForbidden)
}

pub fn flush_grants(
  state: GrantsState,
  save_fn: fn(Grants) -> Result(Nil, iroh_grants.SaveError),
  chose_fn: fn(String) -> Nil,
) -> #(GrantsState, Bool) {
  case state.grants {
    Error(_) -> #(state, False)
    Ok(current) ->
      case save(state, current, save_fn, chose_fn) {
        #(next, Ok(_)) if !next.unsynced -> #(next, False)
        #(next, Ok(_)) -> #(next, True)
        #(_, Error(_)) -> #(state, True)
      }
  }
}

pub fn configure(
  state: GrantsState,
  is_paired: Bool,
  decision: pairing.Reconfiguration,
  save_fn: fn(Grants) -> Result(Nil, iroh_grants.SaveError),
  chose_fn: fn(String) -> Nil,
) -> ConfigureOutcome {
  case decision, is_paired {
    pairing.Reconfiguration(save: False, addresses:, ..), _ ->
      ConfigureUnchanged(addresses)
    // The paired app would lose its own connection with nothing proven.
    pairing.Reconfiguration(restart: True, ..), True ->
      ConfigureRefused(refusal.IrohMoveRequired)
    pairing.Reconfiguration(state: next, addresses:, restart:, ..), _ ->
      case save(state, next.grants, save_fn, chose_fn) {
        #(_, Error(reason)) -> ConfigureRefused(reason)
        #(saved_state, Ok(Nil)) ->
          ConfigureSaved(saved_state, next.invitation, addresses, restart)
      }
  }
}

pub fn disable(
  state: GrantsState,
  invite: Option(pairing.Pending),
  save_fn: fn(Grants) -> Result(Nil, iroh_grants.SaveError),
  chose_fn: fn(String) -> Nil,
) -> DisableOutcome {
  let decided =
    grants(state)
    |> result.map(fn(current) {
      pairing.disable(pairing.State(current, invite))
    })
  case decided {
    Error(reason) -> DisableFailed(reason)
    Ok(None) -> DisableUnchanged
    Ok(Some(next)) ->
      case save(state, next.grants, save_fn, chose_fn) {
        #(saved_state, Error(reason)) -> DisableSaveFailed(saved_state, reason)
        #(saved_state, Ok(Nil)) -> DisableSaved(saved_state, next.invitation)
      }
  }
}
