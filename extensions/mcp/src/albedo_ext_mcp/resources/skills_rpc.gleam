//// The session's reach into the Agent Skills a server serves (SEP-2640):
//// `<route>.skills` is one page of `skills/list`, and `<route>.skill_read`
//// one page of one file of one skill, checked against the entry `skills/get`
//// gives for it. Both go over the session's own connection to the server
//// that serves the skill, so a skill never reads another server's resources.

import albedo_ext_mcp/catalog/skills
import albedo_ext_mcp/client
import albedo_ext_mcp/events/events_wire
import albedo_ext_mcp/resources/resources_listing
import albedo_ext_mcp/servers/endpoint
import gleam/bit_array
import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Bytes one page of skills may take, well under the kernel's frame limit.
const reply_limit = 1_048_576

/// The most bytes one read returns, as `skills.read` reads local skills.
const read_limit = 65_536

/// One page of the skills `server` lists after `cursor`: `skills`, each with
/// its `uri`, `name` and `description`; `next_cursor`, the server's, None
/// after the last page; and `truncated`, true when skills were left out to
/// keep the reply within its bound. An entry albedo cannot use, such as one
/// whose files are dynamic, is left out, as discovery leaves it out.
pub fn list_page(
  server: endpoint.Endpoint,
  cursor: Option(String),
) -> Result(json.Json, String) {
  use <- serving(server)
  let params = case cursor {
    None -> json.object([])
    Some(cursor) -> json.object([#("cursor", json.string(cursor))])
  }
  use answer <- result.try(request(server, "skills/list", params))
  let decoder = {
    use items <- decode.field("skills", decode.list(decode.dynamic))
    use next <- decode.optional_field(
      "nextCursor",
      None,
      decode.optional(decode.string),
    )
    decode.success(#(items, next))
  }
  use #(items, next) <- result.try(
    decode.run(answer, decoder)
    |> result.replace_error("the MCP server answered without skills"),
  )
  let cursor = json.nullable(next, json.string)
  let overhead =
    string.code_unit_size(json.to_string(cursor)) + resources_listing.envelope
  use <- bool.guard(
    overhead > reply_limit,
    Error("the MCP server's next cursor is too long to carry"),
  )
  let #(kept, truncated) =
    list.filter_map(items, skills.entry)
    |> list.map(fn(entry) { listed_json(skills.listed(entry)) })
    |> resources_listing.fitting(reply_limit - overhead, [])
  Ok(
    json.object([
      #("server", json.string(server.name)),
      #("skills", json.preprocessed_array(kept)),
      #("next_cursor", cursor),
      #("truncated", json.bool(truncated)),
    ]),
  )
}

fn listed_json(listed: skills.Listed) -> json.Json {
  json.object([
    #("uri", json.string(listed.uri)),
    #("name", json.string(listed.name)),
    #("description", json.string(listed.description)),
  ])
}

/// One page of `file` in the skill `server` serves at `skill`, its
/// `SKILL.md` URI: `offset` and `limit` bytes into it, as `skills.read`
/// pages a local skill's file. The skill's entry comes from `skills/get`,
/// so the read is checked against what the server serves now; a file it
/// does not list, or whose size, digest or frontmatter differs, is refused.
/// The answer's `revision` names the skill's files as the entry lists them;
/// a later read that passes it back is refused once the skill has changed,
/// so pages and files of two versions are never mixed.
/// Ok when `offset` and `limit` name a page a read can return.
pub fn window(offset: Int, limit: Int) -> Result(Nil, String) {
  use <- bool.guard(
    when: offset < 0 || limit < 1 || limit > read_limit,
    return: Error(
      "offset must be nonnegative and limit must be 1.."
      <> int.to_string(read_limit),
    ),
  )
  Ok(Nil)
}

/// The largest file a read fetches: its base64 and the JSON-RPC around it
/// must fit one MCP message, which a longer one would overrun and so close
/// the server's connection.
const frame_bytes = 12_533_760

pub fn read(
  server: endpoint.Endpoint,
  skill: String,
  file: String,
  offset: Int,
  limit: Int,
  revision: Option(String),
) -> Result(json.Json, String) {
  use _ <- result.try(window(offset, limit))
  use <- serving(server)
  use answer <- result.try(request(
    server,
    "skills/get",
    json.object([#("uri", json.string(skill))]),
  ))
  use entry <- result.try(
    decode.run(answer, decode.at(["skill"], decode.dynamic))
    |> result.replace_error(Nil)
    |> result.try(skills.entry)
    |> result.replace_error(
      "MCP server "
      <> server.name
      <> " gave no skill albedo can read at "
      <> skill
      <> "; skills whose files are dynamic or unlisted are declined",
    ),
  )
  use <- bool.guard(
    when: entry.uri != skill,
    return: Error("MCP server " <> server.name <> " answered for another skill"),
  )
  let current = skills.revision(entry)
  use <- bool.guard(
    when: option.unwrap(revision, current) != current,
    return: Error(
      "the skill changed on MCP server "
      <> server.name
      <> " since its revision was read; read its SKILL.md again",
    ),
  )
  use uri <- result.try(skills.resolve(entry, file))
  use listed <- result.try(
    list.find(entry.files, fn(listed) { listed.uri == uri })
    |> result.replace_error(
      "the skill does not list " <> skills.relative(entry, uri),
    ),
  )
  use <- bool.guard(
    when: listed.size > frame_bytes,
    return: Error(
      "skill file "
      <> skills.relative(entry, uri)
      <> " is over "
      <> int.to_string(frame_bytes)
      <> " bytes, more than one MCP message can carry as base64",
    ),
  )
  use read <- result.try(request(
    server,
    "resources/read",
    json.object([#("uri", json.string(uri))]),
  ))
  use bytes <- result.try(skills.content(read, uri))
  use _ <- result.try(skills.verify(entry, uri, bytes))
  Ok(page(server.name, entry, uri, bytes, offset, limit))
}

fn page(
  server: String,
  entry: skills.Entry,
  uri: String,
  bytes: BitArray,
  offset: Int,
  limit: Int,
) -> json.Json {
  let size = bit_array.byte_size(bytes)
  let start = int.min(offset, size)
  let taken = int.min(limit, size - start)
  let chunk = bit_array.slice(bytes, start, taken) |> result.unwrap(<<>>)
  let next = start + taken
  let #(encoding, content) = case bit_array.to_string(chunk) {
    Ok(text) -> #("utf-8", text)
    Error(Nil) -> #("base64", bit_array.base64_encode(chunk, True))
  }
  json.object([
    #("server", json.string(server)),
    #("skill", json.string(entry.uri)),
    #("revision", json.string(skills.revision(entry))),
    #("name", json.string(entry.name)),
    #("uri", json.string(uri)),
    #("path", json.string(skills.relative(entry, uri))),
    #("encoding", json.string(encoding)),
    #("content", json.string(content)),
    #("next_offset", json.int(next)),
    #("truncated", json.bool(next < size)),
    #("size", json.int(size)),
    #(
      "files",
      json.array(entry.files, fn(listed) {
        json.string(skills.relative(entry, listed.uri))
      }),
    ),
  ])
}

fn serving(
  server: endpoint.Endpoint,
  next: fn() -> Result(json.Json, String),
) -> Result(json.Json, String) {
  use <- bool.guard(
    when: !skills.offered(server.client),
    return: Error("MCP server " <> server.name <> " serves no skills"),
  )
  next()
}

fn request(
  server: endpoint.Endpoint,
  method: String,
  params: json.Json,
) -> Result(Dynamic, String) {
  client.request_with_extensions(
    server.client,
    method,
    json.to_string(params),
    [],
    [skills.identifier],
    server.call_timeout,
  )
  |> result.map_error(events_wire.failure_text)
}
