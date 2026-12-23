//// The built-in session commands and the Python kernel's `commands` object.

import albedo_ext_commands/client
import albedo_sdk/cache_ttl
import albedo_sdk/capability
import albedo_sdk/command.{
  type Command, type Invocation, Accounts, Argument, Command, Compact,
  CompactAtGet, CompactAtSet, ContextPage, ContextSummary, Data, EffortGet,
  EffortSelect, ModelCall, ModelGet, ModelSelect, NameGet, NameSelect,
  NameSuggest, Refresh, ReloadCatalogs, Shake, TierGet, TierSelect, UserCall,
}
import albedo_sdk/context_limits
import albedo_sdk/extension
import gleam/dict
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub fn extension() -> extension.Extension {
  extension.Extension(
    "commands",
    "Session commands shared by the CLI menu and the Python kernel.",
    [],
    [
      extension.CommandPlugin([
        model(),
        reload(),
        context_inspect(),
        compact(),
        shake(),
        compact_at(),
        raise_cap(),
        effort(),
        tier(),
        fast(),
        live_output(),
        rename(),
        command.resource(
          "/retitle",
          "Generate a new session name from this conversation (user only).",
        ),
        accounts(),
      ]),
      extension.ClientPlugin(client.commands()),
      extension.ToolPlugin(
        extension.ToolContribution(
          ..extension.empty_tool_contribution,
          instructions: naming_instructions,
          python_modules: ["commands"],
        ),
      ),
    ],
    extension.no_initialise,
    tables: [],
    uses:,
  )
}

/// The host capabilities this extension uses: `/raise-cap` reads and changes
/// the models whose context cap is raised for every session.
const uses = [capability.Selection]

const naming_instructions =
  "Session name: the session list shows what this session is called, and until named it falls back to the latest message. A background request names it alongside the first message. Once you know what the session is for, usually after the first exchange, name it yourself with `await commands.rename(\"fix flaky upload tests\")`. "
  <> command.naming_guidance
  <> " Rename it when the work turns out to be something else, but not for small shifts. If the user has already named the session, rename keeps their name. `await commands.rename()` says who named it."

fn user_action(command: String) -> String {
  "This is a user action, so the model cannot do it. Ask the user to run "
  <> command
  <> " between turns."
}

fn rename() -> Command(Invocation) {
  Command(
    "/rename",
    "Show what this session is called and who named it, or name it. The model names a session the user has not named, once it is clear what the session is for, and again when that changes; the user's own name always wins.",
    [
      Argument(
        "name",
        "what to call the session; omit to show its name",
        False,
        [],
      ),
    ],
    True,
    False,
    False,
    None,
    fn(ctx: Invocation, caller, args) {
      use value <- result.try(case caller, dict.get(args, "name") {
        _, Error(_) -> state(ctx, NameGet)
        ModelCall, Ok(name) -> state(ctx, NameSuggest(name))
        UserCall, Ok(name) -> state(ctx, NameSelect(Some(name)))
      })
      Ok(Data(value))
    },
  )
}

fn accounts() -> Command(Invocation) {
  Command(
    "/accounts",
    "List provider accounts with their labels, projects, limits, and the profiles that use them; secret values are never returned.",
    [],
    True,
    False,
    False,
    None,
    fn(ctx: Invocation, _caller, _args) {
      state(ctx, Accounts) |> result.map(Data)
    },
  )
}

fn effort() -> Command(Invocation) {
  Command(
    "/effort",
    "Show reasoning effort and its source, or choose inherit, default, or an available level. During a turn the choice applies from the next request. The model changes its own only when the user or its task names the level: a change can drop the provider's prompt cache, as it does on Claude and Gemini, and the next request then pays for the whole context again.",
    [
      Argument(
        "level",
        "reasoning effort level, inherit for the profile choice, or default for the model default; omit to show the current setting",
        False,
        ["low", "medium", "high"],
      ),
    ],
    True,
    False,
    False,
    None,
    fn(ctx: Invocation, caller, args) {
      use value <- result.try(case dict.get(args, "level") {
        Error(_) -> state(ctx, EffortGet)
        Ok(level) -> state(ctx, EffortSelect(level, caller))
      })
      Ok(Data(value))
    },
  )
}

fn tier() -> Command(Invocation) {
  Command(
    "/tier",
    "Show the session's tier and the tiers its model offers, or choose one. A tier can cost more. The model may choose its own, on the same terms as /effort.",
    [
      Argument(
        "tier",
        "a tier id the model's provider extension offers, or default to follow the provider default; omit to show the current setting",
        False,
        [],
      ),
    ],
    True,
    False,
    False,
    None,
    fn(ctx: Invocation, caller, args) {
      use value <- result.try(case dict.get(args, "tier") {
        Error(_) -> state(ctx, TierGet)
        Ok(id) -> state(ctx, TierSelect(Some(id), caller))
      })
      Ok(Data(value))
    },
  )
}

fn fast() -> Command(Invocation) {
  command.resource(
    "/fast",
    "Toggle fast mode for this session (user only; may affect provider billing).",
  )
}

fn live_output() -> Command(Invocation) {
  command.resource(
    "/live-output",
    "Show or choose how this session's replies stream to watchers: stream, capped (a slow preview past 200 tokens a second), off (replies appear when they commit; tool progress stays live), or default to follow the settings (user only).",
  )
}

fn model() -> Command(Invocation) {
  Command(
    "/model",
    "Show this session's provider and model, or switch it. Switching is a user action that needs an idle session; done from the terminal or web, it also sets the model new sessions start on.",
    [
      Argument(
        "model",
        "model id to switch to (user only); omit to show the current selection",
        False,
        [],
      ),
      Argument(
        "provider",
        "configured provider name, needed only when switching providers",
        False,
        [],
      ),
      Argument(
        "effort",
        "reasoning effort for the new model: inherit, default, or a supported level; omit to preserve the current choice",
        False,
        [],
      ),
    ],
    True,
    False,
    False,
    None,
    fn(ctx: Invocation, caller, args) {
      // A model call is always mid-turn, so it may only read the selection.
      let given = fn(name) {
        case dict.get(args, name) {
          Ok(value) if value != "" -> Some(value)
          _ -> None
        }
      }
      let provider = given("provider")
      use value <- result.try(case caller, dict.get(args, "model") {
        ModelCall, Ok(_) -> Error(user_action("/model"))
        _, Error(_) ->
          case provider, given("effort") {
            None, None -> state(ctx, ModelGet)
            Some(_), _ -> Error("provider requires model")
            None, Some(_) ->
              Error("effort requires model; /effort changes it alone")
          }
        UserCall, Ok(model) ->
          state(ctx, ModelSelect(model, provider, given("effort")))
      })
      Ok(Data(value))
    },
  )
}

fn reload() -> Command(Invocation) {
  Command(
    "/reload",
    "Reload persona source files with /reload personas, or cached runtime data: the model catalogs (models.dev and each enabled provider's own list, such as Alibaba or Codex), the session's skills catalog and extension context, or both. A catalog that cannot be fetched keeps its previous list and is named in the result.",
    [
      Argument(
        "target",
        "models (every model catalog), session (skills, context, and commands), personas (import changed persona files), or omit for models and session",
        False,
        ["models", "session", "personas"],
      ),
    ],
    False,
    False,
    False,
    None,
    fn(ctx: Invocation, _caller, args) {
      case dict.get(args, "target") {
        Ok("models") -> {
          use #(notice, catalogs) <- result.try(catalogs_reload(ctx))
          Ok(
            reloaded("models", notice <> " /model now shows the latest lists.", [
              #("catalogs", catalogs),
            ]),
          )
        }
        Ok("session") -> state(ctx, Refresh) |> result.map(Data)
        Ok(target) ->
          Error(
            "unknown reload target "
            <> target
            <> "; available: models, session, personas",
          )
        Error(_) -> {
          use #(notice, catalogs) <- result.try(catalogs_reload(ctx))
          use _ <- result.try(cache_ttl.reload())
          use _ <- result.try(state(ctx, Refresh))
          Ok(
            reloaded(
              "models+session",
              notice
                <> " Cache TTL table reloaded; extension context, skills catalog, and session commands rescanned.",
              [#("catalogs", catalogs)],
            ),
          )
        }
      }
    },
  )
}

fn reloaded(
  scope: String,
  message: String,
  extra: List(#(String, json.Json)),
) -> command.Outcome {
  Data(
    json.object([
      #("reloaded", json.string(scope)),
      #("message", json.string(message)),
      ..extra
    ]),
  )
}

/// Reloads every enabled model catalog. One that fails keeps its previous
/// list, and the notice names it rather than claiming it was refreshed.
fn catalogs_reload(ctx: Invocation) -> Result(#(String, json.Json), String) {
  use reloaded <- result.try(typed_state(ctx, ReloadCatalogs))
  use outcomes <- result.map(case reloaded {
    command.CatalogsReloaded(outcomes) -> Ok(outcomes)
    _ -> Error("could not read the reloaded model catalogs")
  })
  let value = command.result_json(reloaded)
  let done =
    list.filter_map(outcomes, fn(outcome) {
      case outcome {
        #(name, Ok(_)) -> Ok(name)
        #(_, Error(_)) -> Error(Nil)
      }
    })
  let failed =
    list.filter_map(outcomes, fn(outcome) {
      case outcome {
        #(name, Error(error)) -> Ok(#(name, error))
        #(_, Ok(_)) -> Error(Nil)
      }
    })
  let kept =
    failed
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    |> list.map(fn(item) { item.0 <> " (" <> item.1 <> ")" })
  let notice = case done, kept {
    [], [] -> "No enabled model catalog to reload."
    _, [] -> "Reloaded model catalogs: " <> string.join(done, ", ") <> "."
    [], _ ->
      "No model catalog reloaded; kept " <> string.join(kept, "; ") <> "."
    _, _ ->
      "Reloaded model catalogs: "
      <> string.join(done, ", ")
      <> "; kept the previous list for "
      <> string.join(kept, "; ")
      <> "."
  }
  #(notice, value)
}

pub fn compact_at() -> Command(Invocation) {
  Command(
    "/compact-at",
    "Show this session's effective context window, or set the token window this session compacts against (e.g. 100k, 250000, or default).",
    [
      Argument(
        "window",
        "token window for this session (e.g. 100k, 250000, 1m), or default to restore the model's window; omit to show the current setting",
        False,
        ["default"],
      ),
    ],
    True,
    False,
    False,
    None,
    fn(ctx: Invocation, _caller, args) {
      use value <- result.try(case dict.get(args, "window") {
        Error(_) -> state(ctx, CompactAtGet)
        Ok(raw) -> {
          use tokens <- result.try(case string.lowercase(string.trim(raw)) {
            "default" | "reset" | "off" -> Ok(None)
            _ -> context_limits.parse_tokens(raw) |> result.map(Some)
          })
          state(ctx, CompactAtSet(tokens))
        }
      })
      Ok(Data(value))
    },
  )
}

fn compact() -> Command(Invocation) {
  Command(
    "/compact",
    "Compact this idle session now using its active compaction strategy, or switch the session to the named strategy first (rolling for a text summary before changing to a model without image input). The transcript is preserved.",
    [
      Argument(
        "strategy",
        "compaction strategy to switch this session to; omit to keep the active one",
        False,
        ["snapcompact", "rolling", "coding-lcm", "persistent-agent"],
      ),
    ],
    False,
    False,
    False,
    None,
    fn(ctx: Invocation, caller, args) {
      case caller {
        ModelCall -> Error(user_action("/compact"))
        UserCall ->
          state(ctx, Compact(option.from_result(dict.get(args, "strategy"))))
          |> result.map(Data)
      }
    },
  )
}

fn shake() -> Command(Invocation) {
  Command(
    "/shake",
    "List the pictures and audio and video clips this session's history holds, or drop some from it for good: by kind (audio, video, image, all) or by id. A request carries at most 64 MiB of clips, so new ones are refused once the history holds that much. Dropping changes earlier messages, a one-time break of the provider's prompt cache.",
    [
      Argument(
        "media",
        "audio, video, image, all, or ids from the listing, separated by spaces; omit to list",
        False,
        ["audio", "video", "image", "all"],
      ),
    ],
    True,
    False,
    False,
    None,
    fn(ctx: Invocation, _caller, args) {
      let selectors =
        dict.get(args, "media")
        |> result.unwrap("")
        |> string.replace(",", " ")
        |> string.split(" ")
        |> list.filter(fn(word) { word != "" })
      state(ctx, Shake(selectors)) |> result.map(Data)
    },
  )
}

/// Raises a model's context cap to the provider's maximum window, or restores
/// its default window. The choice is global: every session on the model uses
/// it from its next request.
fn raise_cap() -> Command(Invocation) {
  Command(
    "/raise-cap",
    "Raise the model's context window to the provider's maximum, or restore its default. Models degrade over long contexts, so the default window stays unless you raise it. Applies to every session on the model from its next request.",
    [
      Argument(
        "state",
        "on raises the cap, off restores the default window; omit to toggle",
        False,
        ["on", "off"],
      ),
      Argument("model", "model id; omit for this session's model", False, []),
    ],
    False,
    False,
    False,
    None,
    fn(ctx: Invocation, caller, args) {
      case caller {
        ModelCall ->
          Error("Ask the user to run /raise-cap to change the context cap.")
        UserCall -> {
          use model <- result.try(resolve_raise_cap_model(ctx, args))
          let raised = list.contains(ctx.selection.raised_caps(), model)
          use raise <- result.try(case dict.get(args, "state") {
            Ok("on") -> Ok(True)
            Ok("off") -> Ok(False)
            Ok(other) -> Error("state must be on or off, not " <> other)
            Error(_) -> Ok(!raised)
          })
          use _ <- result.try(ctx.selection.raise_cap(model, raise))
          let message = case raise {
            True ->
              "Raised the context cap for "
              <> model
              <> ": sessions on it use the provider's maximum window from their next request. /context shows the window."
            False -> "Restored the default context window for " <> model <> "."
          }
          Ok(
            Data(
              json.object([
                #("model", json.string(model)),
                #("raised", json.bool(raise)),
                #("message", json.string(message)),
              ]),
            ),
          )
        }
      }
    },
  )
}

fn resolve_raise_cap_model(
  ctx: Invocation,
  args: dict.Dict(String, String),
) -> Result(String, String) {
  case dict.get(args, "model") {
    Ok(model) -> Ok(model)
    Error(_) -> {
      use value <- result.try(typed_state(ctx, ModelGet))
      case value {
        command.SelectedModel(selection) -> Ok(selection.model)
        _ -> Error("could not read this session's model")
      }
    }
  }
}

fn context_inspect() -> Command(Invocation) {
  Command(
    "/context",
    "Read the prepared model request: one summary, or a bounded page of one section.",
    [
      Argument("section", "section id as listed by the summary", False, []),
      Argument("page", "0-based page number within the section", False, []),
    ],
    True,
    False,
    False,
    None,
    fn(ctx: Invocation, _caller, args) {
      use value <- result.try(case dict.get(args, "section") {
        Error(_) -> state(ctx, ContextSummary)
        Ok(section) -> {
          use page <- result.try(
            dict.get(args, "page")
            |> result.unwrap("0")
            |> int.parse
            |> result.replace_error("page must be a number"),
          )
          state(ctx, ContextPage(section, page))
        }
      })
      Ok(Data(value))
    },
  )
}

fn state(ctx: Invocation, op: command.StateOp) -> Result(json.Json, String) {
  typed_state(ctx, op) |> result.map(command.result_json)
}

fn typed_state(
  ctx: Invocation,
  op: command.StateOp,
) -> Result(command.StateResult, String) {
  ctx.state(op) |> result.map_error(command.state_error_text)
}
