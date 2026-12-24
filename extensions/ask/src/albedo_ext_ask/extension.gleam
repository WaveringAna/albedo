//// Scores lines by how well they answer a question, for `files.ask` and
//// `transcript.ask`. No endpoint is chosen by default, and without one those
//// match by words.

import albedo_ext_ask/wire
import albedo_http/buffered
import albedo_sdk/credentials
import albedo_sdk/extension
import albedo_sdk/host
import albedo_sdk/http
import albedo_sdk/rpc
import albedo_sdk/settings
import gleam/dynamic
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

type Config {
  Config(endpoint: Option(String), model: String, thinking: String)
}

fn config_section() -> settings.Section(Config) {
  let endpoint =
    settings.optional_text(
      "endpoint",
      "endpoint",
      "URL that scores lines against a question in Stencil's spotlight format. The lines asked about are sent there.",
    )
  let model =
    settings.text(
      "model",
      "model",
      "Model the endpoint scores with.",
      "whiskers-1.0.0",
    )
  let thinking =
    settings.text(
      "thinking",
      "thinking",
      "How hard the endpoint works: low or high.",
      "high",
    )
  settings.section(
    "ask",
    "Ask",
    settings.Tools,
    [settings.field(endpoint), settings.field(model), settings.field(thinking)],
    {
      use endpoint <- settings.value(endpoint)
      use model <- settings.value(model)
      use thinking <- settings.value(thinking)
      decode.success(Config(endpoint, model, thinking))
    },
    Ok,
  )
}

pub fn extension() -> extension.Extension {
  extension.Extension(
    "ask",
    "Score lines against a question through a configured endpoint",
    [],
    [
      extension.SettingsPlugin(settings.declaration(config_section())),
      extension.ToolPlugin(
        extension.ToolContribution(..extension.empty_tool_contribution, routes: [
          #("ask", route),
        ]),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

fn route(
  _context: host.Context,
  method: String,
  args: dynamic.Dynamic,
) -> Result(json.Json, #(String, String)) {
  case method {
    "ask.score" -> {
      use #(question, source, lines) <- result.try(
        rpc.args(
          args,
          ["question", "source", "lines"],
          {
            use question <- decode.field("question", decode.string)
            use source <- decode.field("source", decode.string)
            use lines <- decode.field("lines", decode.list(decode.string))
            decode.success(#(question, source, lines))
          },
          "ask.score takes a question, a source and a list of lines",
        )
        |> result.map_error(fn(message) { #("invalid", message) }),
      )
      score(question, source, lines)
      |> result.map_error(fn(message) { #("unavailable", message) })
    }
    _ -> Error(#("unavailable", "unknown ask operation"))
  }
}

/// Null without an endpoint.
fn score(
  question: String,
  source: String,
  lines: List(String),
) -> Result(json.Json, String) {
  use config <- result.try(settings.load_section(config_section()))
  case config.endpoint {
    None | Some("") -> Ok(json.null())
    Some(endpoint) -> {
      let headers = case
        credentials.service(
          settings.home(),
          "ask",
          decode.at(["apiKey"], decode.string),
        )
      {
        Ok(key) if key != "" -> [#("authorization", "Bearer " <> key)]
        _ -> []
      }
      use #(status, body) <- result.try(
        http.post_json(
          endpoint,
          headers,
          wire.request(config.model, config.thinking, question, source, lines),
          buffered.Timeouts(60_000, 10_000),
        )
        |> result.replace_error("the ask endpoint could not be reached"),
      )
      wire.scores(status, body, list.length(lines))
      |> result.map(json.array(_, json.float))
    }
  }
}
