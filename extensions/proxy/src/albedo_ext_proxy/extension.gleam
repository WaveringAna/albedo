//// An OpenAI-compatible endpoint over every saved profile. Each request
//// carries its conversation, which is projected onto the profile's upstream
//// and streamed back as Chat Completions. The one state kept between
//// requests is each tool-calling turn's native output (`turns`), saved under
//// a token its first call id carries, so a later request replays it.

import albedo_clock

import albedo_bytes/digest
import albedo_bytes/ids
import albedo_env
import albedo_env/log
import albedo_ext_proxy/chains
import albedo_ext_proxy/chat
import albedo_ext_proxy/files
import albedo_ext_proxy/generated/sql/chains_sql
import albedo_ext_proxy/generated/sql/files_sql
import albedo_ext_proxy/generated/sql/turns_sql
import albedo_ext_proxy/messages
import albedo_ext_proxy/relay
import albedo_ext_proxy/responses
import albedo_ext_proxy/transfer
import albedo_ext_proxy/turns
import albedo_model as types
import albedo_model/refusal
import albedo_process
import albedo_sdk/capability
import albedo_sdk/extension
import albedo_sdk/http_api
import albedo_sdk/local_agent
import albedo_sdk/network_context
import albedo_sdk/profiles as configuration
import albedo_sdk/projection
import albedo_sdk/python_repair
import albedo_sdk/settings
import albedo_wire/proxy as schema
import albedo_wire_params as params
import albedo_wire_router as router
import gleam/bool
import gleam/bytes_tree
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/http.{type Method}
import gleam/http/request
import gleam/http/response
import gleam/json.{type Json}
import gleam/list
import gleam/option
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/string_tree
import gleam/uri
import mist

fn config() -> settings.Section(List(String)) {
  let profiles =
    settings.optional_text(
      "acpProfiles",
      "shared ACP profiles",
      "Anyone with the proxy key can start these local agents. Separate profile names with commas.",
    )
  settings.section(
    "proxy",
    "proxy",
    settings.ModelsAndCaching,
    [settings.field(profiles)],
    {
      use names <- settings.value(profiles)
      decode.success(
        string.split(option.unwrap(names, ""), ",")
        |> list.map(string.trim)
        |> list.filter(fn(name) { name != "" })
        |> list.unique,
      )
    },
    Ok,
  )
}

fn agents(
  daemon: extension.Daemon,
) -> Result(#(List(String), local_agent.Agents), Nil) {
  use profiles <- result.try(
    settings.sections(daemon.home)
    |> result.try(settings.parse_section(_, config()))
    |> result.replace_error(Nil),
  )
  use <- bool.guard(profiles == [], Error(Nil))
  use agents <- result.map(daemon.local_agents() |> result.replace_error(Nil))
  #(profiles, agents)
}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "proxy",
    "OpenAI Chat Completions and Anthropic Messages at /extensions/proxy/v1 for every saved provider profile",
    [],
    [
      extension.SettingsPlugin(settings.declaration(config())),
      extension.ServicePlugin(extension.Service(admission, handle)),
      extension.TransferPlugin(transfer.adapter()),
    ],
    extension.schema_initialise(fn(db) {
      use _ <- result.try(turns_sql.initialise_schema(db))
      use _ <- result.try(files_sql.initialise_schema(db))
      chains_sql.initialise_schema(db)
    }),
    tables: list.flatten([turns.tables, files.tables, chains.tables]),
    uses:,
  )
}

/// Some clients leave slashes in a provider/model ID unescaped. Treat the
/// rest of a model lookup as the single identifier in the contract.
fn proxy_route(
  method: Method,
  path: List(String),
) -> Result(router.Route, router.Failure) {
  let path = case path {
    ["v1", "models", first, ..rest] -> [
      "v1",
      "models",
      string.join([first, ..rest], "/"),
    ]
    _ -> path
  }
  http_api.route("proxy", method, path)
}

fn admission(path: List(String), method: Method) -> extension.Admission {
  let authorization = case allow_anonymous() {
    True -> extension.LocalAccess
    False -> extension.DaemonToken
  }
  case proxy_route(method, path) {
    Ok(router.UpgradeProxyAcp) ->
      extension.RelayAdmission(extension.DaemonToken, 0)
    Ok(router.ListProxyModels)
    | Ok(router.GetProxyModel(..))
    | Ok(router.ListProxyFiles)
    | Ok(router.GetProxyFile(..))
    | Ok(router.DeleteProxyFile(..)) ->
      extension.RelayAdmission(authorization, 65_536)
    Ok(router.CreateProxyCompletion)
    | Ok(router.CreateProxyMessage)
    | Ok(router.CreateProxyResponse)
    | Ok(router.UploadProxyFile) ->
      extension.RelayAdmission(authorization, body_limit)
    _ -> extension.Admission(extension.DaemonToken, 65_536)
  }
}

/// The proxy reads a body of any size: a cap is opt-in, at the Go front
/// (`albedo proxy --max-request-bytes`). Ingress needs a number, so this is
/// one no body reaches.
const body_limit = 9_007_199_254_740_991

fn allow_anonymous() -> Bool {
  albedo_env.get("ALBEDO_PROXY_ALLOW_ANONYMOUS") == "1"
}

fn handle(
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let selected = proxy_route(req.method, path)
  // Anthropic SDKs send beta on these paths. Check queries before 405 and
  // keep accepting the listing parameters on uploads as well.
  let query = case path, selected {
    ["v1", "files"], _ -> http_api.route_query(req, router.ListProxyFiles)
    _, Ok(route) -> http_api.route_query(req, route)
    ["v1", "messages"], _ ->
      http_api.route_query(req, router.CreateProxyMessage)
    ["v1", "files", id], _ -> http_api.route_query(req, router.GetProxyFile(id))
    _, _ -> http_api.parameters(req, [])
  }
  case query {
    Error(failure) -> route_error(path, failure.status, failure.detail)
    Ok(parameters) ->
      case selected {
        Ok(route) -> dispatch(daemon, route, req, live, parameters)
        Error(router.MethodNotAllowed(methods)) ->
          route_error(path, 405, "method not allowed")
          |> response.set_header("allow", string.join(methods, ", "))
        Error(router.NotFound) -> route_error(path, 404, "no such proxy route")
      }
  }
}

fn upgrade(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  use <- bool.lazy_guard(result.is_ok(request.get_header(req, "origin")), fn() {
    respond(403, chat.error("browser access is not allowed"))
  })
  let upgrade =
    request.get_header(req, "upgrade")
    |> result.unwrap("")
    |> string.lowercase
  use <- bool.lazy_guard(upgrade != "websocket", fn() {
    respond(400, chat.error("websocket upgrade required"))
  })
  case agents(daemon) {
    Ok(#(_, local)) ->
      relay.serve(
        daemon.home,
        local,
        fn(name) {
          case agents(daemon) {
            Ok(#(shared, _)) -> list.contains(shared, name)
            Error(_) -> False
          }
        },
        live,
      )
    Error(Nil) -> respond(404, chat.error("no ACP profiles are shared"))
  }
}

fn dispatch(
  daemon: extension.Daemon,
  route: router.Route,
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
  parameters: List(#(String, String)),
) -> response.Response(mist.ResponseData) {
  case route {
    router.UpgradeProxyAcp -> upgrade(daemon, req, live)
    router.ListProxyModels -> model_response(models(daemon), 503)
    router.GetProxyModel(id) -> model_response(lookup(daemon, id), 404)
    router.CreateProxyCompletion -> handle_completions(daemon, req, live)
    router.CreateProxyResponse -> handle_responses(daemon, req, live)
    router.CreateProxyMessage -> {
      use _ <- with_query(parameters, params.decode_create_proxy_message_query)
      handle_messages(daemon, req, live)
    }
    router.UploadProxyFile -> {
      // A limit on an upload has historically been accepted and ignored.
      let query = list.filter(parameters, fn(pair) { pair.0 != "limit" })
      use _ <- with_query(query, params.decode_upload_proxy_file_query)
      upload(daemon, req)
    }
    router.ListProxyFiles -> {
      use query <- with_query(parameters, params.decode_list_proxy_files_query)
      list_files(daemon, option.unwrap(query.limit, 20))
    }
    router.GetProxyFile(id) -> {
      use _ <- with_query(parameters, params.decode_get_proxy_file_query)
      file(daemon, id)
    }
    router.DeleteProxyFile(id) -> {
      use _ <- with_query(parameters, params.decode_delete_proxy_file_query)
      delete_file(daemon, id)
    }
    _ -> respond(404, chat.error("no such proxy route"))
  }
}

fn with_query(
  fields: List(#(String, String)),
  decoder: fn(List(#(String, String))) -> Result(a, params.ParamError),
  handle: fn(a) -> response.Response(mist.ResponseData),
) -> response.Response(mist.ResponseData) {
  case decoder(fields) {
    Ok(query) -> handle(query)
    Error(params.InvalidParameter("limit", _)) ->
      respond(400, messages.error(400, "limit must be between 1 and 1000"))
    Error(params.InvalidParameter(name, _))
    | Error(params.MissingParameter(name)) ->
      respond(400, messages.error(400, "invalid " <> name))
    Error(params.UnknownParameter(_)) | Error(params.DuplicateParameter(_)) ->
      respond(
        400,
        messages.error(400, "query contains an unknown or repeated parameter"),
      )
  }
}

fn model_response(
  found: Result(Json, String),
  failure: Int,
) -> response.Response(mist.ResponseData) {
  case found {
    Ok(value) -> respond(200, value)
    Error(message) -> respond(failure, chat.error(message))
  }
}

/// The caller expects the error envelope of the API it addressed.
fn route_error(
  path: List(String),
  status: Int,
  message: String,
) -> response.Response(mist.ResponseData) {
  case path {
    ["v1", "messages"] | ["v1", "files", ..] ->
      respond(status, messages.error(status, message))
    ["v1", "responses"] ->
      respond(status, responses.error(status, message, option.None))
    _ -> respond(status, chat.error(message))
  }
}

fn handle_completions(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let decoded =
    http_api.json_body(req)
    |> result.try(fn(raw) {
      chat.from_json(raw) |> result.map_error(http_api.invalid)
    })
  case decoded {
    Error(failure) -> respond(failure.status, chat.error(failure.detail))
    Ok(completion) -> {
      let token = chat.token()
      complete(
        daemon,
        live,
        completion,
        chat_wire(completion, token),
        save_carried(daemon, token),
      )
    }
  }
}

/// A Messages request. Every file it names must be one this proxy issued
/// through the requested profile: anything else is refused here, before
/// the upstream hears of it.
fn handle_messages(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let completion = {
    use raw <- result.try(
      http_api.json_body(req)
      |> result.map_error(fn(failure) { failure.detail }),
    )
    use request <- result.try(messages.parse(raw))
    use held <- result.try(held_pictures(daemon, request))
    messages.completion(request, held)
  }
  case completion {
    Error(message) -> respond(400, messages.error(400, message))
    Ok(completion) -> {
      let token = chat.token()
      complete(
        daemon,
        live,
        completion,
        messages_wire(token),
        save_carried(daemon, token),
      )
    }
  }
}

/// Why a Responses request does not reach the upstream.
type Refused {
  Invalid(String)
  Missing(chains.Missing)
}

/// A Responses request. One that names a previous response continues the
/// chain the proxy kept, so the client sends only what is new; a chain the
/// proxy no longer has is refused with `previous_response_not_found`.
fn handle_responses(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
  live: request.Request(mist.Connection),
) -> response.Response(mist.ResponseData) {
  let prepared = {
    use raw <- result.try(
      http_api.json_body(req)
      |> result.map_error(fn(failure) { Invalid(failure.detail) }),
    )
    use request <- result.try(responses.parse(raw) |> result.map_error(Invalid))
    use chain <- result.try(case responses.previous(request) {
      option.None -> Ok([])
      option.Some(id) ->
        chains.chain(daemon.storage, id, albedo_clock.system_seconds())
        |> result.map_error(Missing)
    })
    use outputs <- result.try(
      responses.echoes(request, chain)
      |> chains.outputs(daemon.storage, _, albedo_clock.system_seconds())
      |> result.map_error(Missing),
    )
    responses.prepare(request, chain, outputs, responses.id())
    |> result.map_error(Invalid)
  }
  case prepared {
    Error(Invalid(message)) ->
      respond(400, responses.error(400, message, option.None))
    Error(Missing(missing)) -> {
      let #(status, body) = responses.previous_missing(missing)
      respond(status, body)
    }
    Ok(prepared) ->
      complete(
        daemon,
        live,
        prepared.completion,
        responses_wire(prepared),
        save_response(daemon, prepared),
      )
  }
}

/// The pictures `request` names by file id, each one this proxy issued
/// through the profile the request goes to.
fn held_pictures(
  daemon: extension.Daemon,
  request: messages.Request,
) -> Result(dict.Dict(String, types.Image), String) {
  let ids = messages.files(request)
  use <- bool.guard(ids == [], Ok(dict.new()))
  let profile = messages.profile(request)
  use found <- result.try(
    files.named(daemon.storage, ids, albedo_clock.system_seconds())
    |> result.map_error(fn(reason) { "uploaded files unavailable: " <> reason }),
  )
  list.try_map(ids, fn(id) {
    case dict.get(found, id) {
      Error(Nil) ->
        Error("file_id " <> id <> " was not uploaded through this proxy")
      Ok(held) if held.profile != profile ->
        Error(
          "file_id "
          <> id
          <> " was uploaded through profile "
          <> held.profile
          <> ", not "
          <> profile,
        )
      Ok(held) -> files.picture(held) |> result.map(fn(image) { #(id, image) })
    }
  })
  |> result.map(dict.from_list)
}

// ---- files -----------------------------------------------------------------

/// Passes an upload to the provider of the profile that keeps files, and
/// records the id it answers. The bytes are not kept.
fn upload(
  daemon: extension.Daemon,
  req: request.Request(BitArray),
) -> response.Response(mist.ResponseData) {
  let uploaded = {
    use upload <- result.try(
      request.get_header(req, "content-type")
      |> result.unwrap("")
      |> files.upload(req.body)
      |> result.map_error(fn(message) { #(400, message) }),
    )
    use headers <- result.try(
      http_api.decode_headers(req, params.decode_upload_proxy_file_headers)
      |> result.map_error(fn(failure) { #(failure.status, failure.detail) }),
    )
    use #(profile, store) <- result.try(
      files_profile(daemon, headers.x_albedo_profile)
      |> result.map_error(fn(message) { #(400, message) }),
    )
    use id <- result.try(
      store.upload(upload.filename, upload.mime_type, upload.bytes)
      |> result.map_error(failed_file),
    )
    let held = files.held(upload, id, profile, albedo_clock.system_seconds())
    use _ <- result.map(
      files.record(daemon.storage, held)
      |> result.map_error(fn(reason) {
        log.warning(
          "proxy could not record uploaded file " <> id <> ": " <> reason,
        )
        #(500, "the upload could not be recorded")
      }),
    )
    held
  }
  case uploaded {
    Ok(held) -> {
      sweep(daemon)
      respond(200, schema.encode_proxy_file(files.metadata(held)))
    }
    Error(#(status, message)) ->
      respond(status, messages.error(status, message))
  }
}

/// The status and words for a provider's refusal of a file call: its own
/// 4xx status, otherwise 502.
fn failed_file(failure: extension.FileFailure) -> #(Int, String) {
  case failure.status {
    option.Some(status) if status >= 400 && status < 500 -> #(
      status,
      failure.detail,
    )
    _ -> #(502, failure.detail)
  }
}

/// The profile uploads go to and its file store: the one `named`, else the
/// only saved profile whose provider keeps files.
fn files_profile(
  daemon: extension.Daemon,
  named: option.Option(String),
) -> Result(#(String, extension.Files), String) {
  case named {
    option.Some(name) ->
      profile_files(daemon, name) |> result.map(fn(store) { #(name, store) })
    option.None -> {
      use profiles <- result.try(
        configuration.profiles(daemon.home)
        |> result.map_error(configuration.explain),
      )
      let keeping =
        list.filter_map(profiles, fn(profile) {
          use profile <- result.try(profile |> result.replace_error(Nil))
          profile_files(daemon, profile.name)
          |> result.map(fn(store) { #(profile.name, store) })
          |> result.replace_error(Nil)
        })
      case keeping {
        [only] -> Ok(only)
        [] -> Error("no saved profile's provider keeps uploaded files")
        several ->
          Error(
            "several profiles keep uploaded files ("
            <> string.join(list.map(several, fn(pair) { pair.0 }), ", ")
            <> "); name one in the x-albedo-profile header",
          )
      }
    }
  }
}

/// The file store of the provider `profile` resolves to with its saved model.
fn profile_files(
  daemon: extension.Daemon,
  profile: String,
) -> Result(extension.Files, String) {
  use saved <- result.try(
    configuration.named(daemon.home, profile)
    |> result.replace_error("unknown profile " <> profile),
  )
  use upstream <- result.try(daemon.upstream(
    profile,
    saved.model,
    conversation("files"),
  ))
  option.to_result(
    upstream.files,
    "profile " <> profile <> "'s provider keeps no uploaded files",
  )
}

fn list_files(
  daemon: extension.Daemon,
  limit: Int,
) -> response.Response(mist.ResponseData) {
  case files.newest(daemon.storage, limit + 1) {
    Error(reason) -> respond(503, messages.error(503, reason))
    Ok(found) -> {
      let page = list.take(found, limit)
      let edge = fn(held: Result(files.Held, Nil)) {
        held |> option.from_result |> option.map(fn(held) { held.id })
      }
      respond(
        200,
        schema.encode_proxy_files(schema.ProxyFiles(
          data: list.map(page, files.metadata),
          first_id: edge(list.first(page)),
          last_id: edge(list.last(page)),
          has_more: list.length(found) > limit,
        )),
      )
    }
  }
}

fn file(
  daemon: extension.Daemon,
  id: String,
) -> response.Response(mist.ResponseData) {
  case files.find(daemon.storage, id) {
    Ok(held) -> respond(200, schema.encode_proxy_file(files.metadata(held)))
    Error(message) -> respond(404, messages.error(404, message))
  }
}

/// Deletes a file upstream, then forgets it.
fn delete_file(
  daemon: extension.Daemon,
  id: String,
) -> response.Response(mist.ResponseData) {
  let deleted = {
    use held <- result.try(
      files.find(daemon.storage, id)
      |> result.map_error(fn(message) { #(404, message) }),
    )
    use _ <- result.try(delete_upstream(daemon, held))
    files.forget(daemon.storage, id)
    |> result.map_error(fn(reason) { #(503, reason) })
  }
  case deleted {
    Ok(Nil) ->
      respond(
        200,
        schema.encode_proxy_file_deleted(schema.ProxyFileDeleted(id)),
      )
    Error(#(status, message)) ->
      respond(status, messages.error(status, message))
  }
}

/// Deletes `held` from the provider of the profile that uploaded it.
fn delete_upstream(
  daemon: extension.Daemon,
  held: files.Held,
) -> Result(Nil, #(Int, String)) {
  use store <- result.try(
    profile_files(daemon, held.profile)
    |> result.map_error(fn(message) { #(502, message) }),
  )
  store.delete(held.id) |> result.map_error(failed_file)
}

/// Deletes upstream the files nobody named for `files.kept_seconds`, in the
/// background.
fn sweep(daemon: extension.Daemon) -> Nil {
  let _sweeper =
    network_context.spawn_unlinked(fn() {
      let swept =
        files.sweep(daemon.storage, albedo_clock.system_seconds(), fn(held) {
          delete_upstream(daemon, held)
          |> result.map_error(fn(failure) {
            log.warning(
              "proxy could not delete unused file "
              <> held.id
              <> ": "
              <> failure.1,
            )
            failure.1
          })
        })
      case swept {
        Ok(_) -> Nil
        Error(reason) -> log.warning("proxy file sweep failed: " <> reason)
      }
    })
  Nil
}

/// A profile with its own endpoint lists only its saved model: models.dev
/// can only guess what an arbitrary endpoint serves. Every other profile
/// lists its provider's catalog, or its saved model until one is cached.
///
/// Listing only helps clients choose: any `<profile>/<model>` is requested
/// as given. Each entry names the efforts its model takes under a
/// nonstandard `efforts` field, and the input modalities a catalog lists for
/// it under OpenRouter's `architecture`. Profiles that cannot be used are named
/// under a nonstandard `errors` field, which clients ignore, instead of failing
/// the list.
fn models(daemon: extension.Daemon) -> Result(Json, String) {
  use #(available, saved) <- result.try(
    configuration.profiles_with_settings(daemon.home)
    |> result.map_error(configuration.explain),
  )
  let #(usable, broken) = result.partition(available)
  let #(profiles, errors) = #(
    list.reverse(usable)
      |> list.filter(daemon.chats),
    list.take(list.reverse(broken), 200),
  )
  let efforts = daemon.efforts(option.Some(saved))
  let info = daemon.model_info(option.Some(saved))
  let limits = listed_limits(daemon)
  let #(local, chat) =
    list.partition(profiles, fn(profile) { profile.extension == "acp" })
  let acp = case agents(daemon) {
    Error(Nil) -> []
    Ok(#(shared, agents)) ->
      list.flat_map(local, fn(profile) {
        use <- bool.guard(!list.contains(shared, profile.name), [])
        list.map(agents.models(profile), fn(model) {
          schema.ProxyModel(
            id: "acp:"
              <> relay.flavor(profile)
              <> "/"
              <> profile.name
              <> "/"
              <> model,
            created: 0,
            owned_by: "acp",
            efforts: list.map(efforts(profile.name, model), types.effort_name),
            architecture: option.None,
            routes: option.None,
          )
        })
      })
  }
  let entries =
    list.flat_map(chat, fn(profile) {
      let endpoint =
        dict.get(saved, profile.name)
        |> result.try(fn(settings) {
          decode.run(
            settings,
            decode.optional_field("baseUrl", "", decode.string, decode.success),
          )
          |> result.replace_error(Nil)
        })
        |> result.unwrap("")
        |> extension.clean_endpoint
      let catalog = case endpoint {
        option.None -> daemon.models(profile.extension, option.None)
        option.Some(_) -> []
      }
      case catalog {
        [] -> [profile.model]
        models -> models
      }
      |> list.filter(fn(model) { !forwarded_agent(profile, model) })
      |> list.map(entry(efforts, info, limits, profile, _))
    })
  let errors = case errors {
    [] -> option.None
    errors ->
      option.Some(
        list.map(errors, fn(pair) {
          schema.ProxyModelsErrorsItem(
            profile: pair.0,
            message: http_api.scalar_prefix(configuration.explain(pair.1), 4096),
          )
        }),
      )
  }
  Ok(
    schema.encode_proxy_models(schema.ProxyModels(
      data: entries,
      acp: case acp {
        [] -> option.None
        _ -> option.Some(acp)
      },
      errors:,
    )),
  )
}

fn forwarded_agent(profile: configuration.Provider, model: String) -> Bool {
  profile.extension == "albedo-proxy" && string.starts_with(model, "acp:")
}

/// The listing's entry for one `<profile>/<model>` id, or for a bare profile
/// name its saved model, whether or not the catalog lists the model.
fn lookup(daemon: extension.Daemon, id: String) -> Result(Json, String) {
  let id = uri.percent_decode(id) |> result.unwrap(id)
  let #(name, model) = string.split_once(id, "/") |> result.unwrap(#(id, ""))
  use profile <- result.try(
    configuration.named(daemon.home, name)
    |> result.replace_error("unknown model " <> id),
  )
  let model = case model {
    "" -> profile.model
    _ -> model
  }
  use <- bool.guard(
    profile.extension == "acp" || forwarded_agent(profile, model),
    Error("unknown model " <> id),
  )
  entry(
    daemon.efforts(option.None),
    daemon.model_info(option.None),
    listed_limits(daemon),
    profile,
    model,
  )
  |> schema.encode_proxy_model
  |> Ok
}

/// Leaves out `architecture` for a model no catalog lists modalities for, or
/// whose upstream does not resolve, so clients keep their own fallback.
fn entry(
  efforts: fn(String, String) -> List(types.Effort),
  info: fn(String, String) -> option.Option(extension.ModelInfo),
  limits: fn(String, String) -> Result(types.ImageLimits, String),
  profile: configuration.Provider,
  model: String,
) -> schema.ProxyModel {
  let inputs = case info(profile.name, model) {
    option.Some(extension.ModelInfo(input_modalities: [_, ..] as inputs, ..)) ->
      limits(profile.name, model)
      |> result.map(fn(limits) { #(inputs, limits) })
    _ -> Error("no catalog lists the model's inputs")
  }
  let #(architecture, routes) = case inputs {
    Ok(#(inputs, limits)) -> {
      let available = carried(inputs, limits, True)
      #(
        option.Some(
          schema.ProxyModelArchitecture(
            input_modalities: available,
            output_modalities: [
              schema.ProxyModelArchitectureOutputModalitiesItemText,
            ],
          ),
        ),
        option.Some(schema.ProxyModelRoutes(
          chat_completions: available,
          messages: carried(inputs, limits, False),
          responses: available,
        )),
      )
    }
    Error(_) -> #(option.None, option.None)
  }
  schema.ProxyModel(
    id: profile.name <> "/" <> model,
    created: 0,
    owned_by: profile.extension,
    efforts: list.map(efforts(profile.name, model), types.effort_name),
    architecture:,
    routes:,
  )
}

/// What each `<profile>/<model>` route takes, as a completion resolves it.
fn listed_limits(
  daemon: extension.Daemon,
) -> fn(String, String) -> Result(types.ImageLimits, String) {
  fn(profile, model) {
    daemon.upstream(profile, model, conversation("models"))
    |> result.map(fn(upstream) { upstream.images })
  }
}

/// The catalog's `inputs` a client can send through a proxy route to an
/// upstream with `limits`: pictures unless the upstream refuses them, and
/// audio on a route that has a part for it when the upstream carries a
/// format Chat Completions `input_audio` names. The proxy takes no video or
/// files.
fn carried(
  inputs: List(String),
  limits: types.ImageLimits,
  audio: Bool,
) -> List(String) {
  list.filter(inputs, fn(input) {
    case input {
      "text" -> True
      "image" -> types.takes_pictures(limits)
      "audio" ->
        audio && list.any(types.chat_audio, list.contains(limits.media, _))
      _ -> False
    }
  })
}

/// How a client wire answers: its error bodies, a whole reply, and the
/// server-sent events of a streamed one, keeping `state` between them.
type Wire(state) {
  Wire(
    reply_id: fn() -> String,
    error: fn(Int, String) -> Json,
    whole: fn(chat.Reply, types.Turn) -> Json,
    start: fn() -> state,
    opening: fn(chat.Reply, state) -> #(state, List(Sse)),
    delta: fn(chat.Reply, state, types.Event) -> #(state, List(Sse)),
    closing: fn(chat.Reply, state, types.Turn) -> #(state, List(Sse)),
    carries: fn(state) -> Bool,
    /// The events that end a reply that failed, with an error code when
    /// the wire's errors carry one.
    failed: fn(chat.Reply, state, option.Option(String), String) -> List(Sse),
    done: List(Sse),
  )
}

/// What a reply keeps of its finished turn, before the client hears it
/// ended: given the turn, the profile and protocol that answered, and
/// whether a call id the client got names the turn. An error is what the
/// client hears instead of the reply ending well.
type Keep =
  fn(types.Turn, String, types.Protocol, Bool) -> Result(Nil, String)

/// One server-sent event, named or not.
type Sse {
  Sse(name: option.Option(String), data: string_tree.StringTree)
}

fn unnamed(value: Json) -> Sse {
  Sse(option.None, json.to_string_tree(value))
}

fn named(event: messages.Event) -> Sse {
  Sse(
    option.Some(schema.get_proxy_message_event_tag(event)),
    json.to_string_tree(schema.encode_proxy_message_event(event)),
  )
}

fn chat_wire(completion: chat.Completion, token: String) -> Wire(chat.Calls) {
  Wire(
    reply_id: fn() { chat.id(ids.unique_int()) },
    error: fn(_, message) { chat.error(message) },
    whole: fn(reply, turn) {
      chat.completion(reply, chat.carrying(turn, token))
    },
    start: fn() { chat.calls(token) },
    opening: fn(reply, calls) { #(calls, [unnamed(chat.opening(reply))]) },
    delta: fn(reply, calls, event) {
      let #(calls, chunk) = chat.delta(reply, calls, event)
      case chunk {
        option.Some(chunk) -> #(calls, [unnamed(chunk)])
        option.None -> #(calls, [])
      }
    },
    closing: fn(reply, calls, turn) {
      let #(calls, chunks) =
        chat.closing(reply, calls, turn, completion.include_usage)
      #(calls, list.map(chunks, unnamed))
    },
    carries: chat.carries,
    failed: fn(_, _, _, message) { [unnamed(chat.error(message))] },
    done: [Sse(option.None, string_tree.from_string("[DONE]"))],
  )
}

fn messages_wire(token: String) -> Wire(messages.Stream) {
  Wire(
    reply_id: messages.id,
    error: messages.error,
    whole: fn(reply, turn) {
      messages.message(reply, chat.carrying(turn, token))
    },
    start: fn() { messages.stream(token) },
    // `message_start` carries usage, so it waits for the upstream to answer.
    opening: fn(_, stream) { #(stream, []) },
    delta: fn(reply, stream, event) {
      let #(stream, events) = messages.delta(stream, reply, event)
      #(stream, list.map(events, named))
    },
    closing: fn(reply, stream, turn) {
      let #(stream, events) = messages.closing(stream, reply, turn)
      #(stream, list.map(events, named))
    },
    carries: messages.carries,
    failed: fn(reply, stream, _, message) {
      list.map(messages.failed(stream, reply, message), named)
    },
    done: [],
  )
}

fn responses_wire(prepared: responses.Prepared) -> Wire(responses.Stream) {
  let named = fn(event: responses.Event) {
    Sse(
      option.Some(schema.get_proxy_event_tag(event)),
      json.to_string_tree(schema.encode_proxy_event(event)),
    )
  }
  Wire(
    reply_id: fn() { prepared.kept.id },
    error: fn(status, message) { responses.error(status, message, option.None) },
    whole: fn(reply, turn) { responses.response(reply, prepared.asked, turn) },
    start: fn() { responses.stream(prepared.asked) },
    opening: fn(reply, stream) {
      let #(stream, events) = responses.opening(stream, reply)
      #(stream, list.map(events, named))
    },
    delta: fn(_, stream, event) {
      let #(stream, events) = responses.delta(stream, event)
      #(stream, list.map(events, named))
    },
    closing: fn(reply, stream, turn) {
      let #(stream, events) = responses.closing(stream, reply, turn)
      #(stream, list.map(events, named))
    },
    carries: fn(_) { False },
    failed: fn(reply, stream, code, message) {
      list.map(responses.failed(stream, reply, code, message), named)
    },
    done: [],
  )
}

/// Saves the turn a reply's call ids name under `token`, before the client
/// can echo one.
fn save_carried(daemon: extension.Daemon, token: String) -> Keep {
  fn(turn, profile, protocol, carries) {
    case carries {
      True -> save(daemon, token, turn, profile, protocol)
      False -> Nil
    }
    Ok(Nil)
  }
}

/// Keeps a stored response, with the provider's thread when it kept one. A
/// response that was not kept fails, so the client does not drop history it
/// still needs.
fn save_response(
  daemon: extension.Daemon,
  prepared: responses.Prepared,
) -> Keep {
  fn(turn: types.Turn, _, _, _) {
    let response = responses.kept(prepared, turn)
    case prepared.store {
      False -> Ok(Nil)
      True ->
        chains.save(daemon.storage, response, albedo_clock.system_seconds())
        |> result.map_error(fn(reason) {
          let message =
            "the proxy could not store response "
            <> response.id
            <> ": "
            <> reason
          log.warning(message)
          message
        })
    }
  }
}

fn complete(
  daemon: extension.Daemon,
  req: request.Request(mist.Connection),
  completion: chat.Completion,
  wire: Wire(state),
  keep: Keep,
) -> response.Response(mist.ResponseData) {
  let resolved = {
    use profiles <- result.try(
      configuration.profiles(daemon.home)
      |> result.map_error(configuration.explain),
    )
    use profile <- result.try(
      list.find_map(profiles, fn(profile) {
        case profile {
          Ok(profile) if profile.name == completion.profile -> Ok(Ok(profile))
          Error(#(name, reason)) if name == completion.profile ->
            Ok(Error(
              completion.profile <> ": " <> configuration.explain(reason),
            ))
          _ -> Error(Nil)
        }
      })
      |> result.replace_error("unknown model " <> completion.requested)
      |> result.flatten,
    )
    let model = case completion.model {
      "" -> profile.model
      model -> model
    }
    use _ <- result.try(chat.check_effort(
      model,
      completion.request.options.effort,
      daemon.efforts(option.None)(profile.name, model),
    ))
    use upstream <- result.try(daemon.upstream(
      profile.name,
      model,
      conversation(completion.conversation),
    ))
    // Carried turns replay verbatim only to the profile that produced them.
    // Projection takes and returns history newest first.
    let #(history, lost) =
      chat.tokens(completion)
      |> turns.load(daemon.storage, _, albedo_clock.system_seconds())
      |> chat.history(completion, _)
    list.each(lost, fn(lost) {
      log.warning("proxy replays a turn portably: " <> chat.describe_lost(lost))
    })
    use input <- result.try(
      history
      |> list.reverse
      |> projection.for_model(
        profile.name,
        upstream.protocol,
        python_repair.replay_item,
      )
      |> result.map(list.reverse),
    )
    use _ <- result.map(carried_files(input, upstream))
    #(
      profile.name,
      upstream,
      types.Request(..completion.request, model: model, input: input),
    )
  }
  let reply =
    chat.Reply(
      wire.reply_id(),
      albedo_clock.system_seconds(),
      completion.requested,
    )
  case resolved, completion.stream {
    Error(message), _ -> respond(400, wire.error(400, message))
    Ok(#(profile, upstream, request)), False ->
      case answer(upstream, reply, request) {
        Ok(#(reply, turn)) ->
          case keep(turn, profile, upstream.protocol, turn.tool_calls != []) {
            Ok(Nil) -> respond(200, wire.whole(reply, turn))
            Error(message) -> respond(500, wire.error(500, message))
          }
        Error(error) -> respond(502, wire.error(502, describe(upstream, error)))
      }
    Ok(#(profile, upstream, request)), True ->
      stream(req, Streaming(profile, upstream, wire, keep), reply, request)
  }
}

/// The upstream's whole turn, and the reply named for the model it says
/// answered.
fn answer(
  upstream: extension.Upstream,
  reply: chat.Reply,
  request: types.Request,
) -> Result(#(chat.Reply, types.Turn), types.Error) {
  let served = process.new_subject()
  let outcome =
    upstream.stream(request, fn(event) {
      case event {
        types.Served(..) -> process.send(served, event)
        _ -> Nil
      }
      types.Continue
    })
  // Read even when the turn failed: the connection's process outlives it.
  let reply = answered_by(reply, served)
  use turn <- result.map(outcome)
  #(reply, turn)
}

/// The reply named by what the upstream sent to `served` while it answered.
fn answered_by(
  reply: chat.Reply,
  served: process.Subject(types.Event),
) -> chat.Reply {
  case process.receive(served, 0) {
    Ok(event) -> chat.answered_by(reply, event) |> answered_by(served)
    Error(Nil) -> reply
  }
}

/// Refuses a request naming an uploaded file when the route's provider
/// keeps none: the picture has no bytes to send in its place.
fn carried_files(
  input: List(types.Input),
  upstream: extension.Upstream,
) -> Result(Nil, String) {
  let held =
    list.any(input, fn(input) {
      case input {
        types.UserImage(_, images) | types.ToolOutput(_, _, images) ->
          list.any(images, fn(image) {
            case types.image_data(image) {
              types.HeldData(_) -> True
              types.InlineData(_) | types.StoredData(..) -> False
            }
          })
        _ -> False
      }
    })
  case held, upstream.files {
    True, option.None ->
      Error(
        "this route's provider keeps no uploaded files; send the picture inline",
      )
    _, _ -> Ok(Nil)
  }
}

/// Saves the turn a reply's token names, before the client can echo it.
fn save(
  daemon: extension.Daemon,
  token: String,
  turn: types.Turn,
  profile: String,
  protocol: types.Protocol,
) -> Nil {
  let state = chat.state(turn, profile, protocol)
  case turns.save(daemon.storage, token, state, albedo_clock.system_seconds()) {
    Ok(Nil) -> Nil
    Error(reason) ->
      log.warning("proxy could not save turn " <> token <> ": " <> reason)
  }
}

/// What a streamed reply answers with, how, and what it keeps.
type Streaming(state) {
  Streaming(
    profile: String,
    upstream: extension.Upstream,
    wire: Wire(state),
    keep: Keep,
  )
}

type Out {
  Opened
  Streamed(types.Event)
  Finished(types.Turn)
  Failed(String)
}

/// The worker streams the upstream's events to the connection's actor, which
/// keeps the reply, what it has sent, and settles the turn.
fn stream(
  req: request.Request(mist.Connection),
  streaming: Streaming(state),
  reply: chat.Reply,
  request: types.Request,
) -> response.Response(mist.ResponseData) {
  let Streaming(upstream:, wire:, ..) = streaming
  mist.server_sent_events(
    req,
    response.new(200) |> response.set_header("cache-control", "no-cache"),
    fn(self) {
      start_stream(self, upstream, request)
      #(reply, wire.start())
    },
    fn(state, message, connection) {
      stream_message(streaming, state, message, connection)
    },
  )
}

fn start_stream(
  self: process.Subject(Out),
  upstream: extension.Upstream,
  request: types.Request,
) -> process.Pid {
  let sink = process.self()
  let worker =
    network_context.spawn(fn() {
      process.send(self, Opened)
      let outcome =
        upstream.stream(request, fn(event) {
          process.send(self, Streamed(event))
          types.Continue
        })
      case outcome {
        Ok(turn) -> process.send(self, Finished(turn))
        Error(error) -> process.send(self, Failed(describe(upstream, error)))
      }
    })
  network_context.spawn_unlinked(fn() {
    let selector =
      process.new_selector()
      |> process.select_specific_monitor(process.monitor(sink), fn(_) { True })
      |> process.select_specific_monitor(process.monitor(worker), fn(_) {
        False
      })
    case process.selector_receive_forever(selector) {
      True -> {
        albedo_process.unlink_and_kill(worker)
      }
      False -> Nil
    }
  })
}

fn stream_message(
  streaming: Streaming(state),
  state: #(chat.Reply, state),
  message: Out,
  connection: mist.SSEConnection,
) -> actor.Next(#(chat.Reply, state), Out) {
  let Streaming(profile, upstream, wire, keep) = streaming
  let #(reply, state) = state
  case message {
    Opened -> {
      let #(state, events) = wire.opening(reply, state)
      emit(connection, events, fn() { actor.continue(#(reply, state)) })
    }
    Streamed(event) -> {
      let reply = chat.answered_by(reply, event)
      case wire.delta(reply, state, event) {
        #(state, []) -> actor.continue(#(reply, state))
        #(state, events) ->
          emit(connection, events, fn() { actor.continue(#(reply, state)) })
      }
    }
    Finished(turn) -> {
      let #(closed, events) = wire.closing(reply, state, turn)
      let events = case
        keep(turn, profile, upstream.protocol, wire.carries(closed))
      {
        Ok(Nil) -> events
        Error(message) -> wire.failed(reply, state, option.None, message)
      }
      emit(connection, list.append(events, wire.done), fn() { actor.stop() })
    }
    Failed(message) ->
      emit(
        connection,
        list.append(
          wire.failed(reply, state, option.Some("upstream_error"), message),
          wire.done,
        ),
        fn() { actor.stop() },
      )
  }
}

/// Sends `events` in order, then goes on as `next` says, or stops at the
/// first the client did not take.
fn emit(
  connection: mist.SSEConnection,
  events: List(Sse),
  next: fn() -> actor.Next(state, message),
) -> actor.Next(state, message) {
  case
    list.try_each(events, fn(event) {
      let sent = mist.event(event.data)
      let sent = case event.name {
        option.Some(name) -> mist.event_name(sent, name)
        option.None -> sent
      }
      mist.send_event(connection, sent)
    })
  {
    Ok(Nil) -> next()
    Error(_) -> actor.stop()
  }
}

fn describe(upstream: extension.Upstream, error: types.Error) -> String {
  upstream.explain(error)
  |> option.lazy_unwrap(fn() { refusal.describe(error) })
}

fn respond(status: Int, value: Json) -> response.Response(mist.ResponseData) {
  response.new(status)
  |> response.set_header("content-type", "application/json")
  |> response.set_body(mist.Bytes(
    value |> json.to_string_tree |> bytes_tree.from_string_tree,
  ))
}

/// `proxy-` and the first 12 bytes of the seed's SHA-256 as lowercase hex.
/// providers may key small metadata on this id, not history
pub fn conversation(seed: String) -> String {
  let hashed = digest.sha256(<<seed:utf8>>)
  let head = case hashed {
    <<prefix:bytes-size(12), _:bytes>> -> prefix
    _ -> hashed
  }
  "proxy-" <> digest.hex(head)
}

/// The host capabilities this extension uses: it lists models and efforts and
/// forwards requests to a profile's upstream.
const uses = [capability.Models, capability.Upstream, capability.LocalAgents]
