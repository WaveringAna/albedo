//// Where a client shows an extension, and the one line it shows beside it.
//// Presentation only: selection, dependencies and quarantine ignore it.

import albedo_bytes/scalars
import albedo_sdk/extension
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// The shelf a built-in extension sits on, and its one-line description.
const built_in = [
  #("rolling", #("memory", "one running summary + recent tail")),
  #("coding-lcm", #("memory", "summaries tied to their sources")),
  #("persistent-agent", #("memory", "its own memories, across days")),
  #("snapcompact", #("memory", "history as images, folds instantly")),
  #("notes", #("memory", "notes it rewrites at each fold")),
  #("honcho", #("memory", "cross-session memory over honcho")),
  #("web-search", #("reach", "search via signed-in providers")),
  #("exa", #("reach", "exa as a search provider")),
  #("searxng", #("reach", "search your SearXNG instance")),
  #("browser", #("reach", "drive chrome or chromium")),
  #("cua", #("reach", "drive native desktop apps")),
  #("remote", #("reach", "run its kernel on another machine")),
  #("colab", #("reach", "google colab gpu runtimes")),
  #("view", #("reach", "see its own diffs as images")),
  #("mcp", #("reach", "tool servers over mcp")),
  #("editor-mcp", #("reach", "mcp servers your editor shares")),
  #("discord", #("channels", "a discord bot for the session")),
  #("photon", #("channels", "imessage bridge over photon")),
  #("macos-messages", #("channels", "read and send macOS Messages")),
  #("webhooks", #("channels", "signed requests wake a session")),
  #("proxy", #("channels", "your models as an openai api")),
  #("hooks", #("channels", "command and python hooks")),
  #("claude", #("providers", "claude pro/max or an api key")),
  #("codex", #("providers", "chatgpt plus/pro for codex models")),
  #("albedo-proxy", #("providers", "another albedo's models")),
  #("openai", #("providers", "openai-compatible api keys")),
  #("stencil", #("providers", "stencil, for picking lines")),
  #("anthropic-api", #("providers", "anthropic-compatible api keys")),
  #("opencode-go", #("providers", "opencode go subscription")),
  #("opencode-zen", #("providers", "opencode zen gateway")),
  #("bedrock", #("providers", "claude on amazon bedrock")),
  #("vertex", #("providers", "gemini on google vertex ai")),
  #("google-ai-studio", #("providers", "gemini with an ai studio key")),
  #("perplexity", #("providers", "perplexity models and search")),
  #("mistral", #("providers", "mistral's own api")),
  #("nexus", #("providers", "fireworks router models with tiers")),
  #("acp", #("providers", "external coding agents over acp")),
  #("models", #("providers", "models.dev catalog of limits")),
  #("run", #("builtins", "start programs without a shell")),
  #("direnv", #("builtins", "load allowed .envrc files for jobs")),
  #("nix", #("builtins", "adapt nix for jj and cache dev shells")),
  #("mbx", #("builtins", "share cargo builds across checkouts")),
  #("rex", #("builtins", "rex commands act from the chat's pane")),
  #("files", #("builtins", "read, search and edit files")),
  #("ask", #("builtins", "finds the lines that answer a question")),
  #("commands", #("builtins", "slash commands, shared with python")),
  #("instructions", #("builtins", "loads AGENTS.md and friends")),
  #("skills", #("builtins", "agent skills on demand")),
  #("personas", #("builtins", "imported versioned agent personas")),
  #("memory", #("builtins", "project memory and a journal")),
  #("export", #("builtins", "save a session with secrets removed")),
  #("links", #("builtins", "linked workspaces share memory")),
  #("work", #("builtins", "the shared work ledger")),
  #("mail", #("builtins", "letters between sessions")),
  #("agents", #("builtins", "spawn and watch child agents")),
  #("worktrees", #("builtins", "isolated worktrees for sessions and agents")),
  #("jj", #("builtins", "jujutsu workspaces as worktrees")),
  #("git", #("builtins", "git worktrees for parallel work")),
  #("schedule", #("builtins", "reminders and heartbeats")),
  #("artifacts", #("builtins", "pages it makes beside the chat")),
  #("paperclips", #("builtins", "its vent channel")),
  #("checklist", #("builtins", "a checklist it clears before stopping")),
  #("questions", #("builtins", "asks you or another agent to choose")),
  #("warm", #("builtins", "keeps the prompt cache warm")),
  #("lcm-memory", #("builtins", "reads lcm summaries back")),
  #("snapcompact-memory", #("builtins", "reads the snapcompact archive")),
]

/// The settings label names the extension in both its catalog entry and pane.
/// An extension with only a sign-in or search service can supply its name there.
pub fn title(item: extension.Extension) -> String {
  list.find_map(item.plugins, fn(plugin) {
    case plugin {
      extension.SettingsPlugin(section) if section.label != "" ->
        Ok(section.label)
      _ -> Error(Nil)
    }
  })
  |> result.lazy_or(fn() {
    list.find_map(item.plugins, fn(plugin) {
      case plugin {
        extension.LoginPlugin(login)
          if login.provider == item.name && login.label != ""
        -> Ok(login.label)
        extension.SearchPlugin(search)
          if search.name == item.name && search.label != ""
        -> Ok(search.label)
        _ -> Error(Nil)
      }
    })
  })
  |> result.unwrap(item.name)
  |> scalars.take(256)
}

/// The shelf for `name`: a built-in's own, else one read from what it
/// contributes (`plugins` as the catalog names them).
pub fn shelf(name: String, plugins: List(String)) -> String {
  case list.key_find(built_in, name) {
    Ok(#(shelf, _)) -> shelf
    Error(_) -> derived(plugins)
  }
}

/// The one line a client shows beside `name`, when it has one.
pub fn summary(name: String) -> Option(String) {
  case list.key_find(built_in, name) {
    Ok(#(_, line)) -> Some(line)
    Error(_) -> None
  }
}

fn derived(plugins: List(String)) -> String {
  let has = list.contains(plugins, _)
  case
    has("compaction") || has("notes"),
    has("model_provider") || has("models")
  {
    True, _ -> "memory"
    False, True -> "providers"
    False, False -> "reach"
  }
}
