//// The latest usage a session row keeps, read from and written to its columns.

import albedo/generated/sql/records/history/conversation_sql
import albedo/records/usage/cache_fade
import albedo/records/usage/usage
import gleam/json
import gleam/option.{type Option, None, Some}
import sqlight

/// `None` when the session has not recorded any usage.
pub fn decode(
  row: conversation_sql.SessionUsageRow,
) -> Result(Option(usage.Metadata), String) {
  let conversation_sql.SessionUsageRow(
    model,
    recorded_at,
    prompt,
    completion,
    cached,
    creation,
    write_5m,
    write_1h,
    reasoning,
    cache,
    missed,
    drifted,
  ) = row
  let cache_loss = usage.loss_from(missed, drifted)
  // A fading that no longer parses only loses the footer's countdown.
  let cache =
    option.then(cache, fn(stored) {
      json.parse(stored, cache_fade.decoder()) |> option.from_result
    })
  case model, recorded_at, prompt, completion {
    None, None, None, None -> Ok(None)
    Some(model), Some(recorded_at), None, None ->
      Ok(
        Some(usage.Metadata(
          model,
          recorded_at,
          None,
          cache,
          None,
          cache_loss,
          None,
        )),
      )
    Some(model), Some(recorded_at), Some(prompt), Some(completion) ->
      Ok(
        Some(usage.Metadata(
          model,
          recorded_at,
          Some(usage.Tokens(
            prompt,
            completion,
            cached,
            creation,
            write_5m,
            write_1h,
            reasoning,
          )),
          cache,
          None,
          cache_loss,
          None,
        )),
      )
    _, _, _, _ -> Error("inconsistent saved usage metadata")
  }
}

pub fn record_in(
  db: sqlight.Connection,
  id: String,
  metadata: usage.Metadata,
) -> Result(Nil, String) {
  let usage.Metadata(model, recorded_at, tokens, cache, _, cache_loss, _) =
    metadata
  let #(missed, drifted) = usage.loss_tokens(cache_loss)
  let #(prompt, completion, cached, creation, write_5m, write_1h, reasoning) = case
    tokens
  {
    Some(usage.Tokens(
      prompt,
      completion,
      cached,
      creation,
      write_5m,
      write_1h,
      reasoning,
    )) -> #(
      Some(prompt),
      Some(completion),
      cached,
      creation,
      write_5m,
      write_1h,
      reasoning,
    )
    None -> #(None, None, None, None, None, None, None)
  }
  let cache =
    option.map(cache, fn(fade) { json.to_string(cache_fade.to_json(fade)) })
  conversation_sql.record_usage_in(
    db: db,
    usage_model: Some(model),
    usage_recorded_at: Some(recorded_at),
    usage_prompt_tokens: prompt,
    usage_completion_tokens: completion,
    usage_cached_prompt_tokens: cached,
    usage_cache_creation_tokens: creation,
    usage_cache_write_5m_tokens: write_5m,
    usage_cache_write_1h_tokens: write_1h,
    usage_reasoning_tokens: reasoning,
    usage_cache: cache,
    usage_cache_miss_tokens: missed,
    usage_cache_drift_tokens: drifted,
    id: id,
  )
}
