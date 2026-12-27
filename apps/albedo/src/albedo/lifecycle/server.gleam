import albedo/agent/acp_client/bridge
import albedo/assembly/acp/acp_attachments
import albedo/assembly/composition/extensions
import albedo/generated/sql/lifecycle/server_sql
import albedo/http/api_digest
import albedo/http/configuration/http_resources
import albedo/http/connections/http_acp
import albedo/http/connections/http_agent_enquiries
import albedo/http/connections/http_agent_mcp
import albedo/http/connections/http_auth
import albedo/http/connections/http_terminals
import albedo/http/events/http_events
import albedo/http/http_api
import albedo/http/http_iroh
import albedo/http/http_metrics
import albedo/http/iroh/iroh
import albedo/http/sessions/http_active_output
import albedo/http/sessions/http_session_collection
import albedo/http/sessions/http_sessions
import albedo/http/sessions/http_shell_commands
import albedo/http/sessions/http_side_questions
import albedo/http/sessions/http_transcript
import albedo/http/sessions/http_uploads
import albedo/http/transfer/http_moves
import albedo/http/transfer/http_transfers
import albedo/http/transport/http_coding
import albedo/http/transport/http_forwarding
import albedo/http/transport/listener
import albedo/http/transport/request_guard
import albedo/kernel/commands/jobs
import albedo/lifecycle/boot_code
import albedo/lifecycle/build_identity
import albedo/lifecycle/lifecycle
import albedo/observation/inspection
import albedo/observation/metrics
import albedo/observation/stalls
import albedo/platform/accounts/quota
import albedo/platform/bus/bus
import albedo/platform/host/host_memory
import albedo/platform/network/webhook_intake
import albedo/platform/refusal
import albedo/platform/settings/settings
import albedo/records/storage/active_output_store
import albedo/records/storage/inbox
import albedo/records/transfer/moves
import albedo/records/transfer/transfers
import albedo/runtime
import albedo/runtime/services/command_state
import albedo/runtime/services/linked_summaries
import albedo/runtime/services/session_control
import albedo/session/registry.{type Config, type Message, Config, Shutdown}
import albedo/workspace/locations
import albedo/workspace/worktree
import albedo_bytes/scalars
import albedo_clock
import albedo_env
import albedo_env/log
import albedo_process
import albedo_process/within
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/migration
import albedo_sdk/oauth_flows
import albedo_sdk/profiles as configuration
import albedo_sdk/startup
import albedo_sdk/usage_feed
import albedo_sqlite
import albedo_wire/server as wire_server
import gleam/bit_array
import gleam/bool
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}
import gleam/http.{Delete, Get, Options, Patch, Post, Put}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/otp/static_supervisor as supervisor
import gleam/otp/supervision
import gleam/result
import gleam/string
import gleam/uri
import mist
import sqlight

type HttpBoundary {
  HttpBoundary(
    instance_id: String,
    origins: List(String),
    iroh: Subject(iroh.Message),
    iroh_ingress: iroh.Ingress,
  )
}

/// Returns the daemon's port and the webhook intake's port.
fn start(
  config: Config,
  installed: extensions.Config,
  port: Int,
  webhook_port: Int,
) -> Result(#(Int, Int), String) {
  let metrics_config =
    http_metrics.configuration(
      albedo_env.get("ALBEDO_METRICS_PORT"),
      albedo_env.get("ALBEDO_METRICS_TOKEN"),
      config.token,
    )
  albedo_env.unset("ALBEDO_METRICS_TOKEN")
  // Storage is the one thing this daemon cannot run without, so the runtime
  // that owns it stays linked to the daemon; everything above it is supervised.
  io.println("startup: opening storage and installing extensions")
  use host <- result.try(
    startup.measure("runtime", fn() {
      runtime.start_with_config(config.home <> "/albedo.sqlite", installed)
    })
    |> result.map_error(fn(error) {
      case error {
        actor.InitFailed(reason) -> "could not start runtime: " <> reason
        actor.InitTimeout -> "could not start runtime: initialisation timed out"
        actor.InitExited(reason) ->
          "could not start runtime: initialiser exited: "
          <> albedo_process.describe_exit_reason(reason)
      }
    }),
  )
  io.println("startup: preparing core storage")
  use _ <- result.try(
    startup.measure("core storage", fn() {
      registry.prepare_storage(config, host)
    }),
  )
  io.println("startup: starting services")
  let services_began = albedo_clock.monotonic_ms()
  active_output_store.maintenance(config.home)
  let name = process.new_name("albedo_registry")
  use _ <- result.try(
    supervisor.new(supervisor.OneForOne)
    |> supervisor.restart_tolerance(intensity: 10, period: 60)
    |> supervisor.add(
      supervision.worker(fn() { registry.start(config, host, name) }),
    )
    // Editor attachments and overlays: memory only, empty after a restart.
    |> supervisor.add(supervision.worker(acp_attachments.start))
    // One daemon-wide quota poller: every account it can see, on its own
    // cadence, recorded as raw readings.
    |> supervisor.add(
      supervision.worker(fn() {
        quota.start(
          config.home,
          runtime.ledger(host),
          usage_feed.fetch,
          extension.quota_sources(runtime.installed(host)),
          runtime.key_environment(host),
        )
      }),
    )
    |> supervisor.start
    |> result.map_error(string.inspect),
  )
  case install_sigterm_drain(sigterm_request(name), ordinary_drain_ms) {
    Ok(Nil) -> Nil
    Error(reason) -> log.warning("sigterm: " <> reason)
  }
  // A name, not a pid: handlers keep reaching the registry across restarts.
  runtime.resume_kernels(host, registry.rewarm(process.named_subject(name), _))
  resume_transfers(config, host, name)
  let registry = process.named_subject(name)
  let instance_id = http_api.instance_id()
  let iroh_name = process.new_name("albedo_iroh")
  let boundary =
    HttpBoundary(
      instance_id,
      configured_list("ALBEDO_HTTP_ORIGINS"),
      process.named_subject(iroh_name),
      iroh.ingress(config.home),
    )
  // Load the listener's code before its start is timed: under load, finding
  // and committing each cold module can take hundreds of ms.
  boot_code.load_applications([
    atom.create("mist"),
    atom.create("glisten"),
    atom.create("gleam_http"),
    atom.create("gleam_otp"),
  ])
  // A restarted listener comes back on the port it was built with, so port 0
  // would bring it back somewhere daemon.json does not say: pick a concrete port.
  use daemon_port <- result.try(resolve_port(port))
  use intake_target <- result.try(resolve_port(webhook_port))
  use port <- result.try(
    bind_listener(
      "daemon listener on 127.0.0.1:",
      daemon_port,
      case port {
        0 -> bind_attempts
        _ -> 1
      },
      listener.Always,
      route(config, registry, boundary, _),
    ),
  )
  use intake_port <- result.try(
    bind_listener(
      "webhook intake on 127.0.0.1:",
      intake_target,
      bind_attempts,
      listener.Bounded(intake_restarts, fn() { stop_intake(config.home) }),
      intake_route(config, registry, boundary, _),
    ),
  )
  use agent_target <- result.try(resolve_port(0))
  use agent_port <- result.try(bind_listener(
    "agent bridge on 127.0.0.1:",
    agent_target,
    bind_attempts,
    listener.Bounded(intake_restarts, stop_agent_bridge),
    http_agent_mcp.route,
  ))
  // Optional metrics must never displace a configured service.
  start_metrics(metrics_config)
  iroh.supervise(config.home, port, iroh_name, boundary.iroh_ingress)
  startup.finished("services", services_began)
  webhook_intake.publish(intake_port)
  bridge.publish(agent_port)
  Ok(#(port, intake_port))
}

fn resume_transfers(
  config: Config,
  host: runtime.Runtime,
  name: process.Name(Message),
) -> Nil {
  // A move the last daemon left half way goes on from its recorded state.
  case
    moves.resume(
      config.home,
      runtime.ledger(host),
      http_transfers.adapters(host),
    )
  {
    Ok(_) -> Nil
    Error(reason) -> log.warning("moves: not resumed: " <> reason)
  }
  // An activation the last daemon left half way goes on from its receipt.
  case
    transfers.resume(
      runtime.ledger(host),
      config.home,
      http_transfers.adapters(host),
      registry.adopt(process.named_subject(name), _),
    )
  {
    Ok(_) -> Nil
    Error(reason) -> log.warning("transfers: not resumed: " <> reason)
  }
}

const listener_wait = 5000

const ordinary_drain_ms = 5000

/// What SIGTERM asks of the registry: its ordinary drain. The handler
/// outlives the registry process it was installed beside, so it reaches the
/// registry by name; one that kept the first pid would find it dead after a
/// restart and skip the drain.
pub fn sigterm_request(name: process.Name(Message)) -> fn() -> Nil {
  fn() {
    process.send(
      process.named_subject(name),
      Shutdown(False, ordinary_drain_ms),
    )
  }
}

@external(erlang, "albedo_sigterm", "install")
fn install_sigterm_drain(
  request: fn() -> Nil,
  drain_ms: Int,
) -> Result(Nil, String)

const bind_attempts = 32

/// Where the intake starts without ALBEDO_WEBHOOK_PORT.
const webhook_port = 8088

/// 8088 for the default home, so senders' urls stay put. Any other home takes
/// the port its last daemon recorded when that is outside 8088's walk, else
/// one the OS picks (0), so it never takes the default home's port.
fn default_webhook_port(home: String) -> Int {
  use <- bool.guard(home == lifecycle.default_home(), webhook_port)
  case lifecycle.recorded_webhook_port(home) {
    Ok(port) if port < webhook_port || port >= webhook_port + bind_attempts ->
      port
    _ -> 0
  }
}

/// A restarted intake that fails this many starts in a row stops for good.
const intake_restarts = 5

fn start_metrics(config: Result(Option(http_metrics.Config), String)) -> Nil {
  case config {
    Ok(None) -> Nil
    Error(reason) -> log.error("metrics disabled: " <> reason)
    Ok(Some(listener_config)) -> {
      let registry = metrics.new()
      case
        bind_listener(
          "metrics listener on 127.0.0.1:",
          listener_config.port,
          1,
          listener.Always,
          http_metrics.route(listener_config, registry, _),
        )
      {
        Ok(_) -> metrics.install(registry)
        Error(reason) -> log.error("metrics disabled: " <> reason)
      }
    }
  }
}

fn resolve_port(port: Int) -> Result(Int, String) {
  case port {
    0 -> lifecycle.free_port()
    _ -> Ok(port)
  }
}

/// Starts a listener on `port`, walking upward past ports in use (up to
/// `attempts_left`, never past 65535); any other failure ends the walk.
fn bind_listener(
  prefix: String,
  port: Int,
  attempts_left: Int,
  restarts: listener.Restarts,
  handler: fn(request.Request(mist.Connection)) ->
    response.Response(mist.ResponseData),
) -> Result(Int, String) {
  let address = prefix <> int.to_string(port)
  // A port known to be in use is skipped without starting the listener, whose
  // tree would log the failure as a crash.
  let started = case lifecycle.bind_failure(port) {
    Error(lifecycle.AddressInUse) -> Error(listener.Failed("address in use"))
    _ ->
      listener.keep(
        port,
        fn() {
          mist.new(handler)
          |> mist.bind("127.0.0.1")
          |> mist.port(port)
          |> mist.start
        },
        listener_wait,
        restarts,
      )
  }
  case started {
    Ok(Nil) -> Ok(port)
    Error(listener.TimedOut as failure) ->
      Error(address <> ": " <> listener.describe(failure))
    // The listener's tree does not say why it failed; binding the port here
    // does, and a port in use is the one reason to try the next.
    Error(listener.Failed(_)) ->
      case lifecycle.bind_failure(port) {
        Error(lifecycle.Unbindable(why)) -> Error(address <> ": " <> why)
        _ if attempts_left > 1 && port < 65_535 -> {
          log.warning(
            address <> " is in use; trying " <> int.to_string(port + 1),
          )
          bind_listener(prefix, port + 1, attempts_left - 1, restarts, handler)
        }
        _ -> Error(address <> ": address in use")
      }
  }
}

/// After the intake gives up, nothing names a port no listener holds.
fn stop_intake(home: String) -> Nil {
  webhook_intake.clear()
  lifecycle.forget_webhook_port(home)
  log.error("webhook intake stopped; restart the daemon to bring it back")
}

/// After the agent bridge gives up, agents are given no MCP address.
fn stop_agent_bridge() -> Nil {
  bridge.clear()
  log.error("agent bridge stopped; restart the daemon to bring it back")
}

/// The intake answers only the signed delivery POST; every other request is
/// refused before the daemon's routes see it.
fn intake_route(
  config: Config,
  registry: Subject(Message),
  boundary: HttpBoundary,
  req: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  case req.method, request.path_segments(req) {
    Post, ["extensions", "webhooks", "hooks", _, "deliveries"] ->
      route(config, registry, boundary, req)
    _, _ ->
      ingress_refusal(refusal.RouteNotFound(
        "route is not on the webhook intake",
      ))
  }
}

/// The daemon's own top-level routes; a service never shadows them.
/// Shutdown can close a handle after the registry admitted its request.
/// Keep this transport failure at the HTTP boundary; other panics still fail.
fn route(
  config: Config,
  registry: Subject(Message),
  boundary: HttpBoundary,
  req: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  case
    request_guard.http_request(fn() {
      handle_request(config, registry, boundary, req)
    })
  {
    Ok(response) -> http_coding.encode(req, response)
    Error(why) -> {
      log.warning(
        "daemon_unavailable: "
        <> http.method_to_string(req.method)
        <> " "
        <> req.path
        <> ": "
        <> why,
      )
      sdk_http_api.fail(
        refusal.failure(refusal.DaemonUnavailable(
          "daemon request process is unavailable",
        )),
      )
      |> response.set_header("connection", "close")
    }
  }
}

fn handle_request(
  config: Config,
  registry: Subject(Message),
  boundary: HttpBoundary,
  req: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let origin_headers =
    list.filter(req.headers, fn(header) {
      string.lowercase(header.0) == "origin"
    })
  let path = request.path_segments(req)
  let peer = request.get_header(req, http_iroh.signer_header)
  let daemon_bearer = sdk_http_api.bearer(req) == Ok(config.token)
  case path, peer, origin_headers {
    ["server", "iroh", ..], _, [_, ..] | _, Ok(_), [_, ..] ->
      http_iroh.forbidden()
    ["server", "iroh", ..], Error(_), [] ->
      route_iroh(boundary, req, path, daemon_bearer, iroh.Local)
    _, Ok(peer), [] ->
      case
        http_iroh.forwarded(
          boundary.iroh,
          boundary.iroh_ingress,
          req,
          path,
          peer,
        ),
        path
      {
        Error(reply), _ -> reply
        Ok(caller), ["server", "iroh", ..] ->
          route_iroh(boundary, req, path, True, caller)
        Ok(_), _ ->
          route_trusted(config, registry, boundary.instance_id, req, path, True)
      }
    _, Error(_), [] ->
      route_trusted(
        config,
        registry,
        boundary.instance_id,
        req,
        path,
        daemon_bearer,
      )
    _, Error(_), [#(_, origin)] ->
      case list.contains(boundary.origins, origin) {
        True -> {
          let reply = case req.method {
            Options -> preflight(req)
            _ ->
              route_trusted(
                config,
                registry,
                boundary.instance_id,
                req,
                path,
                daemon_bearer,
              )
          }
          reply
          |> response.set_header("access-control-allow-origin", origin)
          |> response.set_header(
            "access-control-expose-headers",
            "ETag, Location, Retry-After",
          )
          |> response.set_header("vary", "Origin, Accept")
        }
        False -> ingress_refusal(refusal.OriginForbidden)
      }
    _, _, _ -> ingress_refusal(refusal.RequestAuthorityInvalid)
  }
}

fn route_iroh(
  boundary: HttpBoundary,
  req: request.Request(mist.Connection),
  path: List(String),
  daemon_bearer: Bool,
  caller: iroh.Caller,
) -> response.Response(mist.ResponseData) {
  let operation = http_iroh.operation(req.method, path)
  case
    http_iroh.preauthorize(operation, boundary.iroh_ingress, req, daemon_bearer)
  {
    Ok(bearer_valid) ->
      admitted(
        bearer_valid,
        extension.Admission(extension.DaemonToken, 4096),
        req,
        http_iroh.handle(operation, boundary.iroh, caller, _),
      )
    Error(reply) -> reply
  }
}

fn route_trusted(
  config: Config,
  registry: Subject(Message),
  instance_id: String,
  req: request.Request(mist.Connection),
  path: List(String),
  bearer_valid: Bool,
) -> response.Response(mist.ResponseData) {
  case path {
    ["extensions", name, ..rest] ->
      route_extension_service(
        config,
        registry,
        instance_id,
        req,
        path,
        name,
        rest,
        bearer_valid,
      )
    _ -> routed(config, registry, instance_id, req, path, bearer_valid)
  }
}

fn route_extension_service(
  config: Config,
  registry: Subject(Message),
  instance_id: String,
  req: request.Request(mist.Connection),
  path: List(String),
  name: String,
  rest: List(String),
  bearer_valid: Bool,
) -> response.Response(mist.ResponseData) {
  case registry.host(registry) {
    Error(_) -> ingress_refusal(refusal.DaemonShuttingDown)
    Ok(host) ->
      case
        runtime.global(host)
        |> result.replace_error(Nil)
        |> result.try(extension.service(_, name))
      {
        Ok(service) -> {
          let admission = service.admission(rest, req.method)
          admitted(bearer_valid, admission, req, fn(read) {
            service.handle(daemon(config, registry, host), rest, read, req)
          })
        }
        Error(_) ->
          routed(config, registry, instance_id, req, path, bearer_valid)
      }
  }
}

fn configured_list(name: String) -> List(String) {
  albedo_env.get(name)
  |> string.split(",")
  |> list.map(string.trim)
  |> list.filter(fn(value) {
    value != ""
    && !string.contains(value, "\r")
    && !string.contains(value, "\n")
    && value != "*"
    && value != "null"
  })
}

fn preflight(
  req: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let headers =
    request.get_header(req, "access-control-request-headers")
    |> result.unwrap("")
    |> string.lowercase
    |> string.split(",")
    |> list.map(string.trim)
    |> list.filter(fn(header) { header != "" })
  let allowed_headers = [
    "authorization",
    "content-type",
    "if-match",
    "if-none-match",
    "accept",
  ]
  let method =
    request.get_header(req, "access-control-request-method")
    |> result.unwrap("")
  let allowed =
    list.contains(["GET", "PUT", "PATCH", "POST", "DELETE"], method)
    && list.all(headers, list.contains(allowed_headers, _))
  case allowed {
    False -> ingress_refusal(refusal.PreflightForbidden)
    True ->
      response.new(204)
      |> response.set_header(
        "access-control-allow-methods",
        "GET, PUT, PATCH, POST, DELETE",
      )
      |> response.set_header(
        "access-control-allow-headers",
        "Authorization, Content-Type, If-Match, If-None-Match, Accept",
      )
      |> response.set_header("access-control-max-age", "600")
      |> response.set_header("connection", "close")
      |> response.set_body(mist.Bytes(bytes_tree.from_string("")))
  }
}

pub fn route_body_limit(method: http.Method, path: List(String)) -> Int {
  case method, path {
    Put, ["sessions", _] | Patch, ["sessions", _, "configuration"] ->
      http_api.session_body_limit
    Put, ["sessions", _, "inputs", _]
    | Post, ["sessions", _, "inputs", _, "edit"]
    -> http_api.input_body_limit
    Put, ["transfers", _, "import"] | Post, ["transfers", "check"] ->
      http_transfers.manifest_limit
    Put, ["transfers", _, "import", "segments", _] -> http_transfers.chunk_limit
    Put, ["sessions", _, "uploads", _] -> http_uploads.body_limit
    _, _ -> http_api.ordinary_body_limit
  }
}

fn routed(
  config: Config,
  registry: Subject(Message),
  instance_id: String,
  req: request.Request(mist.Connection),
  path: List(String),
  bearer_valid: Bool,
) -> response.Response(mist.ResponseData) {
  let limit = route_body_limit(req.method, path)
  admitted(
    bearer_valid,
    extension.Admission(extension.DaemonToken, limit),
    req,
    fn(read) { daemon_route(config, registry, instance_id, read, req) },
  )
}

/// Authenticate before touching body bytes. Every accepted route, including
/// GET and unknown routes, consumes its known-length body at this boundary.
fn admitted(
  bearer_valid: Bool,
  admission: extension.Admission,
  req: request.Request(mist.Connection),
  next: fn(request.Request(BitArray)) -> response.Response(mist.ResponseData),
) -> response.Response(mist.ResponseData) {
  let refuse = fn(failure: sdk_http_api.Failure) {
    case admission {
      extension.Admission(..) -> ingress_failure(failure)
      extension.RelayAdmission(..) ->
        relay_error(failure.status, failure.code, failure.detail)
    }
  }
  use <- bool.lazy_guard(
    when: admission.authorization == extension.DaemonToken && !bearer_valid,
    return: fn() {
      refuse(refusal.failure(refusal.AuthenticationRequired))
      |> response.set_header("www-authenticate", "Bearer")
    },
  )
  let coding = content_coding(req.headers, admission)
  // A relay's plain bodies keep their own limit. Coded ones are held to the
  // daemon's input limit too, which bounds the decoded size.
  let limit = case admission, coding {
    extension.RelayAdmission(body_limit:, ..), Ok(Some(_))
    | extension.RelayAdmission(body_limit:, ..), Error(_)
    -> int.min(body_limit, http_api.input_body_limit)
    _, _ -> admission.body_limit
  }
  case coding, parse_body_length(req.headers, limit) {
    Error(accepted), _ -> {
      unread(admission, req, declared_length(req.headers), limit)
      refuse(refusal.failure(refusal.UnsupportedEncoding))
      |> response.set_header("accept-encoding", accepted)
    }
    Ok(_), Error(BodyTooLarge) -> {
      unread(admission, req, declared_length(req.headers), limit)
      refuse(body_length_failure(BodyTooLarge))
    }
    Ok(_), Error(reason) -> refuse(body_length_failure(reason))
    Ok(coding), Ok(length) ->
      admitted_body(admission, req, coding, length, limit, refuse, next)
  }
}

/// Relay routes take gzip as well as zstd. The error carries the codings a
/// refusal advertises.
fn content_coding(
  headers: List(#(String, String)),
  admission: extension.Admission,
) -> Result(Option(http_coding.Coding), String) {
  let relay = case admission {
    extension.RelayAdmission(..) -> True
    extension.Admission(..) -> False
  }
  let encodings =
    list.filter(headers, fn(header) {
      string.lowercase(header.0) == "content-encoding"
    })
  let coding = case encodings {
    [] -> Ok(None)
    [#(_, encoding)] ->
      case string.lowercase(trim_ows(encoding)), relay {
        "identity", _ -> Ok(None)
        "zstd", _ -> Ok(Some(http_coding.Zstd))
        "gzip", True | "x-gzip", True -> Ok(Some(http_coding.Gzip))
        _, _ -> Error(Nil)
      }
    _ -> Error(Nil)
  }
  use Nil <- result.map_error(coding)
  case relay {
    True -> "gzip, zstd"
    False -> "zstd"
  }
}

fn admitted_body(
  admission: extension.Admission,
  req: request.Request(mist.Connection),
  coding: Option(http_coding.Coding),
  length: Option(Int),
  limit: Int,
  refuse: fn(sdk_http_api.Failure) -> response.Response(mist.ResponseData),
  next: fn(request.Request(BitArray)) -> response.Response(mist.ResponseData),
) -> response.Response(mist.ResponseData) {
  let read = case length {
    // Mist reads the header itself and takes an unparsable value
    // as zero, so it gets the length without its whitespace.
    Some(length) ->
      req
      |> request.set_header("content-length", int.to_string(length))
      |> http_api.read_fixed(length)
    None -> {
      use _ <- result.try(mist.stream(req))
      http_api.read_chunked(req.body, limit)
    }
  }
  case read {
    Ok(http_api.Body(bytes: body, pipelined:)) -> {
      let size = bit_array.byte_size(body)
      let answer = case length, coding {
        Some(length), _ if size != length ->
          refuse(sdk_http_api.invalid("invalid request body"))
        _, None -> next(request.set_body(req, body))
        _, Some(coding) ->
          case http_coding.decode(body, coding, limit), admission {
            Ok(body), _ -> next(decoded(req, body))
            Error(http_coding.TooLarge), extension.RelayAdmission(..) ->
              refuse(refusal.failure(refusal.RequestBodyTooLarge))
            Error(http_coding.Malformed), extension.RelayAdmission(..) ->
              refuse(sdk_http_api.invalid(
                "request body does not decode in its content encoding",
              ))
            Error(_), extension.Admission(..) ->
              refuse(sdk_http_api.invalid(
                "request body does not decode within its limit",
              ))
          }
      }
      // The pipelined requests are gone with the bytes read past
      // this one, so the client must resend them on a new connection.
      case pipelined {
        True -> response.set_header(answer, "connection", "close")
        False -> answer
      }
    }
    Error(mist.MalformedBody) ->
      refuse(sdk_http_api.invalid("invalid request body"))
    Error(mist.ExcessBody) -> {
      unread(admission, req, None, limit)
      refuse(refusal.failure(refusal.RequestBodyTooLarge))
    }
  }
}

/// Frames the decoded body as plain so nothing past ingress decodes it again.
fn decoded(
  req: request.Request(mist.Connection),
  body: BitArray,
) -> request.Request(BitArray) {
  let headers =
    list.filter(req.headers, fn(header) {
      string.lowercase(header.0) != "content-encoding"
    })
  request.Request(..req, headers:, body:)
  |> request.set_header(
    "content-length",
    int.to_string(bit_array.byte_size(body)),
  )
}

/// Discards up to four times `limit` of an oversized relay body so a client
/// that writes before it reads sees the refusal. Other routes close unread.
fn unread(
  admission: extension.Admission,
  req: request.Request(mist.Connection),
  remaining: Option(Int),
  limit: Int,
) -> Nil {
  case admission {
    extension.RelayAdmission(..) ->
      http_api.discard(req.body, remaining, 4 * limit)
    extension.Admission(..) -> Nil
  }
}

/// The Content-Length a request declares, when it declares one number.
fn declared_length(headers: List(#(String, String))) -> Option(Int) {
  case
    list.filter(headers, fn(header) {
      string.lowercase(header.0) == "content-length"
    })
  {
    [#(_, value)] -> int.parse(string.trim(value)) |> option.from_result
    _ -> None
  }
}

type BodyLengthError {
  AmbiguousFraming
  UnsupportedTransfer
  BodyTooLarge
  InvalidContentLength
  InvalidFraming
}

fn body_length_failure(error: BodyLengthError) -> sdk_http_api.Failure {
  case error {
    AmbiguousFraming -> sdk_http_api.invalid("ambiguous request framing")
    UnsupportedTransfer -> refusal.failure(refusal.UnsupportedTransferEncoding)
    BodyTooLarge -> refusal.failure(refusal.RequestBodyTooLarge)
    InvalidContentLength -> sdk_http_api.invalid("invalid content length")
    InvalidFraming -> sdk_http_api.invalid("invalid request framing")
  }
}

/// A request's body framing: `Some(length)` for a fixed-length body and `None`
/// for a chunked one, which `http_api.read_chunked` decodes itself. Transfer
/// codings are case-insensitive (RFC 9112 section 7), and a field value
/// excludes surrounding whitespace.
pub fn body_length(
  headers: List(#(String, String)),
  limit: Int,
  failure: fn(Int, String, String) -> refusal,
) -> Result(Option(Int), refusal) {
  parse_body_length(headers, limit)
  |> result.map_error(fn(error) {
    let problem = body_length_failure(error)
    failure(problem.status, problem.code, problem.detail)
  })
}

fn parse_body_length(
  headers: List(#(String, String)),
  limit: Int,
) -> Result(Option(Int), BodyLengthError) {
  let lengths =
    list.filter(headers, fn(header) {
      string.lowercase(header.0) == "content-length"
    })
  let encodings =
    list.filter(headers, fn(header) {
      string.lowercase(header.0) == "transfer-encoding"
    })
  case has_ambiguous_framing(lengths, encodings) {
    True -> Error(AmbiguousFraming)
    False ->
      case encodings, lengths {
        [#(_, coding)], [] -> parse_transfer_encoding(coding)
        [_, ..], _ -> Error(UnsupportedTransfer)
        [], [] -> Ok(Some(0))
        [], [#(_, value)] -> parse_content_length_value(value, limit)
        _, _ -> Error(InvalidFraming)
      }
  }
}

fn has_ambiguous_framing(
  lengths: List(#(String, String)),
  encodings: List(#(String, String)),
) -> Bool {
  list.length(lengths) > 1
  || list.length(encodings) > 1
  || { lengths != [] && encodings != [] }
}

fn parse_transfer_encoding(
  coding: String,
) -> Result(Option(Int), BodyLengthError) {
  use <- bool.guard(
    string.lowercase(trim_ows(coding)) != "chunked",
    Error(UnsupportedTransfer),
  )
  Ok(None)
}

fn parse_content_length_value(
  raw: String,
  limit: Int,
) -> Result(Option(Int), BodyLengthError) {
  let value = trim_ows(raw)
  let valid =
    value != ""
    && list.all(string.to_graphemes(value), fn(digit) {
      list.contains(["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"], digit)
    })
  case valid, int.parse(value) {
    True, Ok(length) if length <= limit -> Ok(Some(length))
    True, Ok(_) -> Error(BodyTooLarge)
    _, _ -> Error(InvalidContentLength)
  }
}

/// A field value without the spaces and tabs around it.
fn trim_ows(value: String) -> String {
  case value {
    " " <> rest | "\t" <> rest -> trim_ows(rest)
    _ ->
      case string.ends_with(value, " ") || string.ends_with(value, "\t") {
        True -> trim_ows(scalars.take(value, scalars.length(value) - 1))
        False -> value
      }
  }
}

/// The body has not been consumed, so Mist must close after this response.
fn ingress_refusal(
  reason: refusal.Refusal,
) -> response.Response(mist.ResponseData) {
  ingress_failure(refusal.failure(reason))
}

fn ingress_failure(
  failure: sdk_http_api.Failure,
) -> response.Response(mist.ResponseData) {
  sdk_http_api.fail(failure)
  |> response.set_header("connection", "close")
}

fn relay_error(
  status: Int,
  code: String,
  detail: String,
) -> response.Response(mist.ResponseData) {
  sdk_http_api.reply(
    status,
    json.object([
      #("type", json.string("error")),
      #(
        "error",
        json.object([
          #("message", json.string(detail)),
          #(
            "type",
            json.string(case status >= 500 {
              True -> "server_error"
              False -> "invalid_request_error"
            }),
          ),
          #("code", json.string(code)),
          #("param", json.null()),
        ]),
      ),
    ]),
  )
  |> response.set_header("connection", "close")
}

/// Supply extension services with daemon facts and host-owned effects.
fn daemon(
  config: Config,
  registry: Subject(Message),
  host: runtime.Runtime,
) -> extension.Daemon {
  extension.Daemon(
    config.home,
    inbox.extension_inbox(),
    fn(profile, model, session) {
      use provider <- result.try(
        configuration.named(config.home, profile)
        |> result.map_error(configuration.explain),
      )
      runtime.upstream(
        host,
        session,
        config.home,
        profile,
        provider.extension,
        model,
        provider.protocol,
        None,
        None,
        False,
        None,
      )
      |> result.map_error(runtime.upstream_error_text)
    },
    fn(provider, endpoint) { runtime.model_names(host, provider, endpoint) },
    fn(snapshot) { runtime.profile_efforts_reader(host, config.home, snapshot) },
    fn(snapshot) {
      runtime.profile_model_info_reader(host, config.home, snapshot)
    },
    extension.chats(runtime.installed(host), _),
    fn() { registry.list(registry) |> result.unwrap([]) },
    fn() {
      runtime.global(host)
      |> result.map(extension.searches(_, runtime.ledger(host)))
    },
    fn() {
      runtime.global(host)
      |> result.map(extension.finders(
        _,
        runtime.ledger(host),
        "",
        runtime.key_environment(host),
      ))
    },
    bus.invalidate,
    fn(session, what) {
      moves.tell_refused(runtime.ledger(host), session, what)
    },
    fn(session) {
      moves.moved(runtime.ledger(host), session)
      |> result.unwrap(None)
      |> option.map(fn(record) { record.host })
    },
    command_state.context,
    session_control.call,
    webhook_intake.port,
    jobs.capability(config.home),
    locations.capability(),
    worktree.origins(),
    runtime.session_worktrees(host, _),
    fn(recipients) {
      linked_summaries.answer(host, recipients, linked_summaries.deadline_ms)
    },
    extension.unscoped(runtime.ledger(host)),
  )
}

fn daemon_route(
  config: Config,
  registry: Subject(Message),
  instance_id: String,
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let path = request.path_segments(req)
  case req.method, path {
    Get, ["server"] -> protocol_server(config, registry, instance_id, req)
    Post, ["server", "shutdown"] ->
      protocol_shutdown(registry, instance_id, req)
    Get, ["settings"] -> http_auth.settings(config, "", registry, req)
    Get, ["settings", "providers"] | Patch, ["settings", "providers"] ->
      http_auth.settings(config, "providers", registry, req)
    Get, ["settings", "mcp"] | Patch, ["settings", "mcp"] ->
      http_auth.settings(config, "mcp", registry, req)
    Get, ["settings", "extensions"] | Patch, ["settings", "extensions"] ->
      http_auth.settings(config, "extensions", registry, req)
    Get, ["settings", "extension_settings"]
    | Patch, ["settings", "extension_settings"]
    -> http_auth.settings(config, "extension_settings", registry, req)
    Get, ["settings", "capabilities"] | Patch, ["settings", "capabilities"] ->
      http_auth.settings(config, "capabilities", registry, req)
    Get, ["settings", "models"] | Patch, ["settings", "models"] ->
      http_auth.settings(config, "models", registry, req)
    Get, ["settings", "ui"] | Patch, ["settings", "ui"] ->
      http_auth.settings(config, "ui", registry, req)

    Get, ["storage"] -> http_resources.storage(config, registry, req)
    Get, ["usage"] -> http_resources.usage_summary(registry, req)
    Get, ["stats"] -> http_resources.stats_report(registry, req)
    Get, ["wrapped"] -> http_resources.wrapped_state(registry, req)
    Put, ["wrapped", year, "seen"] | Delete, ["wrapped", year, "seen"] ->
      http_resources.wrapped_seen(registry, year, req)
    Get, ["usage", "quota"] -> http_resources.quota_latest(registry, req)
    Get, ["usage", "quota", "history"] ->
      http_resources.quota_history(config, registry, req)
    Get, ["models"] -> http_resources.models(config, registry, req)
    Get, ["workspaces"] -> http_resources.workspaces(config, registry, req)
    Get, ["hosts"] -> http_resources.hosts(config, registry, req)
    Post, ["hosts", target, "probe"] -> http_resources.probe(target, req)
    Put, ["agent-enquiries", profile]
    | Get, ["agent-enquiries", profile]
    | Delete, ["agent-enquiries", profile]
    -> http_agent_enquiries.enquiry(config, registry, profile, req)
    Get, ["events"] -> http_events.attach(config, registry, live)
    Get, ["terminals", id] -> http_terminals.attach(registry, id, req, live)
    Delete, ["terminals", id] -> http_terminals.delete(id, req)
    Get, ["transfers", "protocol"] -> http_moves.protocol()
    Get, ["transfers", "preflight"] ->
      http_moves.preflight(config, registry, req)
    Post, ["transfers", "check"] -> http_transfers.check(config, registry, req)
    Get, ["transfers", id] -> http_moves.read(registry, id)
    Post, ["transfers", id, "finish"] -> http_moves.finish(registry, id)
    Post, ["mail", "forwarded"] -> http_forwarding.admit(registry, req)
    Post, ["mail", "forwarded", "collect"] ->
      http_forwarding.collect(registry, req)
    Post, ["transfers", id, "import", "occurrences"] ->
      http_moves.occurrences(registry, id, req)
    Post, ["sessions", id, "move"] ->
      http_moves.start(config, registry, id, req)
    Put, ["transfers", id, "import"] ->
      http_transfers.stage(config, registry, id, req)
    Get, ["transfers", id, "import"] ->
      http_transfers.staged(config, registry, id)
    Put, ["transfers", id, "import", "segments", index] ->
      http_transfers.receive(config, registry, id, index, req)
    Post, ["transfers", id, "import", "activate"] ->
      http_transfers.activate(config, registry, id, req)
    Get, ["sessions"] -> http_session_collection.read(config, registry, req)
    Put, ["sessions", id] -> http_sessions.create(config, registry, id, req)
    Post, ["sessions", id, "title-generation"] ->
      http_sessions.retitle(registry, id, req)
    Patch, ["sessions", id, "fast-mode"] ->
      http_sessions.fast_mode(registry, id, req)
    Get, ["sessions", id, "tier"] -> http_sessions.tier(registry, id, req)
    Get, ["sessions", id] ->
      http_sessions.read(config, registry, id, req, http_sessions.Snapshot)
    Patch, ["sessions", id, "configuration"] ->
      http_sessions.patch(registry, id, req)
    Get, ["sessions", id, "configuration"] ->
      http_sessions.read(config, registry, id, req, http_sessions.Configuration)
    Get, ["sessions", id, "status"] ->
      http_sessions.read(config, registry, id, req, http_sessions.Status)

    Delete, ["sessions", id] -> http_sessions.delete(config, registry, id, req)
    Put, ["sessions", id, "side-questions", question_id] ->
      http_side_questions.put(registry, id, question_id, req)
    Patch, ["sessions", id, "side-questions", question_id] ->
      http_side_questions.patch(registry, id, question_id, req)
    Post, ["sessions", id, "side-questions", question_id, "cancel"] ->
      http_side_questions.cancel(registry, id, question_id, req)
    Put, ["sessions", id, "shell-commands", command_id] ->
      http_shell_commands.put(registry, id, command_id, req)
    Get, ["sessions", id, "shell-commands", command_id] ->
      http_shell_commands.read(registry, id, command_id, req)
    Post, ["sessions", id, "shell-commands", command_id, "stop"] ->
      http_shell_commands.stop(registry, id, command_id, req)
    Get, ["sessions", id, "shell-commands", command_id, "output"] ->
      http_shell_commands.output(registry, id, command_id, req)
    Put, ["sessions", id, "inputs", input_id] ->
      http_sessions.input(config, registry, id, input_id, req)
    Put, ["sessions", id, "uploads", upload_id] ->
      http_uploads.put(config, registry, id, upload_id, req)
    Get, ["sessions", id, "inputs", input_id] ->
      http_sessions.input_read(registry, id, input_id, req)
    Post, ["sessions", id, "inputs", input_id, "cancel"] ->
      http_sessions.cancel(registry, id, input_id, req)
    Post, ["sessions", id, "inputs", input_id, "hold"] ->
      http_sessions.hold(registry, id, input_id, req)
    Delete, ["sessions", id, "inputs", input_id, "hold"] ->
      http_sessions.release(registry, id, input_id, req)
    Post, ["sessions", id, "inputs", input_id, "edit"] ->
      http_sessions.edit(config, registry, id, input_id, req)
    Post, ["sessions", id, "interrupt"] ->
      http_sessions.interrupt(registry, id, req)
    Get, ["sessions", id, "acp-plan"] -> http_acp.plan(registry, id, req)
    Put, ["sessions", id, "acp-attachment"] ->
      http_acp.attach(config, registry, id, req)
    Delete, ["sessions", id, "acp-attachment"] ->
      http_acp.release(registry, id, req)
    Post, ["sessions", id, "acp-attachment", "renew"] ->
      http_acp.renew(registry, id, req)
    Put, ["sessions", id, "acp-mcp-sign-ins", login_id] ->
      http_acp.sign_in(config, registry, id, login_id, req)
    Delete, ["sessions", id, "acp-mcp-servers", name, "sign-in"] ->
      http_acp.sign_out(registry, id, name, req)
    Put, ["sessions", id, "visits", visit_id] ->
      http_sessions.visit(config, registry, id, visit_id, req)
    Get, ["sessions", id, "history"] ->
      http_transcript.history(
        config.token,
        registry.host(registry) |> result.map(runtime.ledger),
        id,
        req,
      )
    Get, ["sessions", id, "history", "content"] ->
      http_transcript.contents(
        config.token,
        registry.host(registry) |> result.map(runtime.ledger),
        id,
        req,
      )
    Get, ["sessions", id, "history", entry_id, field] ->
      http_transcript.image(
        registry.host(registry) |> result.map(runtime.ledger),
        id,
        entry_id,
        field,
        req,
      )
    Get, ["sessions", id, "active-output", content_id] ->
      http_active_output.content(
        config,
        registry.host(registry) |> result.map(runtime.ledger),
        id,
        content_id,
        req,
      )
    Get, ["sessions", id, "context"] ->
      http_sessions.context(config, registry, id, req, http_sessions.Summary)
    Get, ["sessions", id, "requests"] ->
      http_sessions.context(config, registry, id, req, http_sessions.Requests)
    Get, ["sessions", id, "context", snapshot_id, "sections", section_id] ->
      http_sessions.context(
        config,
        registry,
        id,
        req,
        http_sessions.Section(snapshot_id, section_id),
      )
    Get, ["sessions", id, "catalog"] ->
      http_sessions.catalog(config, registry, id, req)
    Get, ["sessions", id, "files"] -> http_resources.file(registry, id, req)
    Get, ["sessions", id, "changes"] ->
      http_resources.changes(registry, id, req)
    Post, ["sessions", id, "reload"] -> http_sessions.reload(registry, id, req)
    Post, ["sessions", id, "rewind"] -> http_sessions.rewind(registry, id, req)
    Get, ["sessions", id, "media"] -> http_sessions.media(registry, id, req)
    Post, ["sessions", id, "media", "shake"] ->
      http_sessions.shake(registry, id, req)
    Post, ["sessions", id, "kernel", "upgrade"] ->
      http_sessions.upgrade(registry, id, req)
    Post, ["sessions", id, "kernel", "restart"] ->
      http_sessions.restart(registry, id, req)
    Put, ["sessions", id, "compactions", action_id]
    | Get, ["sessions", id, "compactions", action_id]
    -> http_sessions.compaction(registry, id, action_id, req)
    Get, ["auth"] -> http_auth.auth(config, registry, req)
    Put, ["auth", "keys", id] -> http_auth.keys(config, req, id)
    Put, ["auth", "logins", id] -> http_auth.login(config, registry, id, req)
    Get, ["auth", "logins", id] -> http_auth.login(config, registry, id, req)
    Patch, ["auth", "logins", id] -> http_auth.login(config, registry, id, req)
    Delete, ["auth", "logins", id] -> http_auth.login(config, registry, id, req)
    Delete, ["auth", "accounts", id] ->
      http_auth.account(config, registry, id, req)
    Patch, ["auth", "accounts", id] ->
      http_auth.account(config, registry, id, req)
    Delete, ["auth", "accounts", id, "limit"] ->
      http_auth.account_limit(config, registry, id, req)
    _, _ -> protocol_method(path)
  }
}

pub fn main() -> Nil {
  startup.finished("main entry", albedo_clock.monotonic_ms())
  let assert Ok(#(home, token)) =
    startup.measure("defaults", lifecycle.defaults)
  // Provider sign-ins, linked to the daemon like its runtime. The owner
  // guards every request, and a lost owner would strand live listeners.
  let assert Ok(oauth) = oauth_flows.start()
  let config =
    Config(
      home,
      token,
      setting("ALBEDO_IDLE_SECONDS", 10 * 60, 1, 604_800) * 1000,
      setting("ALBEDO_UNLOAD_SECONDS", 60 * 60, 1, 604_800) * 1000,
      setting("ALBEDO_KERNEL_BUDGET_MB", default_budget_mb(), 0, 1_048_576)
        * 1024,
      setting("ALBEDO_STATE_EXPIRY_SECONDS", 1_209_600, 1, 31_536_000),
      setting("ALBEDO_IMAGE_RETENTION_SECONDS", 2_592_000, 1, 31_536_000),
      setting("ALBEDO_SCHEDULE_TICK_MS", 15_000, 50, 60_000),
      oauth,
      lifecycle.shutdown,
    )
  // Pressure is known from the first kernel, not from the first sweep.
  host_memory.set_kernel_budget(config.budget_kb)
  case startup.measure("home lock", fn() { claim_home(home) }) {
    Ok(_) -> Nil
    Error(sqlight.SqlightError(code: sqlight.Busy, ..))
    | Error(sqlight.SqlightError(code: sqlight.Locked, ..)) ->
      lifecycle.refuse_home(home)
    Error(error) -> {
      // nolint: avoid_panic -- Fatal daemon boot refusal when home lock fails unexpectedly.
      panic as error.message
    }
  }
  // Capture the shipment identity before code paths move into the home cache.
  let _digest = startup.measure("build digest", build_identity.build_digest)
  startup.measure("preserve code", fn() { boot_code.prepare(home) })
  let installed = startup.measure("extension declarations", extensions.defaults)
  // Before anything opens storage: a home a newer build upgraded past what
  // this one can read is refused, unwritten.
  case registry.check_storage(home, installed.extensions) {
    Ok(registry.Ready) -> Nil
    Ok(registry.Refused(names)) ->
      lifecycle.refuse_storage(migration.refusal(names))
    Error(reason) -> {
      // nolint: avoid_panic -- Fatal daemon boot refusal when migration record cannot be checked.
      panic as { "could not check the migration record: " <> reason }
    }
  }
  // A fixed port gives services such as the proxy a stable base url.
  let #(port, webhook_port) = case
    start(
      config,
      installed,
      setting("ALBEDO_PORT", 0, 0, 65_535),
      setting("ALBEDO_WEBHOOK_PORT", default_webhook_port(home), 0, 65_535),
    )
  {
    Ok(ports) -> ports
    Error(message) -> {
      // nolint: avoid_panic -- Fatal daemon boot refusal when core runtime or HTTP server cannot start.
      panic as message
    }
  }
  // Before readiness, so a client that sees the daemon can already inspect it.
  inspection.start(home)
  watch_stalls()
  let assert Ok(_) =
    startup.measure("publish readiness", fn() {
      lifecycle.ready(home, port, webhook_port, token)
    })
  // A failed disk snapshot falls back to background preloading.
  boot_code.start()
  lifecycle.watch_parent(albedo_env.get("ALBEDO_PARENT_PID"))
  process.sleep_forever()
}

/// What live kernels may take before the least recently used are released:
/// a tenth of physical memory, at most 256 MiB, room for one person's few
/// working agents.
fn default_budget_mb() -> Int {
  case host_memory.physical_memory_mb() {
    0 -> 256
    total -> int.min(256, total / 10)
  }
}

/// An operator's limit, clamped to a range this daemon can honour.
fn setting(name: String, fallback: Int, low: Int, high: Int) -> Int {
  case int.parse(string.trim(albedo_env.get(name))) {
    Ok(value) -> int.clamp(value, low, high)
    Error(_) -> fallback
  }
}

/// Takes an exclusive SQLite lock on `home` for the life of the calling
/// process. Startup resumes saved sessions, so a second daemon on the same home
/// would run every in-flight turn twice. Offline cleanup takes the same lock
/// before revalidation and holds it through deletion and vacuum. Neither owner
/// commits the transaction or replaces the lock file. The OS drops the lock
/// when its owner exits, so a crashed owner never leaves it stale.
pub fn claim_home(home: String) -> Result(Nil, sqlight.Error) {
  // Percent encoding keeps non-ASCII filesystem paths intact through the
  // SQLite driver's filename boundary, including for standalone maintenance.
  use connection <- result.try(sqlight.open(
    "file:" <> uri.percent_encode(home <> "/daemon.lock"),
  ))
  case
    // The transaction is never committed: holding it open keeps the exclusive
    // lock, and a refused BEGIN leaves no lock behind on its connection.
    server_sql.claim_home(db: connection)
  {
    Ok(_) -> Ok(lifecycle.hold(connection))
    Error(error) -> {
      let _closed = albedo_sqlite.close(connection)
      Error(error)
    }
  }
}

fn watch_stalls() -> process.Pid {
  stalls.start(stalls.defaults())
}

fn protocol_method(path: List(String)) -> response.Response(mist.ResponseData) {
  let methods = case path {
    ["server"]
    | ["storage"]
    | ["usage"]
    | ["stats"]
    | ["wrapped"]
    | ["usage", "quota"]
    | ["usage", "quota", "history"]
    | ["models"]
    | ["workspaces"]
    | ["hosts"]
    | ["auth"]
    | ["sessions"]
    | ["events"] -> Some("GET")
    ["terminals", _] -> Some("GET, DELETE")
    ["wrapped", _, "seen"] -> Some("PUT, DELETE")
    ["agent-enquiries", _] -> Some("GET, PUT, DELETE")
    ["settings"] -> Some("GET")
    ["settings", "providers"]
    | ["settings", "mcp"]
    | ["settings", "extensions"]
    | ["settings", "extension_settings"]
    | ["settings", "capabilities"]
    | ["settings", "models"]
    | ["settings", "ui"] -> Some("GET, PATCH")
    ["sessions", _] -> Some("GET, PUT, DELETE")
    ["sessions", _, "configuration"] -> Some("GET, PATCH")
    ["sessions", _, "fast-mode"] -> Some("PATCH")
    ["sessions", _, "tier"] -> Some("GET")
    ["sessions", _, "compactions", _] -> Some("GET, PUT")
    ["sessions", _, "status"]
    | ["sessions", _, "requests"]
    | ["sessions", _, "media"]
    | ["sessions", _, "acp-plan"]
    | ["sessions", _, "context", _, "sections", _] -> Some("GET")
    ["sessions", _, "acp-attachment"] -> Some("PUT, DELETE")
    ["sessions", _, "side-questions", _] -> Some("PUT, PATCH")
    ["sessions", _, "side-questions", _, "cancel"] -> Some("POST")
    ["sessions", _, "shell-commands", _] -> Some("GET, PUT")
    ["sessions", _, "shell-commands", _, "output"] -> Some("GET")
    ["sessions", _, "shell-commands", _, "stop"] -> Some("POST")
    ["sessions", _, "inputs", _] -> Some("GET, PUT")
    ["sessions", _, "uploads", _] | ["sessions", _, "acp-mcp-sign-ins", _] ->
      Some("PUT")
    ["sessions", _, "inputs", _, "hold"] -> Some("POST, DELETE")
    ["sessions", _, "acp-mcp-servers", _, "sign-in"] -> Some("DELETE")
    ["sessions", _, "visits", _] -> Some("PUT")
    ["transfers", "check"]
    | ["server", "shutdown"]
    | ["hosts", _, "probe"]
    | ["sessions", _, "interrupt"]
    | ["sessions", _, "title-generation"]
    | ["sessions", _, "media", "shake"]
    | ["sessions", _, "rewind"]
    | ["sessions", _, "move"]
    | ["sessions", _, "acp-attachment", "renew"]
    | ["sessions", _, "inputs", _, "cancel"]
    | ["sessions", _, "inputs", _, "edit"]
    | ["sessions", _, "reload"]
    | ["sessions", _, "kernel", "upgrade"]
    | ["sessions", _, "kernel", "restart"]
    | ["transfers", _, "finish"]
    | ["transfers", _, "import", "occurrences"]
    | ["transfers", _, "import", "activate"]
    | ["mail", "forwarded"]
    | ["mail", "forwarded", "collect"] -> Some("POST")
    ["sessions", _, "history"]
    | ["sessions", _, "history", "content"]
    | ["sessions", _, "history", _, _]
    | ["sessions", _, "active-output", _]
    | ["sessions", _, "context"]
    | ["sessions", _, "files"]
    | ["sessions", _, "changes"]
    | ["sessions", _, "catalog"]
    | ["transfers", "protocol"]
    | ["transfers", "preflight"]
    | ["transfers", _] -> Some("GET")
    ["transfers", _, "import"] -> Some("GET, PUT")
    ["transfers", _, "import", "segments", _] -> Some("PUT")
    ["auth", "logins", _] -> Some("GET, PUT, PATCH, DELETE")
    ["auth", "accounts", _] | ["auth", "keys", _] -> Some("DELETE")
    ["auth", "accounts", _, "limit"] -> Some("DELETE")
    _ -> None
  }
  case methods {
    Some(methods) ->
      sdk_http_api.fail(refusal.failure(refusal.MethodNotAllowed))
      |> response.set_header("allow", methods)
    None -> sdk_http_api.fail(refusal.failure(refusal.ResourceNotFound))
  }
}

/// Notices as #(id, kind, message). A removed runtime is named per instance,
/// so dismissing it for one daemon leaves it visible for the next one in the
/// same state.
fn server_notices(instance_id: String) -> List(wire_server.ServerNoticesItem) {
  let removed = case boot_code.runtime_removed() {
    True -> [
      wire_server.ServerNoticesItem(
        id: "runtime-removed-" <> instance_id,
        kind: wire_server.ServerNoticesItemKindWarning,
        message: "The Erlang install this daemon started from was removed, probably by a package upgrade. Restart the daemon (albedo daemon --stop) to run on the current one.",
      ),
    ]
    False -> []
  }
  let migrated =
    credentials.migrated()
    |> list.take(100)
    |> list.map(fn(file) {
      wire_server.ServerNoticesItem(
        id: "credentials-migrated-" <> file,
        kind: wire_server.ServerNoticesItemKindMigration,
        message: "Credentials from "
          <> file
          <> " were moved; the original file is in backups.",
      )
    })
  list.append(removed, migrated)
}

/// How long `GET /server` waits for each part a slow disk can delay.
const handshake_extras_ms = 1500

fn dismissed_notices(
  home: String,
) -> Result(List(String), sdk_http_api.Failure) {
  use ui <- result.try(
    settings.observe_group(home, "ui", [], None, fn(_) { True })
    |> result.map_error(http_api.native_failure),
  )
  json.parse(
    ui.value,
    decode.field(
      "dismissed_notices",
      decode.list(decode.string),
      decode.success,
    ),
  )
  |> result.replace_error(
    refusal.failure(refusal.SettingsUnavailable(
      "saved notice preferences are unavailable",
    )),
  )
}

fn protocol_server(
  config: Config,
  registry: Subject(Message),
  instance_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use host <- result.try(
      registry.host(registry)
      |> result.replace_error(refusal.failure(refusal.DaemonShuttingDown)),
    )
    // Clients find a live daemon through this answer, so a notice list that a
    // slow disk or a held settings lock delays is left out of it rather than
    // making the daemon look dead.
    use dismissed <- result.try(
      case
        within.run(handshake_extras_ms, fn() { dismissed_notices(config.home) })
      {
        Ok(found) -> found
        Error(Nil) -> Ok([])
      },
    )
    use enabled <- result.try(
      runtime.global(host) |> result.map_error(refusal.unavailable),
    )
    let service_names =
      list.filter_map(enabled, fn(item) {
        case extension.service(enabled, item.name) {
          Ok(_) -> Ok(item.name)
          Error(_) -> Error(Nil)
        }
      })
    Ok(sdk_http_api.reply(
      200,
      wire_server.encode_server(server_payload(
        instance_id,
        service_names,
        dismissed,
      )),
    ))
  }
  http_api.answer(outcome)
}

fn server_payload(
  instance_id: String,
  service_names: List(String),
  dismissed: List(String),
) -> wire_server.Server {
  let capabilities =
    [
      "side_questions",
      "durable_inputs",
      "session_replay",
      "collection_invalidation",
      "tool_progress",
      "storage_report",
      "usage_summary",
      "stats",
      "context",
      "catalog",
      "settings",
      "workspace_browsing",
      "file_reading",
      "checkout_changes",
      "host_probes",
      "provider_auth",
      "agent_enquiries",
      "history_rewind",
      "zstd_requests",
      "acp_attachment",
    ]
    |> list.map(fn(name) {
      #(name, case name {
        "side_questions" | "session_replay" -> 2
        "acp_attachment" -> 3
        _ -> 1
      })
    })
    |> dict.from_list
  wire_server.Server(
    instance_id:,
    pid: Some(lifecycle.os_pid()),
    state: wire_server.ServerStateReady,
    capabilities:,
    build: case albedo_env.get("ALBEDO_BUILD") {
      "" -> None
      build -> Some(build)
    },
    digest: case build_identity.build_digest() {
      "" -> None
      digest -> Some(digest)
    },
    api_digest: Some(api_digest.digest),
    extensions: list.map(service_names, fn(name) {
      wire_server.ServerExtensionsItem(name:, version: 1)
    }),
    notices: server_notices(instance_id)
      |> list.filter(fn(notice) { !list.contains(dismissed, notice.id) }),
  )
}

fn protocol_shutdown(
  registry: Subject(Message),
  instance_id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let outcome = {
    use _ <- result.try(http_api.json_parameters(req, []))
    use supplied <- result.try(
      sdk_http_api.body(req, ["instance_id", "timeout_ms", "stop_kernels"], {
        use instance <- decode.field("instance_id", decode.string)
        use timeout <- decode.optional_field(
          "timeout_ms",
          ordinary_drain_ms,
          decode.int,
        )
        use kernels <- decode.optional_field("stop_kernels", False, decode.bool)
        decode.success(#(instance, timeout, kernels))
      }),
    )
    use _ <- result.try(
      case supplied.0 == instance_id && supplied.1 > 0 && supplied.1 <= 30_000 {
        True -> Ok(Nil)
        False -> Error(refusal.failure(refusal.InstanceChanged))
      },
    )
    let _scheduled =
      albedo_clock.send_after(registry, 100, Shutdown(supplied.2, supplied.1))
    Ok(sdk_http_api.reply(
      202,
      wire_server.encode_shutdown(wire_server.Shutdown(instance_id:)),
    ))
  }
  http_api.answer(outcome)
}
