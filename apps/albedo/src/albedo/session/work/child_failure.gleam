//// How a child that stopped on an error reads to its parent: a short plain
//// reason instead of the raw provider error, and one line per reason when
//// several children stop together.

import albedo/agent/model_loop/loop
import albedo_bytes/scalars
import albedo_model as types
import albedo_sdk/letter.{
  type StopReason, CredentialRefused, Errored, ProviderUnavailable, QuotaSpent,
  RateLimited, TimedOut,
}
import gleam/int
import gleam/list
import gleam/option.{type Option, Some}
import gleam/string

const last_words_heading = "\n\nLast message before stopping:\n"

const longest_detail = 160

const longest_roster = 12

/// Why a run that ended on `failure` stopped, as its parent reads it.
pub fn reason(failure: loop.Failure) -> StopReason {
  case failure {
    loop.ProviderFailed(error, message) ->
      case error {
        types.Refused(
          types.RateLimited(types.RateLimit(Some(types.Lasting), ..)),
          ..,
        )
        | types.Refused(types.AccountBlocked(types.OutOfCredit), ..) ->
          QuotaSpent
        types.Refused(types.RateLimited(_), ..) -> RateLimited
        types.Refused(types.CredentialRejected, ..)
        | types.Refused(types.AccountBlocked(_), ..) -> CredentialRefused
        types.Timeout(..) -> TimedOut
        types.Refused(types.Unavailable, ..)
        | types.Refused(types.Failed, Some(_), _)
        | types.ConnectionError(_)
        | types.UnexpectedEnd -> ProviderUnavailable
        _ -> Errored(clean(message))
      }
    loop.ModelStopped(_, message) | loop.RunFailed(message) ->
      Errored(clean(message))
  }
}

/// Why a session whose inputs could not start a turn is not running, as the
/// requesters waiting on it read it.
pub fn not_started(error: String) -> StopReason {
  Errored(clean("could not start a turn: " <> error))
}

/// What the parent reads when one child stops for `reason`; `words` is the
/// child's last message, when it wrote one.
pub fn format(reason: StopReason, words: Option(String)) -> String {
  let head = message(reason)
  case words {
    Some(text) -> head <> last_words_heading <> text
    _ -> head
  }
}

fn message(reason: StopReason) -> String {
  case reason {
    QuotaSpent ->
      "agent stopped because its provider's quota does not have enough usage left."
    RateLimited ->
      "agent stopped due to rate limit (its provider does not have enough usage room right now)."
    CredentialRefused ->
      "agent stopped because its provider credential was rejected or needs sign-in."
    TimedOut -> "agent stopped because its provider timed out."
    ProviderUnavailable ->
      "agent stopped because its provider was temporarily unavailable or overloaded."
    Errored(detail) -> "agent stopped due to an error (" <> detail <> ")."
  }
}

fn group_label(reason: StopReason) -> String {
  case reason {
    QuotaSpent ->
      "stopped because their provider's quota does not have enough usage left"
    RateLimited -> "stopped due to rate limit"
    CredentialRefused -> "stopped due to provider authentication error"
    TimedOut -> "stopped due to provider timeout"
    ProviderUnavailable ->
      "stopped because their provider was unavailable or overloaded"
    Errored(_) -> "stopped due to unknown error"
  }
}

/// One letter for several children that stopped together, each an agent and
/// its reason, grouped by reason in the order they first appear. Names and
/// details are enclosed (`letter.enclosed`).
pub fn batch(id: String, stopped: List(#(String, StopReason))) -> String {
  let lines =
    stopped
    |> list.map(fn(entry) { entry.1 })
    |> list.unique
    |> list.map(fn(reason) {
      let agents =
        list.filter_map(stopped, fn(entry) {
          case entry.1 == reason {
            True -> Ok(entry.0)
            False -> Error(Nil)
          }
        })
      group_line(reason, agents)
    })
    |> string.join(", ")
  "<mail id=\""
  <> id
  <> "\" from=\"children\" kind=\"unreviewed\">\n"
  <> "agents stopped together: "
  <> letter.enclosed(lines)
  <> "\n</mail>"
}

fn group_line(reason: StopReason, agents: List(String)) -> String {
  let count = int.to_string(list.length(agents)) <> " " <> group_label(reason)
  let names = roster(agents)
  case reason {
    Errored(detail) -> count <> " (" <> names <> ": " <> detail <> ")"
    _ -> count <> " (" <> names <> ")"
  }
}

fn roster(agents: List(String)) -> String {
  let shown = string.join(list.take(agents, longest_roster), ", ")
  case list.length(agents) - longest_roster {
    extra if extra > 0 -> shown <> " and " <> int.to_string(extra) <> " more"
    _ -> shown
  }
}

/// A failure message as one short line.
fn clean(message: String) -> String {
  let line =
    message
    |> string.replace("\n", " ")
    |> string.replace("\r", " ")
    |> string.replace("\t", " ")
    |> string.split(" ")
    |> list.filter(fn(word) { word != "" })
    |> string.join(" ")
  case scalars.length(line) > longest_detail {
    True -> scalars.take(line, longest_detail - 3) <> "..."
    False -> line
  }
}
