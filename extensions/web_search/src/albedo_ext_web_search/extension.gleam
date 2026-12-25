//// One `web_search` for the model over every provider extension that can
//// search: the user's preferred provider from the `/web-search` page
//// searches, and only when it fails does the query fall back to the next.

import albedo_ext_web_search/service
import albedo_sdk/capability
import albedo_sdk/client_api
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/host
import albedo_sdk/provider_order as order
import albedo_sdk/rpc
import albedo_sdk/service as http_service
import albedo_sdk/storage
import albedo_sdk/web_search
import gleam/bool
import gleam/dynamic/decode
import gleam/http
import gleam/json
import gleam/list
import gleam/result
import gleam/string

pub fn extension() -> extension.Extension {
  extension.Extension(
    "web-search",
    "Web search for the model through the signed-in providers, in the order chosen on /web-search",
    [],
    [
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions:,
          python_modules: ["web_search"],
          routes: [
            #("web_search", fn(context: host.Context, method, args) {
              handle(
                context.storage,
                context.searches,
                context.session,
                method,
                args,
              )
            }),
          ],
        ),
      ),
      extension.CommandPlugin([
        command.resource(
          "/web-search",
          "Choose which web search providers the model uses, and in what order.",
        ),
      ]),
      extension.ClientPlugin([
        client_api.Command(
          "/web-search",
          client_api.Read,
          [],
          client_api.operation_defaults(
            "listWebSearchProviders",
            http.Get,
            service.collection,
            200,
          ),
        ),
      ]),
      extension.ServicePlugin(http_service.json(4096, service.dispatch)),
    ],
    extension.no_initialise,
    tables: [],
    uses:,
  )
}

const instructions =
  "await web_search(query, limit=8) searches the web. It returns a record with answer (a written answer, possibly empty) and sources, each with title, url, snippet, and published; printing it shows both. Use it for anything that may have changed since you were trained: releases, docs, changelogs, errors other people hit. It is the way to search the web; use an MCP server for it only when asked or for what web_search does not do, such as reading a known page. Independent queries run together: await parallel(web_search(a), web_search(b))."

fn handle(
  scope: storage.Storage,
  providers: List(web_search.Provider),
  session: String,
  method: String,
  args: decode.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "web_search.search" -> {
      let decoder = {
        use text <- decode.field("query", decode.string)
        use limit <- decode.optional_field("limit", 8, decode.int)
        decode.success(web_search.Query(text, limit, session, scope))
      }
      use query <- result.try(
        rpc.args(args, ["query", "limit"], decoder, #(
          "invalid",
          "web_search takes a query string and an integer limit",
        )),
      )
      use <- bool.guard(
        string.trim(query.text) == "",
        Error(#("invalid", "the query is empty")),
      )
      use <- bool.guard(
        query.limit < 1 || query.limit > 50,
        Error(#("invalid", "limit must be 1..50")),
      )
      use preference <- result.try(
        order.load(service.preferred())
        |> result.map_error(fn(error) { #("settings", error) }),
      )
      order.ranked(service.preferred(), providers, preference)
      |> order.tried
      |> search(query, [])
    }
    _ -> Error(#("invalid", "unknown host operation"))
  }
}

/// The preferred provider's answer, falling back down the list only when a
/// provider fails or finds nothing; every failure when all of them do.
fn search(
  providers: List(web_search.Provider),
  query: web_search.Query,
  skipped: List(#(String, String)),
) -> Result(json.Json, #(String, String)) {
  case providers {
    [] -> Error(#("unavailable", exhausted(list.reverse(skipped))))
    [provider, ..rest] ->
      case provider.search(query) {
        Ok(web_search.Answer("", [])) ->
          search(rest, query, [#(provider.name, "found nothing"), ..skipped])
        Ok(answer) -> Ok(answered(answer))
        Error(reason) ->
          search(rest, query, [#(provider.name, reason), ..skipped])
      }
  }
}

fn exhausted(skipped: List(#(String, String))) -> String {
  case skipped {
    [] -> "no web search provider is on; turn one on in /web-search"
    _ ->
      "every web search provider failed: "
      <> skipped
      |> list.map(fn(entry) { entry.0 <> ": " <> entry.1 })
      |> string.join("; ")
  }
}

fn answered(answer: web_search.Answer) -> json.Json {
  json.object([
    #("answer", json.string(answer.text)),
    #(
      "sources",
      json.array(answer.sources, fn(source) {
        json.object([
          #("title", json.string(source.title)),
          #("url", json.string(source.url)),
          #("snippet", json.string(source.snippet)),
          #("published", json.nullable(source.published, json.string)),
        ])
      }),
    ),
  ])
}

/// The host capabilities this extension uses: it calls the web search providers
/// and announces search setting changes.
const uses = [capability.Invalidate, capability.Providers]
