//// Drops encrypted provider reasoning from old transcript rows. Only the
//// provider that wrote it can read it, and a request stays valid without it.

import albedo_model as types
import albedo_openai/replay
import albedo_sdk/transcript_codec
import gleam/option.{type Option, None}

/// The row in `payload`, compressed or not, as an uncompressed packed row
/// without its encrypted reasoning. None when there is nothing to drop: the
/// row holds none, was stripped before, or does not decode.
///
/// Only an OpenAI Responses reasoning item is stripped. Claude and Bedrock
/// signatures stay: those providers can refuse a conversation that is missing
/// one between two others, which a single row cannot rule out.
pub fn strip(payload: BitArray) -> Option(BitArray) {
  case transcript_codec.unpack(payload, fn(_) { Error(Nil) }) {
    Ok(types.Replay(item)) ->
      replay.expire(item)
      |> option.map(fn(item) { transcript_codec.pack(types.Replay(item)) })
    _ -> None
  }
}
