//// Bounded, read-only access to this session's durable transcript rows, for
//// history an archive frame renders illegibly or its budget dropped.

import albedo_sdk/host
import albedo_sdk/rpc
import albedo_sdk/search
import albedo_sdk/tool
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None}
import gleam/result

/// The kernel's `transcript` binding: transcript.grep, transcript.read and the
/// rows transcript.ask looks in.
pub fn routes() -> List(host.Route) {
  [
    #("transcript", fn(context: host.Context, method, args) {
      case method {
        "transcript.grep" -> {
          use #(pattern, limit, offset, after, before) <- result.try(rpc.args(
            args,
            ["pattern", "limit", "offset", "after_seq", "before_seq"],
            {
              use pattern <- decode.field("pattern", decode.string)
              use limit <- decode.optional_field("limit", 10, decode.int)
              use offset <- decode.optional_field("offset", 0, decode.int)
              use after <- decode.optional_field(
                "after_seq",
                None,
                decode.optional(decode.int),
              )
              use before <- decode.optional_field(
                "before_seq",
                None,
                decode.optional(decode.int),
              )
              decode.success(#(pattern, limit, offset, after, before))
            },
            "transcript.grep takes a pattern string, integer limit and offset, and integer or None after_seq and before_seq",
          ))
          search.transcript_grep(
            context.storage,
            context.session,
            pattern,
            limit,
            offset,
            after,
            before,
            True,
          )
        }
        "transcript.read" -> {
          use #(seq, through, offset, limit) <- result.try(rpc.args(
            args,
            ["seq", "through", "offset", "limit"],
            {
              use seq <- decode.field("seq", decode.int)
              use through <- decode.optional_field(
                "through",
                None,
                decode.optional(decode.int),
              )
              use offset <- decode.optional_field("offset", 0, decode.int)
              use limit <- decode.optional_field("limit", 4000, decode.int)
              decode.success(#(seq, through, offset, limit))
            },
            "transcript.read takes an integer seq, integer or None through, and integer offset and limit",
          ))
          tool.transcript_read(
            context.storage,
            context.session,
            seq,
            through,
            offset,
            limit,
          )
        }
        "transcript.passages" -> {
          use #(words, near, bytes) <- result.try(rpc.args(
            args,
            ["words", "near", "bytes"],
            {
              use words <- decode.field("words", decode.list(decode.string))
              use near <- decode.field("near", decode.list(place()))
              use bytes <- decode.field("bytes", decode.int)
              decode.success(#(words, near, bytes))
            },
            "transcript.passages takes a list of words, a list of near [seq, line] pairs and an integer bytes",
          ))
          search.passages(context.storage, context.session, words, near, bytes)
          |> result.map(json.array(_, picked))
        }
        _ -> Error("unknown transcript operation")
      }
      |> result.map_error(fn(message) { #("transcript", message) })
    }),
  ]
}

fn place() -> decode.Decoder(#(Int, Int)) {
  use seq <- decode.field(0, decode.int)
  use line <- decode.field(1, decode.int)
  decode.success(#(seq, line))
}

fn picked(row: search.Picked) -> json.Json {
  json.object([
    #("seq", json.int(row.seq)),
    #("lines", json.int(row.lines)),
    #(
      "passages",
      json.array(row.passages, fn(passage) {
        json.object([
          #("line", json.int(passage.line)),
          #("lines", json.array(passage.lines, json.string)),
        ])
      }),
    ),
  ])
}
