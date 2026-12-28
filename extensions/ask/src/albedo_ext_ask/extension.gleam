//// Scores lines by how well they answer a question, for `files.ask` and
//// `transcript.ask`, through the saved profiles that can (`/attention`), and
//// holds the choice of what embeds text (`/embeddings`).

import albedo_ext_ask/attention
import albedo_ext_ask/embeddings
import albedo_ext_ask/filler.{type Filler}
import albedo_ext_ask/near
import albedo_ext_ask/transfer
import albedo_ext_ask/vectors
import albedo_sdk/capability
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/host
import albedo_sdk/http_api as api
import albedo_sdk/retrieval
import albedo_sdk/rpc
import albedo_sdk/service
import albedo_wire_operations as ops
import albedo_wire_router as router
import gleam/dynamic
import gleam/dynamic/decode
import gleam/http/request
import gleam/http/response
import gleam/json
import gleam/result
import mist

pub fn extension() -> extension.Extension {
  extension.Extension(
    "ask",
    "Finds the lines that answer a question, through the profiles chosen on /attention",
    [],
    [
      extension.StartupPlugin(start),
      extension.CommandPlugin([
        command.resource(
          "/attention",
          "Choose which profiles pick the lines that answer a question, and in what order.",
        ),
        command.resource(
          "/embeddings",
          "Choose the one profile and model that embeds text for finding it by meaning.",
        ),
      ]),
      extension.ClientPlugin([
        page("/attention", ops.op_list_attention_providers),
        page("/embeddings", ops.op_list_embedding_providers),
      ]),
      extension.FollowPlugin(vectors.follow),
      extension.TransferPlugin(transfer.adapter()),
    ],
    fn(setup) { vectors.initialise(setup.storage) },
    tables: vectors.tables,
    uses:,
  )
}

/// The host capabilities this extension uses: it calls the profiles that score
/// and embed, announces changes to which ones it uses, and reads the
/// transcripts it embeds in the background.
const uses = [capability.History, capability.Invalidate, capability.Providers]

fn start(host: extension.Startup) -> Result(List(extension.Started), String) {
  use filler <- result.map(filler.start(host.storage))
  [
    extension.StartedTool(
      extension.ToolContribution(..extension.empty_tool_contribution, routes: [
        #("ask", fn(context, method, args) {
          route(filler, context, method, args)
        }),
      ]),
    ),
    extension.StartedService(
      service.json(4096, fn(daemon, path, req) {
        dispatch(filler, daemon, path, req)
      }),
    ),
    extension.StartedManaged(fn(_) {
      Ok(
        extension.Managed(
          ..extension.empty(),
          observe: fn(session: extension.Session, event) {
            case event {
              extension.TurnEnded(_) -> filler.turn_ended(filler, session.id)
              _ -> Nil
            }
          },
        ),
      )
    }),
  ]
}

fn page(name: String, operation: ops.Operation) -> client_api.Command {
  client_api.Command(name, client_api.Read, [], client_api.operation(operation))
}

fn dispatch(
  filler: Filler,
  daemon: extension.Daemon,
  path: List(String),
  req: request.Request(BitArray),
) -> Result(response.Response(mist.ResponseData), api.Failure) {
  let selected = api.route("ask", req.method, path)
  case selected, path {
    Ok(router.ListAttentionProviders), _
    | Ok(router.ChangeAttentionProvider(_)), _
    | Error(_), ["attention", ..]
    -> attention.dispatch(daemon, selected, req)
    Ok(router.ListEmbeddingProviders), _
    | Ok(router.ChooseEmbeddings(_)), _
    | Error(_), ["embeddings", ..]
    ->
      embeddings.dispatch(
        daemon,
        fn() { filler.changed(filler) },
        selected,
        req,
      )
    _, _ -> Error(api.Failure(404, "not_found", "ask resource not found"))
  }
}

fn route(
  filler: Filler,
  context: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "ask.score" -> {
      use question <- arguments(
        args,
        ["question", "source", "lines"],
        {
          use question <- decode.field("question", decode.string)
          use source <- decode.field("source", decode.string)
          use lines <- decode.field("lines", decode.list(decode.string))
          decode.success(retrieval.Question(question, source, lines))
        },
        "ask.score takes a question, a source and a list of lines",
      )
      use finders <- result.try(context.finders())
      attention.score(finders.attenders, question)
      |> result.map(json.nullable(_, json.array(_, json.float)))
    }
    "ask.near" -> {
      use question <- arguments(
        args,
        ["question"],
        decode.field("question", decode.string, decode.success),
        "ask.near takes a question",
      )
      near.find(
        context.storage,
        context.session,
        context.finders,
        filler,
        question,
      )
      |> result.map(
        json.array(_, fn(place) {
          json.preprocessed_array([json.int(place.0), json.int(place.1)])
        }),
      )
    }
    _ -> Error(#("unavailable", "unknown ask operation"))
  }
}

/// Runs `run` with the arguments of a call, or refuses them with `expected`.
fn arguments(
  args: dynamic.Dynamic,
  names: List(String),
  decoder: decode.Decoder(a),
  expected: String,
  run: fn(a) -> Result(json.Json, String),
) -> Result(json.Json, #(String, String)) {
  use value <- result.try(
    rpc.args(args, names, decoder, expected)
    |> result.map_error(fn(message) { #("invalid", message) }),
  )
  run(value) |> result.map_error(fn(message) { #("unavailable", message) })
}
