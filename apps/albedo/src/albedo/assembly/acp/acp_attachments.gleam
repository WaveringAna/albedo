//// Which ACP connection writes to each ACP session, for how long, and the
//// editor's MCP overlay. One daemon-lifetime actor owns all of it, so a
//// competing attach and a lease renewal cannot interleave. Nothing here is
//// durable: a restart, or a restart of this actor, starts with no
//// attachments and no overlays, and sessions that required one report it
//// missing.

import albedo/assembly/acp/acp
import albedo/platform/refusal.{type Refusal}
import albedo/records/storage/sessions/family
import albedo_clock
import albedo_process
import albedo_process/actor_call
import albedo_process/pinned
import albedo_sdk/editor_mcp
import albedo_sdk/store
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result

/// Lease timings before `ALBEDO_TEST_TIME_SCALE`.
const lease_ms = 20_000

const heartbeat_ms = 5000

pub type Lease {
  Lease(heartbeat_ms: Int, lease_ms: Int)
}

pub type AttachError {
  AttachmentHeld
  SessionUnavailable(Refusal)
}

pub type Readiness {
  Ready
  ReloadPending
  ReattachRequired
}

/// The attachment as other clients see it.
pub type View {
  View(attached: Bool, readiness: Readiness)
}

/// Each tuple is a server name, configuration fingerprint, and encoded catalogue.
pub type Catalogues =
  editor_mcp.Catalogues

pub type Overlay {
  Overlay(
    revision: Int,
    servers: List(editor_mcp.McpServer),
    catalogues: Dict(#(String, String), BitArray),
    /// Each server's endpoint fingerprint by name (`acp.endpoints`).
    endpoints: Dict(String, String),
    /// Why each server that did not open at the session's last preparation
    /// did not; None until the session prepares with this overlay.
    unopened: Option(Dict(String, editor_mcp.Unopened)),
    /// The last challenge each server answered a request with.
    challenges: Dict(String, editor_mcp.Challenge),
  )
}

type Attachment {
  Attachment(
    digest: acp.Digest,
    generation: Int,
    /// Monotonic deadline used for authorization.
    deadline: Int,
  )
}

type Entry {
  Entry(
    attachment: Option(Attachment),
    overlay: Option(Overlay),
    readiness: Readiness,
  )
}

type State {
  State(
    entries: Dict(String, Entry),
    default_readiness: Readiness,
    /// Monotonic milliseconds. Lease deadlines are read only through it.
    now: fn() -> Int,
  )
}

pub opaque type Message {
  Attach(
    ledger: store.Store,
    session: String,
    digest: acp.Digest,
    reply: Subject(Result(#(Lease, Int), AttachError)),
  )
  Renew(session: String, digest: acp.Digest, reply: Subject(Result(Nil, Nil)))
  Release(session: String, digest: acp.Digest, reply: Subject(Nil))
  Holds(session: String, digest: acp.Digest, reply: Subject(Bool))
  Read(session: String, reply: Subject(#(View, Option(Overlay))))
  Publish(
    session: String,
    digest: acp.Digest,
    generation: Int,
    servers: List(editor_mcp.McpServer),
    catalogues: Catalogues,
    endpoints: List(acp.Identity),
    reply: Subject(Result(Overlay, Nil)),
  )
  Reloaded(session: String)
  ClaimUnused(
    session: String,
    ledger: store.Store,
    cutoff: Int,
    token: String,
    reply: Subject(Result(Option(family.DeletionClaim), String)),
  )
  Forget(session: String)
  SaveCatalogue(
    session: String,
    revision: Int,
    server: String,
    fingerprint: String,
    catalogue: BitArray,
  )
  Report(
    session: String,
    revision: Int,
    unopened: List(#(String, editor_mcp.Unopened)),
  )
  Challenged(
    session: String,
    revision: Int,
    server: String,
    challenge: editor_mcp.Challenge,
  )
  Unchallenged(session: String, server: String)
  AtOrigin(origin: String, reply: Subject(List(#(String, String))))
}

/// The attachment actor's registered name. A fixed atom, not a fresh name,
/// so a restarted actor keeps the address its callers use.
fn name() -> process.Name(Message) {
  albedo_process.static_name(atom.create("albedo_acp_attachments"))
}

fn subject() -> Subject(Message) {
  process.named_subject(name())
}

fn started_pin() -> pinned.Pinned(Bool) {
  pinned.new("albedo_acp_attachments")
}

pub fn start() -> Result(actor.Started(Subject(Message)), actor.StartError) {
  start_with_clock(albedo_clock.monotonic_ms)
}

/// `start` with lease deadlines read from `now`, monotonic milliseconds, so
/// a test can move time past a lease without waiting for it.
pub fn start_with_clock(
  now: fn() -> Int,
) -> Result(actor.Started(Subject(Message)), actor.StartError) {
  // Cached runtimes survive this actor's restart, but never a new daemon VM.
  let default_readiness = case pinned.get(started_pin(), "started") {
    Ok(True) -> ReattachRequired
    _ -> {
      pinned.put(started_pin(), "started", True)
      Ready
    }
  }
  actor.new(State(dict.new(), default_readiness, now))
  |> actor.on_message(handle)
  |> actor.named(name())
  |> actor.start
}

const call_timeout = 5000

fn call(make: fn(Subject(reply)) -> Message) -> Result(reply, String) {
  actor_call.try_call(subject(), call_timeout, make)
  |> result.replace_error("ACP attachments are unavailable")
}

/// Attach `digest` as the session's writer: Ok with the lease and the
/// attachment generation, or Error if the session is unavailable or already held.
pub fn attach(
  ledger: store.Store,
  session: String,
  digest: acp.Digest,
) -> Result(Result(#(Lease, Int), AttachError), String) {
  call(Attach(ledger, session, digest, _))
}

/// Extend the lease; Error when `digest` no longer holds the attachment.
pub fn renew(
  session: String,
  digest: acp.Digest,
) -> Result(Result(Nil, Nil), String) {
  call(Renew(session, digest, _))
}

/// Drop the writer if `digest` holds it. The overlay and any accepted work
/// stay as they are.
pub fn release(session: String, digest: acp.Digest) -> Result(Nil, String) {
  call(Release(session, digest, _))
}

/// Claim deletion while attachment acquisition and renewal are excluded.
pub fn claim_unused(
  session: String,
  ledger: store.Store,
  cutoff: Int,
  token: String,
) -> Result(Option(family.DeletionClaim), String) {
  let claimed =
    actor_call.await_reply(subject(), ClaimUnused(
      session,
      ledger,
      cutoff,
      token,
      _,
    ))
    |> result.replace_error("ACP attachments are unavailable")
    |> result.flatten
  case claimed {
    Ok(_) -> claimed
    Error(error) -> {
      use _ <- result.try(family.release_deletion(
        ledger,
        family.DeletionClaim(token, session, 0),
      ))
      Error(error)
    }
  }
}

/// Whether `digest` holds a live lease on the session.
pub fn holds(session: String, digest: acp.Digest) -> Bool {
  call(Holds(session, digest, _)) |> result.unwrap(False)
}

/// The attachment and the overlay the daemon holds for the session.
pub fn read(session: String) -> #(View, Option(Overlay)) {
  call(Read(session, _))
  |> result.unwrap(#(View(False, ReattachRequired), None))
}

/// The accepted overlay remains fenced across session-actor crashes until reload succeeds.
pub fn reloaded(session: String) -> Nil {
  process.send(subject(), Reloaded(session))
}

/// Install `servers` as the overlay, with their probed `catalogues` and
/// endpoint fingerprints, if `digest` still holds the attachment generation
/// the candidate was prepared under.
pub fn publish(
  session: String,
  digest: acp.Digest,
  generation: Int,
  servers: List(editor_mcp.McpServer),
  catalogues: Catalogues,
  endpoints: List(acp.Identity),
) -> Result(Result(Overlay, Nil), String) {
  // Publication runs while the session holds its idle boundary and has written
  // durable requirements. A timeout cannot safely release that boundary or roll
  // back those requirements: this actor might still install the overlay later.
  actor_call.await_reply(subject(), Publish(
    session,
    digest,
    generation,
    servers,
    catalogues,
    endpoints,
    _,
  ))
  |> result.replace_error(
    "ACP attachment actor stopped before publication settled",
  )
}

/// Remove the attachment and overlay for a deleted session.
pub fn forget(session: String) -> Nil {
  process.send(subject(), Forget(session))
}

pub fn save_catalogue(
  session: String,
  revision: Int,
  server: String,
  fingerprint: String,
  catalogue: BitArray,
) -> Nil {
  process.send(
    subject(),
    SaveCatalogue(session, revision, server, fingerprint, catalogue),
  )
}

fn handle(state: State, message: Message) -> actor.Next(State, Message) {
  let now = state.now()
  case message {
    Attach(ledger, session, digest, reply) ->
      handle_attach(state, ledger, session, digest, reply)
    Renew(session, digest, reply) ->
      handle_renew(state, session, digest, now, reply)
    Release(session, digest, reply) ->
      release_lease(state, session, digest, reply)
    ClaimUnused(session, ledger, cutoff, token, reply) ->
      handle_claim_unused(state, session, ledger, cutoff, token, now, reply)
    Holds(session, digest, reply) ->
      reply_with(state, reply, live(entry(state, session), digest, now) != None)
    Read(session, reply) -> handle_read(state, session, now, reply)
    Publish(session, digest, generation, servers, catalogues, endpoints, reply) ->
      handle_publish(
        state,
        session,
        digest,
        generation,
        #(servers, catalogues, endpoints),
        now,
        reply,
      )
    Reloaded(session) -> handle_reloaded(state, session)
    Forget(session) ->
      actor.continue(
        State(..state, entries: dict.delete(state.entries, session)),
      )
    Report(session, revision, unopened) ->
      handle_report(state, session, revision, unopened)
    Challenged(session, revision, server, challenge) ->
      handle_challenged(state, session, revision, server, challenge)
    Unchallenged(session, server) -> handle_unchallenged(state, session, server)
    AtOrigin(origin, reply) -> {
      process.send(reply, at_origin_in(state, origin))
      actor.continue(state)
    }
    SaveCatalogue(session, revision, server, fingerprint, catalogue) ->
      handle_save_catalogue(
        state,
        session,
        revision,
        server,
        fingerprint,
        catalogue,
      )
  }
}

fn handle_renew(
  state: State,
  session: String,
  digest: acp.Digest,
  now: Int,
  reply: Subject(Result(Nil, Nil)),
) -> actor.Next(State, Message) {
  let entry = entry(state, session)
  case live(entry, digest, now) {
    Some(held) -> {
      let attachment = extend(held, now)
      reply_with(
        put(state, session, Entry(..entry, attachment: Some(attachment))),
        reply,
        Ok(Nil),
      )
    }
    None -> reply_with(state, reply, Error(Nil))
  }
}

fn handle_claim_unused(
  state: State,
  session: String,
  ledger: store.Store,
  cutoff: Int,
  token: String,
  now: Int,
  reply: Subject(Result(Option(family.DeletionClaim), String)),
) -> actor.Next(State, Message) {
  let claimed = case entry(state, session).attachment {
    Some(held) if held.deadline > now -> Ok(None)
    _ -> family.claim_unused_acp(ledger, session, cutoff, token)
  }
  reply_with(state, reply, claimed)
}

fn handle_read(
  state: State,
  session: String,
  now: Int,
  reply: Subject(#(View, Option(Overlay))),
) -> actor.Next(State, Message) {
  let entry = entry(state, session)
  let view = case entry.attachment {
    Some(held) if held.deadline > now -> View(True, entry.readiness)
    _ -> View(False, entry.readiness)
  }
  reply_with(state, reply, #(view, entry.overlay))
}

fn handle_reloaded(
  state: State,
  session: String,
) -> actor.Next(State, Message) {
  case dict.get(state.entries, session) {
    Ok(entry) ->
      actor.continue(put(state, session, Entry(..entry, readiness: Ready)))
    Error(_) -> actor.continue(state)
  }
}

fn release_lease(
  state: State,
  session: String,
  digest: acp.Digest,
  reply: Subject(Nil),
) -> actor.Next(State, Message) {
  let entry = entry(state, session)
  case entry.attachment {
    Some(held) ->
      case acp.same(held.digest, digest) {
        True ->
          reply_with(
            put(state, session, Entry(..entry, attachment: None)),
            reply,
            Nil,
          )
        False -> reply_with(state, reply, Nil)
      }
    None -> reply_with(state, reply, Nil)
  }
}

fn handle_attach(
  state: State,
  ledger: store.Store,
  session: String,
  digest: acp.Digest,
  reply: Subject(Result(#(Lease, Int), AttachError)),
) -> actor.Next(State, Message) {
  case store.query(ledger, family.open_in(_, session)) {
    Error(reason) -> reply_with(state, reply, Error(SessionUnavailable(reason)))
    Ok(_) -> attach_open_session(state, session, digest, reply)
  }
}

fn attach_open_session(
  state: State,
  session: String,
  digest: acp.Digest,
  reply: Subject(Result(#(Lease, Int), AttachError)),
) -> actor.Next(State, Message) {
  let now = state.now()
  let entry = entry(state, session)
  case entry.attachment {
    Some(held) if held.deadline > now ->
      case acp.same(held.digest, digest) {
        False -> reply_with(state, reply, Error(AttachmentHeld))
        True -> {
          let attachment = extend(held, now)
          reply_with(
            put(state, session, Entry(..entry, attachment: Some(attachment))),
            reply,
            Ok(#(lease(), held.generation)),
          )
        }
      }
    _ -> {
      // Unique across attachment-actor restarts within the same daemon VM.
      let generation = albedo_process.unique_integer()
      let attachment = extend(Attachment(digest, generation, 0), now)
      reply_with(
        put(state, session, Entry(..entry, attachment: Some(attachment))),
        reply,
        Ok(#(lease(), generation)),
      )
    }
  }
}

fn handle_publish(
  state: State,
  session: String,
  digest: acp.Digest,
  generation: Int,
  candidate: #(List(editor_mcp.McpServer), Catalogues, List(acp.Identity)),
  now: Int,
  reply: Subject(Result(Overlay, Nil)),
) -> actor.Next(State, Message) {
  let #(servers, catalogues, endpoints) = candidate
  let entry = entry(state, session)
  case live(entry, digest, now) {
    Some(held) if held.generation == generation -> {
      let revision = albedo_process.unique_integer()
      let overlay =
        Overlay(
          revision,
          servers,
          dict.from_list(
            list.map(catalogues, fn(item) {
              let #(server, fingerprint, catalogue) = item
              #(#(server, fingerprint), catalogue)
            }),
          ),
          dict.from_list(
            list.map(endpoints, fn(identity) {
              #(identity.name, identity.fingerprint)
            }),
          ),
          None,
          dict.new(),
        )
      let next_overlay = case servers {
        [] -> None
        _ -> Some(overlay)
      }
      reply_with(
        put(
          state,
          session,
          Entry(..entry, readiness: ReloadPending, overlay: next_overlay),
        ),
        reply,
        Ok(overlay),
      )
    }
    _ -> reply_with(state, reply, Error(Nil))
  }
}

/// Keep why the overlay's servers did not open at a preparation under
/// `revision`, replacing the last report; a server the overlay does not hold
/// is left out.
pub fn report(
  session: String,
  revision: Int,
  unopened: List(#(String, editor_mcp.Unopened)),
) -> Nil {
  process.send(subject(), Report(session, revision, unopened))
}

/// Keep the last challenge `server` of the overlay under `revision`
/// answered with.
pub fn challenged(
  session: String,
  revision: Int,
  server: String,
  challenge: editor_mcp.Challenge,
) -> Nil {
  process.send(subject(), Challenged(session, revision, server, challenge))
}

/// Forget the challenge `server` of the session's current overlay answered
/// with, as a sign-out does: the next one the server answers with replaces
/// it.
pub fn unchallenged(session: String, server: String) -> Nil {
  process.send(subject(), Unchallenged(session, server))
}

/// Each session and server name whose overlay holds an HTTP server at
/// `origin` (`editor_mcp.origin`); none while the actor does not answer.
pub fn at_origin(origin: String) -> List(#(String, String)) {
  call(AtOrigin(origin, _)) |> result.unwrap([])
}

fn at_origin_in(state: State, origin: String) -> List(#(String, String)) {
  use found, session, entry <- dict.fold(state.entries, [])
  let servers = case entry.overlay {
    Some(overlay) -> overlay.servers
    None -> []
  }
  use found, server <- list.fold(servers, found)
  case server {
    editor_mcp.HttpServer(name:, url:, ..) ->
      case editor_mcp.origin(url) == Some(origin) {
        True -> [#(session, name), ..found]
        False -> found
      }
    editor_mcp.McpServer(..) -> found
  }
}

fn handle_report(
  state: State,
  session: String,
  revision: Int,
  unopened: List(#(String, editor_mcp.Unopened)),
) -> actor.Next(State, Message) {
  use overlay <- current_overlay(state, session, revision)
  let unopened =
    list.filter(unopened, fn(server) { holds_server(overlay, server.0) })
  Overlay(..overlay, unopened: Some(dict.from_list(unopened)))
}

fn handle_challenged(
  state: State,
  session: String,
  revision: Int,
  server: String,
  challenge: editor_mcp.Challenge,
) -> actor.Next(State, Message) {
  use overlay <- current_overlay(state, session, revision)
  case holds_server(overlay, server) {
    True ->
      Overlay(
        ..overlay,
        challenges: dict.insert(overlay.challenges, server, challenge),
      )
    False -> overlay
  }
}

fn handle_unchallenged(
  state: State,
  session: String,
  server: String,
) -> actor.Next(State, Message) {
  let entry = entry(state, session)
  case entry.overlay {
    Some(overlay) -> {
      let challenges = dict.delete(overlay.challenges, server)
      actor.continue(put(
        state,
        session,
        Entry(..entry, overlay: Some(Overlay(..overlay, challenges:))),
      ))
    }
    None -> actor.continue(state)
  }
}

/// Replace the session's overlay with `change(overlay)` while its revision
/// is still `revision`; otherwise nothing changes.
fn current_overlay(
  state: State,
  session: String,
  revision: Int,
  change: fn(Overlay) -> Overlay,
) -> actor.Next(State, Message) {
  let entry = entry(state, session)
  case entry.overlay {
    Some(overlay) if overlay.revision == revision ->
      actor.continue(put(
        state,
        session,
        Entry(..entry, overlay: Some(change(overlay))),
      ))
    _ -> actor.continue(state)
  }
}

fn holds_server(overlay: Overlay, name: String) -> Bool {
  list.any(overlay.servers, fn(server) { server.name == name })
}

fn handle_save_catalogue(
  state: State,
  session: String,
  revision: Int,
  server: String,
  fingerprint: String,
  catalogue: BitArray,
) -> actor.Next(State, Message) {
  let entry = entry(state, session)
  case entry.overlay {
    Some(overlay) if overlay.revision == revision -> {
      let key = #(server, fingerprint)
      // Runtime refreshes may replace an accepted catalogue, or give a server
      // of this overlay that the probe did not reach its first one, never
      // add a second configuration of a server.
      case saves(overlay, key) {
        False -> actor.continue(state)
        True ->
          actor.continue(put(
            state,
            session,
            Entry(
              ..entry,
              overlay: Some(
                Overlay(
                  ..overlay,
                  catalogues: dict.insert(overlay.catalogues, key, catalogue),
                ),
              ),
            ),
          ))
      }
    }
    _ -> actor.continue(state)
  }
}

/// Whether `overlay` takes a catalogue saved under `key`: one it holds, or
/// the first for one of its servers.
fn saves(overlay: Overlay, key: #(String, String)) -> Bool {
  use <- bool.guard(when: dict.has_key(overlay.catalogues, key), return: True)
  uncatalogued(overlay, key.0)
}

/// Whether `server` is one of `overlay`'s servers and has no catalogue yet.
fn uncatalogued(overlay: Overlay, server: String) -> Bool {
  let supplied =
    list.any(overlay.servers, fn(supplied) { supplied.name == server })
  use <- bool.guard(when: !supplied, return: False)
  !list.any(dict.keys(overlay.catalogues), fn(saved) { saved.0 == server })
}

fn entry(state: State, session: String) -> Entry {
  dict.get(state.entries, session)
  |> result.unwrap(Entry(None, None, state.default_readiness))
}

fn put(state: State, session: String, entry: Entry) -> State {
  State(..state, entries: dict.insert(state.entries, session, entry))
}

fn live(entry: Entry, digest: acp.Digest, now: Int) -> Option(Attachment) {
  case entry.attachment {
    Some(held) if held.deadline > now ->
      case acp.same(held.digest, digest) {
        True -> Some(held)
        False -> None
      }
    _ -> None
  }
}

fn extend(attachment: Attachment, now: Int) -> Attachment {
  let scaled = albedo_clock.delay_ms(lease_ms)
  Attachment(..attachment, deadline: now + scaled)
}

fn lease() -> Lease {
  Lease(albedo_clock.delay_ms(heartbeat_ms), albedo_clock.delay_ms(lease_ms))
}

fn reply_with(
  state: State,
  reply: Subject(a),
  value: a,
) -> actor.Next(State, Message) {
  process.send(reply, value)
  actor.continue(state)
}
