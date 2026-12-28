//// The ACP attachment actor (`acp_attachments`): who may write to an ACP
//// session, for how long, and the editor's MCP overlay. The contract is
//// robot-docs/acp.md "Ownership and recovery" and "MCP overlays".
////
//// The defects are a second writer admitted while a lease is live, a lease
//// that outlives or falls short of its deadline, a re-attach that changes the
//// holder's generation, an overlay published for a stale generation or an
//// expired lease, a late catalogue save that changes an overlay it does not
//// belong to or adds a second configuration of one of its servers, a server
//// that did not answer the attach probe never getting its catalogue saved,
//// a deletion claim taken while an editor holds the session, and
//// state that survives an actor restart. The end-to-end tests waited out the
//// real 20 s lease; the actor reads its clock through `start_with_clock`, so
//// a fake clock crosses the boundary exactly, one millisecond either side.
////
//// The actor has one registered name, so every test here runs in this
//// module, in order.

import albedo/assembly/acp/acp
import albedo/assembly/acp/acp_attachments as attachments
import albedo/assembly/acp/acp_overlay
import albedo/assembly/acp/acp_session
import albedo/http/connections/http_acp
import albedo/http/http_api
import albedo/platform/bus/bus_queues
import albedo/platform/refusal
import albedo/records/history/conversation
import albedo/records/storage/sessions/family
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_model as types
import albedo_process/pinned
import albedo_property
import albedo_protect
import albedo_sdk/editor_mcp
import albedo_sdk/extension
import albedo_sdk/history
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/mcp_check
import albedo_sdk/session_info
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sqlite
import albedo_wire/sessions as wire_sessions
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/dynamic
import gleam/erlang/process
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/set.{type Set}
import gleam/string
import gleeunit/should
import qcheck.{type Generator}
import sqlight

pub fn catalogues_follow_the_accepted_overlay_test() -> Nil {
  let ledger = session_store()
  let assert Ok(started) = attachments.start()
  let digest = acp.Digest(<<1, 2, 3>>)
  let assert Ok(Ok(#(_, generation))) =
    attachments.attach(ledger, "session", digest)
  let server = editor_mcp.McpServer("server", "/server", [], [])
  let first = [#("server", "first", bit_array.from_string("first"))]
  let completed = process.new_subject()
  suspend(started.pid)
  process.spawn_unlinked(fn() {
    process.send(
      completed,
      attachments.publish("session", digest, generation, [server], first, []),
    )
  })
  // The old finite call failed after five seconds even though installation
  // remained queued. Publication must hold its caller until a definite result.
  let delayed = process.receive(completed, 5100)
  resume(started.pid)
  delayed |> should.be_error
  let assert Ok(Ok(Ok(old))) = process.receive(completed, 10_000)
  let assert Ok(Ok(_)) =
    attachments.publish("session", digest, generation, [], [], [])
  // `missed` did not answer the attach probe, so it has no catalogue yet.
  let missed = editor_mcp.McpServer("missed", "/missed", [], [])
  let current = [#("server", "current", bit_array.from_string("current"))]
  let assert Ok(Ok(installed)) =
    attachments.publish(
      "session",
      digest,
      generation,
      [server, missed],
      current,
      [acp.Identity("server", "e1"), acp.Identity("missed", "e2")],
    )
  let save = fn(revision, server, fingerprint, text) {
    attachments.save_catalogue(
      "session",
      revision,
      server,
      fingerprint,
      bit_array.from_string(text),
    )
  }
  save(old.revision, "server", "first", "late")
  save(installed.revision, "server", "unvalidated", "invalid")
  save(installed.revision, "missed", "joined", "joined")
  save(installed.revision, "missed", "another", "invalid")
  save(installed.revision, "stranger", "joined", "invalid")
  // This synchronous read is the barrier after the asynchronous saves.
  let assert #(_, Some(overlay)) = attachments.read("session")
  dict.to_list(overlay.catalogues)
  |> list.sort(fn(left, right) { string.compare(left.0.0, right.0.0) })
  |> should.equal([
    #(#("missed", "joined"), bit_array.from_string("joined")),
    #(#("server", "current"), bit_array.from_string("current")),
  ])
  // Startups read the supplied servers with their endpoint fingerprints.
  assert acp_overlay.supplied("session")
    == Some([
      editor_mcp.Supplied(server, "e1"),
      editor_mcp.Supplied(missed, "e2"),
    ])
  attachments.release("session", digest) |> should.be_ok
  let #(_, kept) = attachments.read("session")
  kept |> should.equal(Some(overlay))
  process.unlink(started.pid)
  process.kill(started.pid)
  assert store.close(ledger) == Ok(Nil)
}

/// A session's own representation lists its editor's MCP servers with only
/// an HTTP server's origin, never its path, query or user information, and
/// the sign-in of each HTTP server the editor gave no `Authorization` header,
/// as the installed `EditorMcpPlugin` reads it, with whether albedo keeps a
/// record of it, which sign-out drops; one albedo does not sign in to here
/// says why, whatever its server asked. A listing names none.
pub fn a_session_lists_its_editor_servers_with_origins_and_sign_ins_test() -> Nil {
  let ledger = session_store()
  let assert Ok(started) = attachments.start()
  use <- torn_down(started.pid, ledger)
  let digest = acp.Digest(<<4, 5, 6>>)
  let assert Ok(Ok(#(_, generation))) =
    attachments.attach(ledger, "session", digest)
  let servers = [
    editor_mcp.McpServer("local", "/local", [], []),
    editor_mcp.HttpServer(
      "docs",
      "https://Docs.Example:8443/mcp/v1?key=query-secret#top",
      [],
    ),
    editor_mcp.HttpServer("keyed", "https://keyed.example/mcp", [
      editor_mcp.Header("Authorization", "Bearer header-secret"),
    ]),
    editor_mcp.HttpServer("fresh", "http://fresh.example/mcp", []),
    editor_mcp.HttpServer("cancelled", "https://cancelled.example/mcp", []),
    editor_mcp.HttpServer("plain", "http://plain.example/mcp", []),
  ]
  let assert Ok(Ok(overlay)) =
    attachments.publish("session", digest, generation, servers, [], [])
  // `cancelled` keeps the record a cancelled sign-in left, without tokens,
  // and albedo does not sign in to `plain` here.
  let plain = "albedo signs in to a plain-http server only on this machine"
  let status = fn(workspace, url) {
    case
      workspace,
      string.contains(url, "Docs.Example"),
      string.contains(url, "cancelled"),
      string.contains(url, "plain")
    {
      _, _, _, True -> extension.EditorSignInUnavailable(plain)
      "/work/a", True, _, _ ->
        extension.EditorSignedIn(Some("https://auth.example"))
      "/work/a", _, True, _ ->
        extension.EditorNeedsSignIn("the server asks you to sign in", None)
      _, _, _, _ -> extension.EditorNoSignIn
    }
  }
  let installed = [
    extension.Extension(
      "editor-mcp",
      "editor servers",
      [],
      [
        extension.EditorMcpPlugin(
          fn(_, _) { Ok([]) },
          extension.EditorSignIns(
            status:,
            start: fn(_) { Error("unused") },
            sign_out: fn(_, _) { Ok(False) },
          ),
        ),
      ],
      fn(_) { Ok(Nil) },
      tables: [],
      uses: [],
    ),
  ]
  let listed = fn() {
    http_acp.resource_state(installed, "session", "/work/a")
    |> wire_sessions.encode_acp_state
    |> json.to_string
  }
  let unknown = availability("unknown", json.null(), json.null())
  let none = auth("none", json.null(), json.null(), False)
  let signed =
    auth("signed_in", json.string("https://auth.example"), json.null(), True)
  let left =
    auth(
      "needs_sign_in",
      json.null(),
      json.string("the server asks you to sign in"),
      True,
    )
  let elsewhere = auth("unavailable", json.null(), json.string(plain), False)
  assert listed()
    == expected([
      server_json("local", "stdio", json.null(), json.null(), unknown),
      server_json(
        "docs",
        "http",
        json.string("https://docs.example:8443"),
        signed,
        unknown,
      ),
      server_json(
        "keyed",
        "http",
        json.string("https://keyed.example"),
        json.null(),
        unknown,
      ),
      server_json(
        "fresh",
        "http",
        json.string("http://fresh.example"),
        none,
        unknown,
      ),
      server_json(
        "cancelled",
        "http",
        json.string("https://cancelled.example"),
        left,
        unknown,
      ),
      server_json(
        "plain",
        "http",
        json.string("http://plain.example"),
        elsewhere,
        unknown,
      ),
    ])

  // The session's preparation says which servers did not open, and why.
  let refused =
    "the editor's credentials were refused (HTTP 401); update them in the editor"
  attachments.report("session", overlay.revision, [
    #(
      "local",
      editor_mcp.Unavailable(mcp_check.Failure(
        mcp_check.Unstartable,
        "/local is not a file",
      )),
    ),
    #(
      "keyed",
      editor_mcp.Unavailable(mcp_check.Failure(mcp_check.Refused, refused)),
    ),
    #("fresh", editor_mcp.NeedsSignIn("the server asks you to sign in")),
    #("docs", editor_mcp.NeedsSignIn("the server asks you to sign in")),
    #("plain", editor_mcp.NeedsSignIn(plain)),
    #("unknown", editor_mcp.NeedsSignIn("not this overlay's")),
  ])
  let asks = json.string("the server asks you to sign in")
  let own = listed()
  assert own
    == expected([
      server_json(
        "local",
        "stdio",
        json.null(),
        json.null(),
        availability(
          "unavailable",
          json.string("unstartable"),
          json.string("/local is not a file"),
        ),
      ),
      // Signed in since that preparation: it opens at the next one.
      server_json(
        "docs",
        "http",
        json.string("https://docs.example:8443"),
        signed,
        availability("unavailable", json.string("sign_in"), asks),
      ),
      server_json(
        "keyed",
        "http",
        json.string("https://keyed.example"),
        json.null(),
        availability(
          "unavailable",
          json.string("refused"),
          json.string(refused),
        ),
      ),
      server_json(
        "fresh",
        "http",
        json.string("http://fresh.example"),
        auth("needs_sign_in", json.null(), asks, False),
        availability("unavailable", json.string("sign_in"), asks),
      ),
      server_json(
        "cancelled",
        "http",
        json.string("https://cancelled.example"),
        left,
        availability("open", json.null(), json.null()),
      ),
      server_json(
        "plain",
        "http",
        json.string("http://plain.example"),
        elsewhere,
        availability("unavailable", json.string("sign_in"), json.string(plain)),
      ),
    ])
  assert !string.contains(own, "secret")
  // A report for an earlier revision changes nothing.
  attachments.report("session", overlay.revision - 1, [])
  assert listed() == own
  let listed =
    http_acp.listed_state("session") |> wire_sessions.encode_acp_state
  assert json.to_string(listed) == "{\"attachment\":\"attached\"}"
}

/// Runs `body`, then stops the attachment actor and closes the ledger,
/// whether or not it passed: the actor's name is the VM's.
fn torn_down(pid: process.Pid, ledger: store.Store, body: fn() -> Nil) -> Nil {
  albedo_protect.finally(body, fn() {
    stop(pid)
    let _ = store.close(ledger)
    Nil
  })
}

/// Creates the idle session `id`, working in `/tmp`.
fn created(ledger: store.Store, id: String) -> Nil {
  created_in(ledger, id, "/tmp")
}

fn created_in(ledger: store.Store, id: String, workspace: String) -> Nil {
  let assert Ok(Nil) =
    conversation.create(
      ledger,
      session_info.Info(
        id,
        id,
        workspace,
        "p",
        "model",
        types.ChatCompletions,
        session_info.Idle,
        None,
        None,
        None,
        False,
        None,
        None,
        None,
      ),
    )
  Nil
}

fn expected(servers: List(json.Json)) -> String {
  json.to_string(
    json.object([
      #("attachment", json.string("attached")),
      #("mcp_servers", json.preprocessed_array(servers)),
    ]),
  )
}

fn auth(
  state: String,
  issuer: json.Json,
  reason: json.Json,
  stored: Bool,
) -> json.Json {
  json.object([
    #("state", json.string(state)),
    #("issuer", issuer),
    #("reason", reason),
    #("workspace", json.string("/work/a")),
    #("stored", json.bool(stored)),
  ])
}

fn availability(
  state: String,
  kind: json.Json,
  reason: json.Json,
) -> json.Json {
  json.object([
    #("state", json.string(state)),
    #("kind", kind),
    #("reason", reason),
  ])
}

/// Signing out of a session's editor server forgets the challenge its
/// overlay kept, so the next sign-in follows what the server answers next,
/// and tells watching clients the session's own representation, whose `acp`
/// member shows the sign-in, is stale. A sign-out that found no sign-in
/// marks nothing stale.
pub fn a_sign_out_forgets_the_challenge_and_marks_the_session_stale_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) = conversation.initialise(ledger)
  created(ledger, "signed-out")
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "UPDATE sessions SET acp = 1, acp_overlay_identities = '[]' WHERE id = 'signed-out'",
      [],
    )
  let assert Ok(started) = attachments.start()
  use <- torn_down(started.pid, ledger)
  let digest = acp.Digest(<<7>>)
  let assert Ok(Ok(#(_, generation))) =
    attachments.attach(ledger, "signed-out", digest)
  let url = "https://docs.example/mcp"
  let assert Ok(Ok(overlay)) =
    attachments.publish(
      "signed-out",
      digest,
      generation,
      [editor_mcp.HttpServer("docs", url, [])],
      [],
      [],
    )
  let challenge = editor_mcp.Challenge(Some("https://docs.example/prm"), None)
  let kept = fn() {
    let assert Ok(target) =
      http_acp.sign_in_target(ledger, "signed-out", "docs")
    target.challenge
  }
  let stale = fn(removed) {
    attachments.challenged("signed-out", overlay.revision, "docs", challenge)
    assert kept() == Some(challenge)
    let asked = process.new_subject()
    let installed = [
      extension.Extension(
        "editor-mcp",
        "editor servers",
        [],
        [
          extension.EditorMcpPlugin(
            fn(_, _) { Ok([]) },
            extension.EditorSignIns(
              status: fn(_, _) { extension.EditorNoSignIn },
              start: fn(_) { Error("unused") },
              sign_out: fn(workspace, url) {
                process.send(asked, #(workspace, url))
                Ok(removed)
              },
            ),
          ),
        ],
        fn(_) { Ok(Nil) },
        tables: [],
        uses: [],
      ),
    ]
    let watching =
      bus_queues.subscribe_filtered(
        bus_queues.daemon(),
        process.self(),
        fn() { Nil },
        [],
      )
    let assert Ok(Nil) =
      http_acp.signed_out(ledger, installed, "signed-out", "docs")
    let assert Ok(#(events, _)) = bus_queues.drain(watching)
    bus_queues.unsubscribe(watching)
    assert process.receive(asked, 0) == Ok(#("/tmp", url))
    assert kept() == None
    list.any(events, string.contains(_, "\"/sessions/signed-out\""))
  }
  assert stale(True)
  assert !stale(False)
}

/// The sign-in a session signs out of serves every session of its workspace
/// whose editor supplies the URL, so those sessions forget their challenge
/// too and their representations are stale; a session of another workspace,
/// which signs in for itself, keeps its challenge and is not told.
pub fn a_sign_out_reaches_the_workspaces_other_sessions_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) = conversation.initialise(ledger)
  created(ledger, "signed-out")
  created(ledger, "sibling")
  created_in(ledger, "elsewhere", "/other")
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "UPDATE sessions SET acp = 1, acp_overlay_identities = '[]'",
      [],
    )
  let assert Ok(started) = attachments.start()
  use <- torn_down(started.pid, ledger)
  let challenge = editor_mcp.Challenge(Some("https://docs.example/prm"), None)
  let supply = fn(session, name, url, byte) {
    let digest = acp.Digest(<<byte>>)
    let assert Ok(Ok(#(_, generation))) =
      attachments.attach(ledger, session, digest)
    let assert Ok(Ok(overlay)) =
      attachments.publish(
        session,
        digest,
        generation,
        [editor_mcp.HttpServer(name, url, [])],
        [],
        [],
      )
    attachments.challenged(session, overlay.revision, name, challenge)
  }
  supply("signed-out", "docs", "https://docs.example/mcp", 1)
  supply("sibling", "wiki", "https://DOCS.example/mcp/", 2)
  supply("elsewhere", "docs", "https://docs.example/mcp", 3)
  let kept = fn(session, name) {
    let assert Ok(target) = http_acp.sign_in_target(ledger, session, name)
    target.challenge
  }
  let installed = [
    extension.Extension(
      "editor-mcp",
      "editor servers",
      [],
      [
        extension.EditorMcpPlugin(
          fn(_, _) { Ok([]) },
          extension.EditorSignIns(
            status: fn(_, _) { extension.EditorNoSignIn },
            start: fn(_) { Error("unused") },
            sign_out: fn(_, _) { Ok(True) },
          ),
        ),
      ],
      fn(_) { Ok(Nil) },
      tables: [],
      uses: [],
    ),
  ]
  let watching =
    bus_queues.subscribe_filtered(
      bus_queues.daemon(),
      process.self(),
      fn() { Nil },
      [],
    )
  let assert Ok(Nil) =
    http_acp.signed_out(ledger, installed, "signed-out", "docs")
  let assert Ok(#(events, _)) = bus_queues.drain(watching)
  bus_queues.unsubscribe(watching)
  let told = fn(session) {
    list.any(events, string.contains(_, "\"/sessions/" <> session <> "\""))
  }
  assert kept("signed-out", "docs") == None
  assert kept("sibling", "wiki") == None
  assert kept("elsewhere", "docs") == Some(challenge)
  assert told("signed-out") && told("sibling") && !told("elsewhere")
}

/// The sign-in a client starts for a session's editor server by name: the
/// session's workspace, the server's exact URL and the last challenge it
/// answered with, and the refusals: an unknown session, one not created over
/// ACP, one whose editor servers a restart lost, a name the editor did not
/// supply, a stdio server, and one the editor gave an `Authorization` header
/// in any case.
pub fn a_sign_in_names_the_editor_servers_url_or_is_refused_test() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(Nil) = conversation.initialise(ledger)
  list.each(["editor", "lost", "plain"], created(ledger, _))
  // `lost` supplied a server before a restart lost its overlay.
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "UPDATE sessions SET acp = 1, acp_overlay_identities = CASE id WHEN 'lost' THEN '[{\"name\":\"docs\"}]' ELSE '[]' END WHERE id IN ('editor', 'lost')",
      [],
    )
  let assert Ok(started) = attachments.start()
  use <- torn_down(started.pid, ledger)
  let code = fn(id, name) {
    case http_acp.sign_in_target(ledger, id, name) {
      Ok(target) -> string.inspect(target)
      Error(failure) -> failure.code
    }
  }
  assert code("missing", "docs") == "session_not_found"
  assert code("plain", "docs") == "not_acp_session"
  assert code("lost", "docs") == "overlay_reattach_required"
  assert code("editor", "docs") == "editor_mcp_server_unknown"

  let digest = acp.Digest(<<9>>)
  let assert Ok(Ok(#(_, generation))) =
    attachments.attach(ledger, "editor", digest)
  let url = "https://Docs.Example:8443/mcp/v1?key=query-secret"
  let servers = [
    editor_mcp.McpServer("local", "/local", [], []),
    editor_mcp.HttpServer("docs", url, [
      editor_mcp.Header("X-Trace", "trace-value"),
    ]),
    editor_mcp.HttpServer("keyed", "https://keyed.example/mcp", [
      editor_mcp.Header("AUTHORIZATION", "Bearer header-secret"),
    ]),
  ]
  let assert Ok(Ok(overlay)) =
    attachments.publish("editor", digest, generation, servers, [], [])
  let target = fn(challenge) {
    string.inspect(editor_mcp.SignInTarget("/tmp", url, challenge))
  }
  assert code("editor", "docs") == target(None)
  assert code("editor", "local") == "editor_mcp_server_no_sign_in"
  assert code("editor", "keyed") == "editor_mcp_server_no_sign_in"
  assert code("editor", "Docs") == "editor_mcp_server_unknown"
  // The overlay keeps the last challenge each of its servers answered with.
  let challenge =
    editor_mcp.Challenge(Some("https://docs.example/.well-known/x"), Some("a"))
  attachments.challenged("editor", overlay.revision, "docs", challenge)
  attachments.challenged("editor", overlay.revision, "elsewhere", challenge)
  attachments.challenged(
    "editor",
    overlay.revision - 1,
    "docs",
    editor_mcp.Challenge(None, Some("stale")),
  )
  assert code("editor", "docs") == target(Some(challenge))
  // A released attachment keeps its overlay, so its servers still sign in.
  let assert Ok(_) = attachments.release("editor", digest)
  assert code("editor", "docs") == target(Some(challenge))
}

fn server_json(
  name: String,
  kind: String,
  origin: json.Json,
  auth: json.Json,
  availability: json.Json,
) -> json.Json {
  json.object([
    #("name", json.string(name)),
    #("kind", json.string(kind)),
    #("origin", origin),
    #("auth", auth),
    #("availability", availability),
  ])
}

pub fn interrupted_cleanup_releases_its_committed_claim_test() -> Nil {
  let ledger = session_store()
  let assert Ok(started) = attachments.start()
  // A committed claim can outlive its owner before the caller receives it.
  let assert Ok(Some(_)) =
    family.claim_unused_acp(ledger, "session", 1, "cleanup")
  let monitor = process.monitor(started.pid)
  process.unlink(started.pid)
  process.kill(started.pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
  attachments.claim_unused("session", ledger, 1, "cleanup") |> should.be_error
  store.query(ledger, family.open_in(_, "session"))
  |> should.equal(Ok(Nil))
  assert store.close(ledger) == Ok(Nil)
}

/// Who may send input to, and cancel input in, a session: robot-docs/acp.md
/// "Ownership and recovery". Over the whole domain of (ACP marker, input
/// kind, token none / holding / not holding): an ACP prompt goes only to an
/// ACP session from the holder (a lost token is attachment_lost), other
/// input to an ACP session is acp_owned, and an ACP prompt to any other
/// session is not_acp_session. Cancellation in an ACP session needs the
/// holder's token and is attachment_lost otherwise; elsewhere it is open.
pub fn input_and_cancellation_follow_the_ownership_table_test() -> Nil {
  let assert Ok(ledger) =
    store_fixture.start_with_schema(
      ":memory:",
      "CREATE TABLE sessions(id TEXT PRIMARY KEY, deletion_id TEXT, acp INTEGER, acp_overlay_identities TEXT NOT NULL DEFAULT '[]', input_order INTEGER, created_at INTEGER); CREATE TABLE transcript(session TEXT); CREATE TABLE session_family(parent TEXT); INSERT INTO sessions(id,deletion_id,acp,input_order,created_at) VALUES('editor',NULL,1,0,0),('plain',NULL,0,0,0);",
      core_store.tables(),
    )
  let assert Ok(started) = attachments.start()
  let holder = acp.Digest(<<7>>)
  let assert Ok(Ok(_)) = attachments.attach(ledger, "editor", holder)
  let prompt = http_api.AcpPromptInput([])
  let message = http_api.MessageInput("hi", [], [], [], None, None)
  list.each(["editor", "plain"], fn(session) {
    let assert Ok(marker) = history.acp_marker(storage.host(ledger), session)
    assert option.is_some(marker) == { session == "editor" }
    list.each([None, Some(holder), Some(acp.Digest(<<8>>))], fn(token) {
      let holds = token == Some(holder)
      let code = fn(outcome: Result(Nil, sdk_http_api.Failure)) {
        case outcome {
          Ok(Nil) -> "ok"
          Error(failure) -> failure.code
        }
      }
      let expected_prompt = case session, token, holds {
        "plain", _, _ -> "not_acp_session"
        _, None, _ -> "acp_owned"
        _, _, True -> "ok"
        _, _, False -> "attachment_lost"
      }
      let expected_message = case session {
        "plain" -> "ok"
        _ -> "acp_owned"
      }
      assert code(http_acp.guard_input(marker, session, prompt, token))
        == expected_prompt
      assert code(http_acp.guard_input(marker, session, message, token))
        == expected_message
      let cancelled = acp_session.authorize_cancellation(ledger, session, token)
      assert cancelled
        == case session, holds {
          "plain", _ | _, True -> Ok(Nil)
          _, _ -> Error(refusal.AttachmentLost)
        }
    })
  })
  stop(started.pid)
  assert store.close(ledger) == Ok(Nil)
}

/// A creation attaches the token it carries, and only that token; and an
/// attach that fails after taking the attachment leaves no writer behind
/// (`http_acp.abandon_on_error`). A failed reattach keeps the attachment
/// the connection already held, and a successful one keeps it too. A
/// leftover writer would refuse every other editor as attachment_held until
/// its lease ran out.
pub fn creation_attaches_and_a_failed_attach_leaves_no_writer_test() -> Nil {
  let ledger = session_store()
  let assert Ok(started) = attachments.start()
  let creator = acp.Digest(<<1>>)
  let other = acp.Digest(<<2>>)
  let failure = Error(sdk_http_api.Failure(503, "daemon_unavailable", "x"))
  http_acp.install_created(ledger, "/unused", "session", creator, [], [])
  |> should.equal(Ok(Nil))
  assert attachments.holds("session", creator)
  let assert Error(refused) =
    http_acp.install_created(ledger, "/unused", "session", other, [], [])
  refused.code |> should.equal("attachment_held")
  assert attachments.holds("session", creator)
  // A reattach by the holder that fails keeps its attachment.
  http_acp.abandon_on_error(failure, "session", creator, False)
  |> should.equal(failure)
  assert attachments.holds("session", creator)
  http_acp.abandon_on_error(Ok(Nil), "session", creator, True)
  |> should.equal(Ok(Nil))
  assert attachments.holds("session", creator)
  // The attach that created the writer and then failed drops it, so
  // another editor can attach at once.
  http_acp.abandon_on_error(failure, "session", creator, True)
  |> should.equal(failure)
  assert !attachments.holds("session", creator)
  let assert Ok(Ok(_)) = attachments.attach(ledger, "session", other)
  stop(started.pid)
  assert store.close(ledger) == Ok(Nil)
}

fn session_store() -> store.Store {
  let assert Ok(ledger) =
    store_fixture.start_with_schema(
      ":memory:",
      "CREATE TABLE sessions(id TEXT PRIMARY KEY, deletion_id TEXT, acp INTEGER, acp_overlay_identities TEXT NOT NULL DEFAULT '[]', input_order INTEGER, created_at INTEGER); CREATE TABLE transcript(session TEXT); INSERT INTO sessions(id,deletion_id,acp,input_order,created_at) VALUES('session',NULL,1,0,0),('a',NULL,1,0,0),('b',NULL,1,0,0);",
      core_store.tables(),
    )
  let assert Ok(Nil) = family.initialise(ledger)
  ledger
}

fn suspend(pid: process.Pid) -> Nil {
  let _ = sys_suspend(pid)
  Nil
}

fn resume(pid: process.Pid) -> Nil {
  let _ = sys_resume(pid)
  Nil
}

/// `sys:suspend/1` answers `ok`, which no caller reads.
@external(erlang, "sys", "suspend")
fn sys_suspend(pid: process.Pid) -> dynamic.Dynamic

/// `sys:resume/1` answers `ok`, which no caller reads.
@external(erlang, "sys", "resume")
fn sys_resume(pid: process.Pid) -> dynamic.Dynamic

// ---- lease and overlay model ----------------------------------------------------

type Generation {
  Current
  Stale
}

type Op {
  Attach(session: String, digest: Int)
  Renew(session: String, digest: Int)
  Release(session: String, digest: Int)
  Holds(session: String, digest: Int)
  Read(session: String)
  Advance(ms: Int)
  /// Move the clock to the session's lease deadline plus `offset`.
  ToDeadline(session: String, offset: Int)
  Publish(session: String, digest: Int, generation: Generation, servers: Int)
  /// `acp_session.publish`: record the identities, then publish the overlay,
  /// restoring the previous identities when the actor refuses it.
  SessionPublish(
    session: String,
    digest: Int,
    generation: Generation,
    servers: Int,
  )
  /// Make every write of the recorded identities fail, or stop doing so.
  RecordFailure(on: Bool)
  Reloaded(session: String)
  Forget(session: String)
  /// Save a catalogue for the server and fingerprint `key`, under the
  /// session's current overlay revision or a stale one.
  SaveCatalogue(session: String, current: Bool, key: #(String, String))
  ClaimUnused(session: String)
  ReleaseClaim(session: String)
  Restart
  /// A new daemon VM: the actor starts empty and, unlike an actor restart,
  /// trusts that no overlay was lost.
  DaemonRestart
}

type Held {
  Held(digest: Int, generation: Int, deadline: Int)
}

type Entry {
  Entry(
    held: Option(Held),
    overlay: Option(attachments.Overlay),
    readiness: attachments.Readiness,
  )
}

type Model {
  Model(
    now: Int,
    entries: Dict(String, Entry),
    claimed: Set(String),
    /// Every generation and revision the actor has handed out.
    generations: List(Int),
    revisions: List(Int),
    catalogue: Int,
    /// The durable overlay requirement: the identities each session records.
    markers: Dict(String, String),
    /// What the actor reports for a session it has no entry for.
    fresh: attachments.Readiness,
    failing: Bool,
  )
}

const lease_ms = 20_000

fn session_name() -> Generator(String) {
  qcheck.from_generators(qcheck.constant("a"), [qcheck.constant("b")])
}

fn digest_index() -> Generator(Int) {
  qcheck.bounded_int(1, 2)
}

fn op() -> Generator(Op) {
  let s = session_name()
  let d = digest_index()
  qcheck.from_weighted_generators(#(6, qcheck.map2(s, d, Attach)), [
    #(5, qcheck.map2(s, d, Renew)),
    #(2, qcheck.map2(s, d, Release)),
    #(3, qcheck.map2(s, d, Holds)),
    #(2, qcheck.map(s, Read)),
    #(
      3,
      qcheck.map(
        qcheck.from_generators(qcheck.constant(1), [
          qcheck.constant(4999),
          qcheck.constant(lease_ms - 1),
          qcheck.constant(lease_ms),
          qcheck.constant(lease_ms + 1),
        ]),
        Advance,
      ),
    ),
    #(
      4,
      qcheck.map4(
        s,
        d,
        qcheck.from_generators(qcheck.constant(Current), [
          qcheck.constant(Stale),
        ]),
        qcheck.bounded_int(0, 2),
        Publish,
      ),
    ),
    #(6, qcheck.map2(s, qcheck.bounded_int(-1, 1), ToDeadline)),
    #(1, qcheck.map(s, Reloaded)),
    #(1, qcheck.map(s, Forget)),
    #(2, qcheck.map3(s, qcheck.bool(), catalogue_key(), SaveCatalogue)),
    #(2, qcheck.map(s, ClaimUnused)),
    #(1, qcheck.map(s, ReleaseClaim)),
    #(1, qcheck.constant(Restart)),
    #(
      4,
      qcheck.map4(
        s,
        d,
        qcheck.from_generators(qcheck.constant(Current), [
          qcheck.constant(Stale),
        ]),
        qcheck.bounded_int(0, 2),
        SessionPublish,
      ),
    ),
    #(1, qcheck.map(qcheck.bool(), RecordFailure)),
    #(1, qcheck.constant(DaemonRestart)),
  ])
}

fn digest(index: Int) -> acp.Digest {
  acp.Digest(<<index>>)
}

fn servers(count: Int) -> List(editor_mcp.McpServer) {
  list.take(
    [
      editor_mcp.McpServer("x", "/x", [], []),
      editor_mcp.McpServer("y", "/y", [], []),
    ],
    count,
  )
}

/// The probe's catalogues for `servers(count)`: `y` never answers it.
fn catalogues(count: Int) -> attachments.Catalogues {
  list.take([#("x", "fx", bit_array.from_string("x0"))], count)
}

/// The endpoint fingerprints of `servers(count)`.
fn endpoints(count: Int) -> List(acp.Identity) {
  list.take([acp.Identity("x", "ex"), acp.Identity("y", "ey")], count)
}

/// A catalogue's server and fingerprint: `x`'s validated one, `y`'s whose
/// probe failed, another configuration of either, or a server no overlay
/// supplies.
fn catalogue_key() -> Generator(#(String, String)) {
  qcheck.from_generators(qcheck.constant(#("x", "fx")), [
    qcheck.constant(#("x", "unvalidated")),
    qcheck.constant(#("y", "fy")),
    qcheck.constant(#("y", "unvalidated")),
    qcheck.constant(#("z", "fz")),
  ])
}

pub fn leases_and_overlays_follow_the_model_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  check_model(200, qcheck.generic_list(op(), qcheck.bounded_int(5, 50)))
}

/// A renewal moves the deadline to a full lease from the renewal, so the
/// holder survives its original deadline.
pub fn a_renewal_extends_the_lease_from_the_renewal_time_test() -> Nil {
  check_model(
    1,
    qcheck.constant([
      Attach("a", 1),
      ToDeadline("a", -1),
      Renew("a", 1),
      ToDeadline("a", -1),
      Attach("a", 2),
    ]),
  )
}

fn check_model(cases: Int, generator: Generator(List(Op))) -> Nil {
  let ledger = session_store()
  let clock = new_clock()
  // A first start in this VM reports Ready; every later one, as after an
  // actor restart, reports ReattachRequired. Start once so every case
  // begins after a restart.
  let assert Ok(first) =
    attachments.start_with_clock(fn() { read_clock(clock) })
  stop(first.pid)
  use operations <- albedo_property.run(cases, generator)
  set_clock(clock, 1_000_000)
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        "DROP TRIGGER IF EXISTS fail_identities; UPDATE sessions SET deletion_id=NULL, acp_overlay_identities='[]'",
        on: db,
      )
    })
  let assert Ok(started) =
    attachments.start_with_clock(fn() { read_clock(clock) })
  let model =
    Model(
      now: 1_000_000,
      entries: dict.new(),
      claimed: set.new(),
      generations: [0],
      revisions: [0],
      catalogue: 0,
      markers: dict.from_list([#("a", "[]"), #("b", "[]")]),
      fresh: attachments.ReattachRequired,
      failing: False,
    )
  let #(_, pid) =
    list.fold(operations, #(model, started.pid), fn(state, operation) {
      let #(model, pid) = state
      let #(model, pid) = step(ledger, clock, model, pid, operation)
      // Reads change nothing, so check every holder and view after each step:
      // a lease that ends early or late shows up at once.
      list.each(["a", "b"], fn(session) {
        let #(model, _) = step(ledger, clock, model, pid, Read(session))
        list.each([1, 2], fn(index) {
          step(ledger, clock, model, pid, Holds(session, index))
        })
        list.each([True, False], fn(enabled) {
          check_ready(ledger, model, session, enabled)
        })
      })
      #(model, pid)
    })
  stop(pid)
}

fn step(
  ledger: store.Store,
  clock: Clock,
  model: Model,
  pid: process.Pid,
  operation: Op,
) -> #(Model, process.Pid) {
  case operation {
    Attach(session, index) -> attach_step(ledger, model, pid, session, index)
    Renew(session, index) -> renew_step(model, pid, session, index)
    Release(session, index) -> release_step(model, pid, session, index)
    Holds(session, index) -> {
      assert attachments.holds(session, digest(index))
        == option.is_some(model_holds(model, session, index))
      #(model, pid)
    }
    Read(session) -> {
      let current = model_entry(model, session)
      assert attachments.read(session)
        == #(
          attachments.View(
            option.is_some(model_live(model, session)),
            current.readiness,
          ),
          current.overlay,
        )
      #(model, pid)
    }
    Advance(ms) -> {
      set_clock(clock, model.now + ms)
      #(Model(..model, now: model.now + ms), pid)
    }
    ToDeadline(session, offset) ->
      to_deadline_step(clock, model, pid, session, offset)
    Publish(session, index, which, count) ->
      publish_step(model, pid, session, index, which, count)
    Reloaded(session) -> reloaded_step(model, pid, session)
    Forget(session) -> {
      attachments.forget(session)
      #(Model(..model, entries: dict.delete(model.entries, session)), pid)
    }
    SaveCatalogue(session, current, known) ->
      save_catalogue_step(model, pid, session, current, known)
    ClaimUnused(session) -> claim_unused_step(ledger, model, pid, session)
    ReleaseClaim(session) -> release_claim_step(ledger, model, pid, session)
    Restart -> {
      stop(pid)
      let assert Ok(started) =
        attachments.start_with_clock(fn() { read_clock(clock) })
      #(
        Model(..model, entries: dict.new(), fresh: attachments.ReattachRequired),
        started.pid,
      )
    }
    DaemonRestart -> {
      stop(pid)
      pinned.erase(pinned.new("albedo_acp_attachments"), "started")
      let assert Ok(started) =
        attachments.start_with_clock(fn() { read_clock(clock) })
      #(
        Model(..model, entries: dict.new(), fresh: attachments.Ready),
        started.pid,
      )
    }
    RecordFailure(on) -> record_failure_step(ledger, model, pid, on)
    SessionPublish(session, index, which, count) ->
      session_publish_step(ledger, model, pid, session, index, which, count)
  }
}

fn attach_step(
  ledger: store.Store,
  model: Model,
  pid: process.Pid,
  session: String,
  index: Int,
) -> #(Model, process.Pid) {
  let actual = attachments.attach(ledger, session, digest(index))
  case set.contains(model.claimed, session), model_live(model, session) {
    True, _ -> {
      let assert Ok(Error(attachments.SessionUnavailable(_))) = actual
      #(model, pid)
    }
    False, Some(held) if held.digest != index -> {
      assert actual == Ok(Error(attachments.AttachmentHeld))
      #(model, pid)
    }
    False, Some(held) -> {
      let assert Ok(Ok(#(lease, generation))) = actual
      assert lease == attachments.Lease(5000, lease_ms)
      assert generation == held.generation
      let held = Held(..held, deadline: model.now + lease_ms)
      #(
        put(
          model,
          session,
          Entry(..model_entry(model, session), held: Some(held)),
        ),
        pid,
      )
    }
    False, None -> {
      let assert Ok(Ok(#(_, generation))) = actual
      assert !list.contains(model.generations, generation)
      let held = Held(index, generation, model.now + lease_ms)
      let model = Model(..model, generations: [generation, ..model.generations])
      #(
        put(
          model,
          session,
          Entry(..model_entry(model, session), held: Some(held)),
        ),
        pid,
      )
    }
  }
}

fn renew_step(
  model: Model,
  pid: process.Pid,
  session: String,
  index: Int,
) -> #(Model, process.Pid) {
  let actual = attachments.renew(session, digest(index))
  case model_holds(model, session, index) {
    Some(held) -> {
      assert actual == Ok(Ok(Nil))
      let held = Held(..held, deadline: model.now + lease_ms)
      #(
        put(
          model,
          session,
          Entry(..model_entry(model, session), held: Some(held)),
        ),
        pid,
      )
    }
    None -> {
      assert actual == Ok(Error(Nil))
      #(model, pid)
    }
  }
}

fn release_step(
  model: Model,
  pid: process.Pid,
  session: String,
  index: Int,
) -> #(Model, process.Pid) {
  assert attachments.release(session, digest(index)) == Ok(Nil)
  case model_entry(model, session).held {
    // A holder may release an expired lease too; it was still its own.
    Some(held) if held.digest == index -> #(
      put(model, session, Entry(..model_entry(model, session), held: None)),
      pid,
    )
    _ -> #(model, pid)
  }
}

fn to_deadline_step(
  clock: Clock,
  model: Model,
  pid: process.Pid,
  session: String,
  offset: Int,
) -> #(Model, process.Pid) {
  case model_entry(model, session).held {
    Some(held) if held.deadline + offset > model.now -> {
      let now = held.deadline + offset
      set_clock(clock, now)
      #(Model(..model, now:), pid)
    }
    _ -> #(model, pid)
  }
}

fn publish_step(
  model: Model,
  pid: process.Pid,
  session: String,
  index: Int,
  which: Generation,
  count: Int,
) -> #(Model, process.Pid) {
  let offered = case which, model_entry(model, session).held {
    Current, Some(held) -> held.generation
    _, _ -> list.fold(model.generations, 0, int.min) - 1
  }
  let actual =
    attachments.publish(
      session,
      digest(index),
      offered,
      servers(count),
      catalogues(count),
      endpoints(count),
    )
  case model_holds(model, session, index) {
    Some(held) if held.generation == offered -> {
      let assert Ok(Ok(overlay)) = actual
      assert !list.contains(model.revisions, overlay.revision)
      assert overlay.servers == servers(count)
      assert overlay.catalogues
        == dict.from_list(
          list.map(catalogues(count), fn(item) { #(#(item.0, item.1), item.2) }),
        )
      assert overlay.endpoints
        == dict.from_list(
          list.map(endpoints(count), fn(item) { #(item.name, item.fingerprint) }),
        )
      let kept = case count {
        0 -> None
        _ -> Some(overlay)
      }
      let model =
        Model(..model, revisions: [overlay.revision, ..model.revisions])
      #(
        put(
          model,
          session,
          Entry(
            ..model_entry(model, session),
            overlay: kept,
            readiness: attachments.ReloadPending,
          ),
        ),
        pid,
      )
    }
    _ -> {
      assert actual == Ok(Error(Nil))
      #(model, pid)
    }
  }
}

fn reloaded_step(
  model: Model,
  pid: process.Pid,
  session: String,
) -> #(Model, process.Pid) {
  attachments.reloaded(session)
  case dict.get(model.entries, session) {
    Ok(current) -> #(
      put(model, session, Entry(..current, readiness: attachments.Ready)),
      pid,
    )
    Error(Nil) -> #(model, pid)
  }
}

fn save_catalogue_step(
  model: Model,
  pid: process.Pid,
  session: String,
  current: Bool,
  key: #(String, String),
) -> #(Model, process.Pid) {
  let bytes = bit_array.from_string(int.to_string(model.catalogue))
  let model = Model(..model, catalogue: model.catalogue + 1)
  let revision = case current, model_entry(model, session).overlay {
    True, Some(overlay) -> overlay.revision
    _, _ -> list.fold(model.revisions, 0, int.min) - 1
  }
  attachments.save_catalogue(session, revision, key.0, key.1, bytes)
  case model_entry(model, session).overlay {
    Some(overlay) if overlay.revision == revision ->
      case saves(overlay, key) {
        True -> {
          let overlay =
            attachments.Overlay(
              ..overlay,
              catalogues: dict.insert(overlay.catalogues, key, bytes),
            )
          #(
            put(
              model,
              session,
              Entry(..model_entry(model, session), overlay: Some(overlay)),
            ),
            pid,
          )
        }
        False -> #(model, pid)
      }
    _ -> #(model, pid)
  }
}

/// Whether `overlay` takes a catalogue for `key`: it replaces one saved
/// under the same configuration, or is the first for a server the overlay
/// supplies.
fn saves(overlay: attachments.Overlay, key: #(String, String)) -> Bool {
  let #(server, _) = key
  let supplied = list.map(overlay.servers, fn(supplied) { supplied.name })
  let saved = list.map(dict.keys(overlay.catalogues), fn(saved) { saved.0 })
  case dict.has_key(overlay.catalogues, key) {
    True -> True
    False -> list.contains(supplied, server) && !list.contains(saved, server)
  }
}

fn claim_unused_step(
  ledger: store.Store,
  model: Model,
  pid: process.Pid,
  session: String,
) -> #(Model, process.Pid) {
  let actual = attachments.claim_unused(session, ledger, 1, "claim")
  case model_live(model, session), set.contains(model.claimed, session) {
    None, False -> {
      let assert Ok(Some(_)) = actual
      #(Model(..model, claimed: set.insert(model.claimed, session)), pid)
    }
    _, _ -> {
      assert actual == Ok(None)
      #(model, pid)
    }
  }
}

fn release_claim_step(
  ledger: store.Store,
  model: Model,
  pid: process.Pid,
  session: String,
) -> #(Model, process.Pid) {
  let assert Ok(Nil) =
    store_fixture.write(
      ledger,
      "UPDATE sessions SET deletion_id=NULL WHERE id=?",
      [
        sqlight.text(session),
      ],
    )
  #(Model(..model, claimed: set.delete(model.claimed, session)), pid)
}

fn record_failure_step(
  ledger: store.Store,
  model: Model,
  pid: process.Pid,
  on: Bool,
) -> #(Model, process.Pid) {
  let assert Ok(Nil) =
    store.query(ledger, fn(db) {
      albedo_sqlite.exec(
        case on {
          True ->
            "DROP TRIGGER IF EXISTS fail_identities; CREATE TRIGGER fail_identities BEFORE UPDATE OF acp_overlay_identities ON sessions BEGIN SELECT RAISE(ABORT, 'injected'); END"
          False -> "DROP TRIGGER IF EXISTS fail_identities"
        },
        on: db,
      )
    })
  #(Model(..model, failing: on), pid)
}

fn session_publish_step(
  ledger: store.Store,
  model: Model,
  pid: process.Pid,
  session: String,
  index: Int,
  which: Generation,
  count: Int,
) -> #(Model, process.Pid) {
  let offered = case which, model_entry(model, session).held {
    Current, Some(held) -> held.generation
    _, _ -> list.fold(model.generations, 0, int.min) - 1
  }
  let identities = case count {
    0 -> "[]"
    _ -> "[" <> int.to_string(model.catalogue) <> "]"
  }
  // Each candidate records different identities, so a restore is visible.
  let model = Model(..model, catalogue: model.catalogue + 1)
  let actual =
    acp_session.publish(
      ledger,
      session,
      digest(index),
      offered,
      acp_session.Candidate(
        servers(count),
        catalogues(count),
        identities,
        endpoints(count),
      ),
    )
  let previous = dict.get(model.markers, session) |> result_unwrap("[]")
  let #(model, recorded) = case
    model.failing,
    model_holds(model, session, index)
  {
    True, _ -> {
      let assert Error(acp_session.Storage(_)) = actual
      #(model, previous)
    }
    False, Some(held) if held.generation == offered -> {
      assert actual == Ok(Nil)
      let #(_, overlay) = attachments.read(session)
      let model = case overlay {
        Some(overlay) -> {
          assert count > 0
          assert overlay.servers == servers(count)
          assert !list.contains(model.revisions, overlay.revision)
          Model(..model, revisions: [overlay.revision, ..model.revisions])
        }
        None -> {
          assert count == 0
          model
        }
      }
      let model =
        put(
          model,
          session,
          Entry(
            ..model_entry(model, session),
            overlay:,
            readiness: attachments.ReloadPending,
          ),
        )
      #(
        Model(..model, markers: dict.insert(model.markers, session, identities)),
        identities,
      )
    }
    False, _ -> {
      assert actual == Error(acp_session.AttachmentChanged)
      #(model, previous)
    }
  }
  assert history.acp_marker(storage.host(ledger), session) == Ok(Some(recorded))
  #(model, pid)
}

fn model_entry(model: Model, session: String) -> Entry {
  dict.get(model.entries, session)
  |> result_unwrap(Entry(None, None, model.fresh))
}

fn model_live(model: Model, session: String) -> Option(Held) {
  case model_entry(model, session).held {
    Some(held) if held.deadline > model.now -> Some(held)
    _ -> None
  }
}

fn model_holds(model: Model, session: String, index: Int) -> Option(Held) {
  case model_live(model, session) {
    Some(held) if held.digest == index -> Some(held)
    _ -> None
  }
}

fn put(model: Model, session: String, entry: Entry) -> Model {
  Model(..model, entries: dict.insert(model.entries, session, entry))
}

/// `acp_session.ready`, which admits an ACP turn: robot-docs/acp.md "MCP
/// overlays". With the editor MCP extension enabled, a turn needs the
/// overlay its recorded identities require, known to this actor (not lost
/// in an actor restart) and reloaded into the runtime. An empty requirement
/// needs no overlay, so it survives a daemon restart.
fn check_ready(
  ledger: store.Store,
  model: Model,
  session: String,
  enabled: Bool,
) -> Nil {
  let current =
    dict.get(model.entries, session)
    |> result_unwrap(Entry(None, None, model.fresh))
  let required = dict.get(model.markers, session) |> result_unwrap("[]") != "[]"
  let expected = case enabled, current.readiness, current.overlay {
    False, _, _ -> Ok(Nil)
    True, attachments.ReattachRequired, _ ->
      Error(refusal.OverlayReattachRequired)
    True, _, None if required -> Error(refusal.OverlayReattachRequired)
    True, attachments.ReloadPending, _ -> Error(refusal.OverlayReloadFailed)
    True, attachments.Ready, _ -> Ok(Nil)
  }
  assert acp_session.ready(ledger, session, enabled) == expected
}

fn result_unwrap(result: Result(a, Nil), default: a) -> a {
  case result {
    Ok(value) -> value
    Error(Nil) -> default
  }
}

/// Stop the actor and wait until its name is free again.
fn stop(pid: process.Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.unlink(pid)
  process.kill(pid)
  let assert Ok(_) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) { down })
    |> process.selector_receive(5000)
  Nil
}

type Clock

fn new_clock() -> Clock {
  atomics_new(1, [])
}

fn read_clock(clock: Clock) -> Int {
  atomics_get(clock, 1)
}

fn set_clock(clock: Clock, value: Int) -> Nil {
  let _ = atomics_put(clock, 1, value)
  Nil
}

@external(erlang, "atomics", "new")
fn atomics_new(size: Int, options: List(Nil)) -> Clock

@external(erlang, "atomics", "get")
fn atomics_get(clock: Clock, index: Int) -> Int

@external(erlang, "atomics", "put")
fn atomics_put(clock: Clock, index: Int, value: Int) -> dynamic.Dynamic
