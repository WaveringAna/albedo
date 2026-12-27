//// Transfer routes a target answers to a source's move driver: the
//// preflight check, staging, segments, and activation. All answer under the
//// daemon token. Each route's work is a function of a `Target`, so a test
//// can serve a source's relay from an in-process daemon.

import albedo/platform/network/webhook_intake
import albedo/platform/refusal
import albedo/records/transfer/transfer as core_transfer
import albedo/records/transfer/transfers
import albedo/runtime
import albedo/session/registry
import albedo/session/registry/child_models
import albedo_clock
import albedo_model as types
import albedo_sdk/http_api as sdk_http_api
import albedo_sdk/profiles as configuration
import albedo_sdk/transfer
import gleam/bit_array
import gleam/bool
import gleam/dynamic/decode
import gleam/erlang/process.{type Subject}
import gleam/http/request
import gleam/http/response
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import mist

/// The largest manifest a target takes.
pub const manifest_limit = 4_194_304

/// The largest segment chunk a target takes.
pub const chunk_limit = transfer.chunk_bytes

/// How long an activation answer waits for the import to go live, so a
/// small move needs no poll.
const activation_wait_ms = 10_000

const activation_poll_ms = 50

/// Every owner's transfer declarations: the core's, then each installed
/// extension's.
pub fn adapters(host: runtime.Runtime) -> List(transfer.Adapter) {
  core_transfer.adapters(runtime.installed(host))
}

/// The daemon a source's move reaches: its runtime and home, which profiles
/// here offer which models (`child_models.fits`), the origin of its intake
/// listener, and how a session that went live here is adopted.
pub type Target {
  Target(
    host: runtime.Runtime,
    home: String,
    fits: fn(List(#(String, String, String))) -> List(child_models.Fit),
    intake: fn() -> Option(String),
    adopt: fn(String) -> Nil,
  )
}

/// This daemon as a move's target.
fn target(
  host: runtime.Runtime,
  home: String,
  adopt: fn(String) -> Nil,
) -> Target {
  Target(
    host:,
    home:,
    fits: child_models.fits(host, home, _),
    intake: fn() { webhook_intake.url("") },
    adopt:,
  )
}

/// A route's answer: its status and JSON body. A 4xx body carries the
/// problem fields.
pub type Reply =
  #(Int, json.Json)

fn failure(error: transfers.Refusal) -> sdk_http_api.Failure {
  refusal.failure(refusal.Transfer(error.code, error.detail))
}

/// Every answer, a refusal too, names this daemon's transfer protocol, so a
/// source tells an answer from an older daemon, which names none, from
/// another refusal.
fn answer(
  outcome: Result(Reply, sdk_http_api.Failure),
) -> response.Response(mist.ResponseData) {
  case outcome {
    Ok(#(code, body)) if code >= 400 ->
      sdk_http_api.reply(code, body)
      |> response.set_header("content-type", "application/problem+json")
    Ok(#(code, body)) -> sdk_http_api.reply(code, body)
    Error(failure) ->
      sdk_http_api.reply(failure.status, problem(failure))
      |> response.set_header("content-type", "application/problem+json")
  }
}

/// A refusal's body as a source reads it: the problem and the protocol.
pub fn problem(failure: sdk_http_api.Failure) -> json.Json {
  problem_with(failure, [])
}

fn problem_with(
  failure: sdk_http_api.Failure,
  fields: List(#(String, json.Json)),
) -> json.Json {
  json.object(
    list.flatten([
      [#("protocol", json.int(transfer.protocol))],
      fields,
      sdk_http_api.problem_fields(failure),
    ]),
  )
}

fn reached(
  config: registry.Config,
  registry: Subject(registry.Message),
) -> Result(Target, sdk_http_api.Failure) {
  registry.host(registry)
  |> result.map(target(_, config.home, registry.adopt(registry, _)))
  |> result.map_error(refusal.failure)
}

// ---- routes -----------------------------------------------------------------

/// `POST /transfers/check` with a source's row shapes and the profile and
/// model each session it would move runs on (`transfers.encode_shape`).
pub fn check(
  config: registry.Config,
  registry: Subject(registry.Message),
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  answer({
    use _ <- result.try(sdk_http_api.parameters(req, []))
    use _ <- result.try(sdk_http_api.json_body(req))
    use text <- result.try(utf8(req, "shape"))
    use target <- result.try(reached(config, registry))
    check_shape(target, text)
  })
}

/// `PUT /transfers/{id}/import?workspace=` with the source's manifest as the
/// body; `workspace` is the absolute path the sessions activate into.
pub fn stage(
  config: registry.Config,
  registry: Subject(registry.Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  answer({
    use parameters <- result.try(sdk_http_api.parameters(req, ["workspace"]))
    use workspace <- result.try(
      list.key_find(parameters, "workspace")
      |> result.replace_error(sdk_http_api.invalid("workspace is required")),
    )
    use _ <- result.try(sdk_http_api.json_body(req))
    use text <- result.try(utf8(req, "manifest"))
    use target <- result.try(reached(config, registry))
    stage_import(target, id, workspace, text)
  })
}

/// `GET /transfers/{id}/import`: what has arrived, to resume from.
pub fn staged(
  config: registry.Config,
  registry: Subject(registry.Message),
  id: String,
) -> response.Response(mist.ResponseData) {
  answer({
    use target <- result.try(reached(config, registry))
    import_status(target, id)
  })
}

/// `PUT /transfers/{id}/import/segments/{index}?offset=` with raw bytes.
pub fn receive(
  config: registry.Config,
  registry: Subject(registry.Message),
  id: String,
  index: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  answer({
    use #(index, offset) <- result.try(position(index, req))
    use target <- result.try(reached(config, registry))
    receive_chunk(target, id, index, offset, req.body)
  })
}

/// The fields of an activation. A daemon refuses a body with any other, so a
/// source can't add one here without breaking moves to an older target.
pub const activation_fields = ["protocol", "sessions", "profiles", "family"]

/// `POST /transfers/{id}/import/activate` with a `transfers.ActivateRequest`.
pub fn activate(
  config: registry.Config,
  registry: Subject(registry.Message),
  id: String,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  answer({
    use request <- result.try(sdk_http_api.body(
      req,
      activation_fields,
      transfers.activate_request_decoder(),
    ))
    use target <- result.try(reached(config, registry))
    activate_import(target, id, request)
  })
}

fn utf8(
  req: request.Request(BitArray),
  what: String,
) -> Result(String, sdk_http_api.Failure) {
  bit_array.to_string(req.body)
  |> result.replace_error(sdk_http_api.invalid(what <> " is not UTF-8"))
}

fn position(
  index: String,
  req: request.Request(BitArray),
) -> Result(#(Int, Int), sdk_http_api.Failure) {
  use parameters <- result.try(sdk_http_api.parameters(req, ["offset"]))
  use offset <- result.try(case list.key_find(parameters, "offset") {
    Error(_) -> Ok(0)
    Ok(text) ->
      int.parse(text)
      |> result.replace_error(sdk_http_api.invalid("offset must be an integer"))
  })
  case int.parse(index) {
    Ok(index) if index >= 0 && offset >= 0 -> Ok(#(index, offset))
    _ -> Error(sdk_http_api.invalid("segment and offset must be non-negative"))
  }
}

// ---- what each route does ---------------------------------------------------

/// Whether this daemon would stage what the shape describes, refusing as
/// staging would (it reads table columns and nothing else), and whether each
/// session named can run here: 200 with this daemon's protocol and one fit
/// per session. `takes_unfit` says a session that can't run here yet moves
/// all the same, which a daemon from before that rule refuses.
pub fn check_shape(
  target: Target,
  text: String,
) -> Result(Reply, sdk_http_api.Failure) {
  use wants <- result.try(
    json.parse(
      text,
      decode.optional_field(
        "sessions",
        [],
        decode.list(transfers.want_decoder()),
        decode.success,
      ),
    )
    |> result.replace_error(sdk_http_api.invalid("the shape does not parse")),
  )
  use _ <- result.try(
    transfers.check(
      runtime.ledger(target.host),
      adapters(target.host),
      quarantined(target.host),
      text,
    )
    |> result.map_error(failure),
  )
  Ok(#(
    200,
    json.object([
      #("protocol", json.int(transfer.protocol)),
      #("sessions", json.array(target.fits(wants), fit_json)),
      #("takes_unfit", json.bool(True)),
    ]),
  ))
}

pub fn stage_import(
  target: Target,
  id: String,
  workspace: String,
  manifest: String,
) -> Result(Reply, sdk_http_api.Failure) {
  transfers.stage(
    runtime.ledger(target.host),
    target.home,
    adapters(target.host),
    quarantined(target.host),
    id,
    manifest,
    workspace,
  )
  |> result.map(status_reply(target, 200, _))
  |> result.map_error(failure)
}

pub fn import_status(
  target: Target,
  id: String,
) -> Result(Reply, sdk_http_api.Failure) {
  transfers.status(runtime.ledger(target.host), target.home, id)
  |> result.map(status_reply(target, 200, _))
  |> result.map_error(failure)
}

pub fn receive_chunk(
  target: Target,
  id: String,
  index: Int,
  offset: Int,
  bytes: BitArray,
) -> Result(Reply, sdk_http_api.Failure) {
  transfers.receive(
    runtime.ledger(target.host),
    target.home,
    id,
    index,
    offset,
    bytes,
  )
  |> result.map(status_reply(target, 200, _))
  |> result.map_error(failure)
}

/// Starts or resumes making the import live. An import still staging is
/// verified first, as `transfers.ready` does; one not live yet that switches
/// a session to a profile it can't run on here is refused (422
/// profile_unavailable, with each session's fit) before anything applies, as
/// is one that names no profile. A session on its own profile goes live all
/// the same: without the profile here its input waits for a sign-in, and a
/// profile that does not list its model is still asked for it. Answers once the import is live (200) or
/// after `activation_wait_ms` (202, to poll); a repeat is harmless.
pub fn activate_import(
  target: Target,
  id: String,
  request: transfers.ActivateRequest,
) -> Result(Reply, sdk_http_api.Failure) {
  let ledger = runtime.ledger(target.host)
  use <- protocol_guard(request.protocol)
  use found <- result.try(
    transfers.status(ledger, target.home, id) |> result.map_error(failure),
  )
  let fresh = case found.state {
    transfers.Staging | transfers.Ready -> True
    _ -> False
  }
  let checked = case fresh {
    True -> runnable(target, request)
    False -> Ok([])
  }
  case checked {
    Error(refused) -> Ok(refused)
    Ok(profiles) -> {
      use _ <- result.try(case found.state {
        transfers.Staging ->
          transfers.ready(ledger, target.home, id)
          |> result.replace(Nil)
          |> result.map_error(failure)
        _ -> Ok(Nil)
      })
      use _ <- result.try(
        transfers.activate(
          ledger,
          target.home,
          adapters(target.host),
          id,
          profiles,
          request.family,
          target.adopt,
        )
        |> result.map_error(failure),
      )
      use status <- result.map(
        settled(target, id, albedo_clock.monotonic_ms() + activation_wait_ms)
        |> result.map_error(failure),
      )
      case status.state {
        transfers.Active -> status_reply(target, 200, status)
        _ -> status_reply(target, 202, status)
      }
    }
  }
}

fn protocol_guard(
  theirs: Int,
  next: fn() -> Result(Reply, sdk_http_api.Failure),
) -> Result(Reply, sdk_http_api.Failure) {
  use <- bool.guard(theirs == transfer.protocol, next())
  Error(
    failure(transfers.Refusal(
      "transfer_protocol",
      "the source speaks transfer protocol "
        <> int.to_string(theirs)
        <> "; this daemon speaks "
        <> int.to_string(transfer.protocol),
    )),
  )
}

/// The import once it is live, has stopped with an error, or `deadline`
/// (monotonic ms) passed.
fn settled(
  target: Target,
  id: String,
  deadline: Int,
) -> Result(transfers.Status, transfers.Refusal) {
  use status <- result.try(transfers.status(
    runtime.ledger(target.host),
    target.home,
    id,
  ))
  case status.state, status.error {
    transfers.Importing, None | transfers.Installing, None ->
      case albedo_clock.monotonic_ms() < deadline {
        True -> {
          albedo_clock.sleep(activation_poll_ms)
          settled(target, id, deadline)
        }
        False -> Ok(status)
      }
    _, _ -> Ok(status)
  }
}

/// The profile switches to apply, (session, profile, protocol), once no
/// session the request names has to be refused; else the 422 that says which
/// has, with every session's fit. One that can't run here is refused unless
/// the request allows it (`unfit`) and it keeps a profile of its own.
fn runnable(
  target: Target,
  request: transfers.ActivateRequest,
) -> Result(List(#(String, String, String)), Reply) {
  let wants = request.sessions
  let fits = target.fits(wants)
  let unavailable = fn(detail) {
    #(
      422,
      problem_with(failure(transfers.Refusal("profile_unavailable", detail)), [
        #("sessions", json.array(fits, fit_json)),
      ]),
    )
  }
  let waits = fn(fit: child_models.Fit) {
    list.contains(request.unfit, fit.session)
    && fit.profile != ""
    && result.is_error(list.key_find(request.profiles, fit.session))
  }
  case list.find(fits, fn(fit) { !fit.ok && !waits(fit) }) {
    Ok(fit) if fit.has_profile ->
      Error(unavailable(
        fit.session
        <> ": this daemon's "
        <> fit.profile
        <> " profile does not list "
        <> fit.model,
      ))
    Ok(fit) ->
      Error(unavailable(
        fit.session <> ": this daemon has no " <> fit.profile <> " profile",
      ))
    Error(_) ->
      list.try_map(request.profiles, fn(pair) {
        let #(session, profile) = pair
        case
          list.any(wants, fn(want) { want.0 == session && want.1 == profile }),
          configuration.named(target.home, profile)
        {
          True, Ok(provider) ->
            Ok(#(session, profile, types.protocol_name(provider.protocol)))
          _, _ ->
            Error(unavailable(
              session <> ": not checked to run on " <> profile <> " here",
            ))
        }
      })
  }
}

// ---- wire values -------------------------------------------------------------

/// The extensions built in here that failed to load.
fn quarantined(host: runtime.Runtime) -> List(String) {
  runtime.quarantined(host) |> list.map(fn(found) { found.name })
}

fn fit_json(fit: child_models.Fit) -> json.Json {
  let problem = case fit.ok, fit.has_profile {
    True, _ -> None
    False, False -> Some("no_profile")
    False, True -> Some("no_model")
  }
  json.object([
    #("session_id", json.string(fit.session)),
    #("ok", json.bool(fit.ok)),
    #("profile", json.string(fit.profile)),
    #("model", json.string(fit.model)),
    #("problem", json.nullable(problem, json.string)),
    #("alternatives", json.array(fit.alternatives, json.string)),
  ])
}

/// An import's status. `intake_url`, the origin of this daemon's intake
/// listener, is there once the import is live, for the source to name each
/// binding's url here.
fn status_reply(target: Target, code: Int, status: transfers.Status) -> Reply {
  let intake = case status.state {
    transfers.Active -> target.intake()
    _ -> None
  }
  #(
    code,
    json.object([
      #("protocol", json.int(transfer.protocol)),
      #("state", json.string(transfers.state_name(status.state))),
      #("bytes", json.int(status.bytes)),
      #("received", json.array(status.received, json.int)),
      #("session_id", json.string(status.session)),
      #("lost", json.array(status.lost, json.string)),
      #(
        "error",
        json.nullable(status.error, fn(refusal) {
          json.object([
            #("code", json.string(refusal.code)),
            #("detail", json.string(refusal.detail)),
          ])
        }),
      ),
      #("intake_url", json.nullable(intake, json.string)),
    ]),
  )
}
