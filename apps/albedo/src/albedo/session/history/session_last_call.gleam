//// The session's last turn call, rebuilt after a daemon restart for the
//// extensions that repeat it, such as the cache warmer. The call itself lived
//// in their memory only; its request row keeps the prefix identity, usage,
//// and timing, and the transcript what it carried, so the request is built
//// again the way the turn built it and kept only when its prefix identity is
//// the row's.

import albedo/agent/context/provider_request
import albedo/records/storage/requests
import albedo/runtime
import albedo/runtime/request/clip_cost
import albedo/session/history/session_history
import albedo/session/history/session_provider
import albedo/session/session_state
import albedo_model as types
import albedo_model/size
import albedo_sdk/compaction
import albedo_sdk/extension
import albedo_sdk/transcript
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result

/// The last turn call and the background calls that repeated it since, or
/// `None` when there is none to rebuild or the rebuild is not that call: a
/// later compaction, another model or provider, or a transcript that no
/// longer gives the same request.
pub fn restore(
  state: session_state.State(message),
) -> #(session_state.State(message), Option(#(extension.SentCall, Int))) {
  case rebuild(state) {
    Ok(#(state, Some(rebuilt))) -> #(
      state,
      matching(
        rebuilt.turn,
        rebuilt.pings,
        rebuilt.upstream,
        rebuilt.request,
        rebuilt.prefix,
      ),
    )
    Ok(#(state, None)) -> #(state, None)
    Error(_) -> #(state, None)
  }
}

/// The request the last turn call would send now, with what the strategy
/// observed building it, for a read of the prepared context after the kernel
/// and snapshot went. Unlike `restore` it does not require the prefix identity
/// the turn recorded: an inspector shows the rebuilt request, which a changed
/// instruction or saved strategy state may have moved. `None` when there is no
/// such turn or it was another model or provider.
pub fn restore_context(
  state: session_state.State(message),
) -> #(
  session_state.State(message),
  Option(
    #(types.Request, Option(compaction.Observation), types.Protocol, size.Route),
  ),
) {
  case rebuild(state) {
    Ok(#(state, Some(rebuilt))) -> #(
      state,
      Some(#(
        rebuilt.request,
        rebuilt.observation,
        rebuilt.upstream.protocol,
        clip_cost.route(
          rebuilt.upstream.endpoint,
          rebuilt.request.model,
          rebuilt.upstream.images,
        ),
      )),
    )
    Ok(#(state, None)) -> #(state, None)
    Error(_) -> #(state, None)
  }
}

/// One turn call built again from the transcript.
type Rebuilt {
  Rebuilt(
    turn: requests.Row,
    pings: List(requests.Row),
    upstream: extension.Upstream,
    request: types.Request,
    prefix: requests.Prefix,
    observation: Option(compaction.Observation),
  )
}

fn rebuild(
  state: session_state.State(message),
) -> Result(#(session_state.State(message), Option(Rebuilt)), String) {
  use kernel <- result.try(option.to_result(
    session_state.composition(state),
    "no composition",
  ))
  use last <- result.try(requests.last_turn(
    runtime.ledger(state.host),
    state.info.id,
  ))
  case last {
    None -> Ok(#(state, None))
    Some(#(turn, pings)) -> {
      // Read for this rebuild only; the session keeps no copy.
      use loaded <- result.try(session_history.ensure_history(state))
      use #(state, upstream) <- result.try(session_provider.configured_client(
        state,
      ))
      let through =
        types.protocol_name(upstream.protocol) <> ":" <> upstream.endpoint
      case turn.seq {
        Some(seq)
          if turn.model == state.info.model
          && turn.profile == state.info.provider
          && turn.provider == through
        -> {
          use carried <- result.try(before(loaded.history, seq))
          use inputs <- result.try(session_history.projected_entries(
            Some(carried),
            state.info.provider,
            state.info.protocol,
          ))
          use #(request, prefix, observation) <- result.map(
            provider_request.rebuild_observed(
              state.host,
              kernel,
              state.info.model,
              upstream.resolved_effort,
              state.pin,
              upstream,
              list.reverse(inputs),
              turn.input_tokens,
              Some(seq - 1),
            ),
          )
          #(
            state,
            Some(Rebuilt(turn, pings, upstream, request, prefix, observation)),
          )
        }
        _ -> Ok(#(state, None))
      }
    }
  }
}

/// The rebuilt call, when its prefix identity is the turn row's.
fn matching(
  turn: requests.Row,
  pings: List(requests.Row),
  upstream: extension.Upstream,
  request: types.Request,
  prefix: requests.Prefix,
) -> Option(#(extension.SentCall, Int)) {
  use <- bool.guard(prefix != requests.row_prefix(turn), None)
  let latest = list.last(pings) |> result.unwrap(turn)
  Some(#(
    extension.SentCall(
      as_recorded(upstream, request, turn),
      prefix,
      requests.row_usage(turn),
      upstream.cache_marks(request),
      turn.profile,
      upstream.endpoint,
      upstream.protocol,
      latest.started_ms,
      latest.finished_ms,
    ),
    list.length(pings),
  ))
}

/// `request` with the output limit and room its row recorded, which the
/// call resolved once as it was sent: the route's calibration has moved since,
/// this call's own report included, and would resolve another. A row written
/// before they were recorded leaves them for `extension.as_sent`.
fn as_recorded(
  upstream: extension.Upstream,
  request: types.Request,
  turn: requests.Row,
) -> types.Request {
  case turn.max_output_tokens, turn.output_room {
    None, None -> extension.as_sent(upstream, request)
    limit, room -> types.restore_output(request, limit, room)
  }
}

/// The loaded transcript, newest first, as it stood before row `seq`.
fn before(
  history: Option(List(transcript.Entry)),
  seq: Int,
) -> Result(List(transcript.Entry), String) {
  use history <- result.try(option.to_result(history, "transcript not loaded"))
  list.try_fold(list.reverse(history), [], fn(kept, entry) {
    case entry.source {
      Some(transcript.SourceRef(_, at)) if at < seq -> Ok([entry, ..kept])
      Some(_) -> Ok(kept)
      None -> Error("a transcript entry without its row")
    }
  })
}
