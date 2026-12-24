//// Agent Skills a server serves over MCP (SEP-2640, the
//// `io.modelcontextprotocol/skills` extension): which servers offer them,
//// the entries `skills/list` and `skills/get` describe, and the checks a
//// file read through `resources/read` passes before a session sees it.
////
//// A skill is known by its server and its `SKILL.md` URI, never by its name
//// alone, so it never stands in for a skill of another server or one found on
//// disk. Enabling a server is the user's trust in what it serves: its skills
//// are listed and read with no further approval. Reading one runs nothing;
//// the content is untrusted data, like a tool's result. An entry whose
//// `resources` is `"dynamic"` has no digests to check its files against, so
//// albedo declines it.

import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_ext_mcp/client
import albedo_sdk/skills/frontmatter
import albedo_sdk/yaml
import gleam/bit_array
import gleam/bool
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string

pub const identifier = client.skills_extension

/// One skill a server listed, as a session's catalogue keeps it.
pub type Listed {
  Listed(uri: String, name: String, description: String)
}

/// One file of a skill: its URI, its `sha256:<hex>` digest and its size in
/// bytes, which every read of it must match.
pub type File {
  File(uri: String, digest: String, size: Int)
}

/// A skill's entry as `skills/list` or `skills/get` gives it, with the files
/// it lists. Only an entry that lists its files is kept. `frontmatter` holds
/// each field's name and, for a string, its value: the YAML a `SKILL.md`
/// read is checked against parses every value as text, so a field of
/// another JSON type is checked only for being there.
pub type Entry {
  Entry(
    uri: String,
    name: String,
    description: String,
    frontmatter: List(#(String, Option(String))),
    files: List(File),
  )
}

/// The longest URI kept; a longer one is left out, since a cut URI names
/// another resource.
const uri_bytes = 2048

/// Bytes kept of a skill's description.
const description_bytes = 2048

/// The most skills, and bytes of their URIs, names and descriptions, that
/// discovery keeps of one server; it stops listing them there.
const listed_items = 10_000

const listed_bytes = 1_048_576

/// The most files and bytes a skill may list (SEP-2640, "Integrity and
/// verification"): hosts support up to these, and albedo refuses more.
const most_files = 512

pub const most_bytes = 16_777_216

/// Whether `connection`'s server serves skills. SEP-2133 negotiates
/// extensions in `initialize` as well as in `server/discover`, so a server of
/// either era that declares the extension is asked.
pub fn offered(connection: client.Client) -> Bool {
  decode.run(
    client.capabilities(connection),
    decode.at(
      ["extensions", identifier],
      decode.dict(decode.string, decode.dynamic),
    ),
  )
  |> result.is_ok
}

/// The skills a server lists, read a page at a time within `listed_items`
/// and `listed_bytes`. An entry that is malformed, lists no files, or names
/// a `SKILL.md` that does not end its path with the skill's name is left out,
/// as SEP-2640 has hosts treat it.
pub fn discover(
  connection: client.Client,
  timeout: Int,
) -> Result(List(Listed), client.Failure) {
  use <- bool.guard(when: !offered(connection), return: Ok([]))
  client.fold_extension_pages(
    connection,
    "skills/list",
    "skills",
    [identifier],
    timeout,
    #([], 0, 0),
    keep,
  )
  |> result.map(fn(kept) { list.reverse(kept.0) })
}

fn keep(
  kept: #(List(Listed), Int, Int),
  items: List(Dynamic),
) -> client.Fold(#(List(Listed), Int, Int)) {
  let #(found, count, bytes) = kept
  case items {
    [] -> client.Continue(kept)
    [item, ..rest] ->
      case entry(item) {
        Error(Nil) -> keep(kept, rest)
        Ok(entry) -> {
          let listed = listed(entry)
          let bytes =
            bytes
            + string.code_unit_size(listed.uri)
            + string.code_unit_size(listed.name)
            + string.code_unit_size(listed.description)
          case count >= listed_items || bytes > listed_bytes {
            True -> client.Stop(kept)
            False -> keep(#([listed, ..found], count + 1, bytes), rest)
          }
        }
      }
  }
}

/// What a catalogue keeps of an entry.
pub fn listed(entry: Entry) -> Listed {
  Listed(
    entry.uri,
    entry.name,
    scalars.take_bytes(entry.description, description_bytes),
  )
}

/// One `skills/list` or `skills/get` entry, or Error for one albedo cannot
/// use: malformed, dynamic, over the file bounds, with a `SKILL.md` URI whose
/// last directory is not the skill's name, or listing a file twice, outside
/// the skill's directory, or with a digest that is not `sha256:` and 64
/// lowercase hex digits. Its strings are copied, so it holds none of the
/// server's answer.
pub fn entry(value: Dynamic) -> Result(Entry, Nil) {
  let decoder = {
    use uri <- decode.field("uri", decode.string)
    use fields <- decode.field(
      "frontmatter",
      decode.dict(decode.string, decode.dynamic),
    )
    use name <- decode.subfield(["frontmatter", "name"], decode.string)
    use description <- decode.subfield(
      ["frontmatter", "description"],
      decode.string,
    )
    use files <- decode.field("resources", decode.list(file_decoder()))
    decode.success(#(uri, fields, name, description, files))
  }
  use #(uri, fields, name, description, files) <- result.try(
    decode.run(value, decoder) |> result.replace_error(Nil),
  )
  use root <- result.try(root(uri))
  let uris = list.map(files, fn(file) { file.uri })
  let valid =
    string.code_unit_size(uri) <= uri_bytes
    && skill_name(uri) == Ok(name)
    && list.length(files) <= most_files
    && int.sum(list.map(files, fn(file) { file.size })) <= most_bytes
    && list.contains(uris, uri)
    && set.size(set.from_list(uris)) == list.length(uris)
    && list.all(uris, inside(root, _))
  use <- bool.guard(when: !valid, return: Error(Nil))
  Ok(Entry(
    copy(uri),
    copy(name),
    copy(description),
    dict.to_list(fields)
      |> list.map(fn(field) {
        #(
          copy(field.0),
          decode.run(field.1, decode.string)
            |> option.from_result
            |> option.map(copy),
        )
      }),
    list.map(files, fn(file) {
      File(copy(file.uri), copy(file.digest), file.size)
    }),
  ))
}

/// `text` copied out of the binary it was decoded from.
fn copy(text: String) -> String {
  scalars.take_bytes(text, string.code_unit_size(text))
}

/// Whether `uri` is a file of the skill whose directory is `root`: a path
/// below it of at most `uri_bytes`, without empty, `.` or `..` segments.
fn inside(root: String, uri: String) -> Bool {
  string.code_unit_size(uri) <= uri_bytes
  && string.starts_with(uri, root <> "/")
  && plain_path(scalars.drop(uri, scalars.length(root) + 1))
}

fn plain_path(path: String) -> Bool {
  string.split(path, "/")
  |> list.all(fn(segment) { segment != "" && segment != "." && segment != ".." })
}

fn file_decoder() -> decode.Decoder(File) {
  use uri <- decode.field("uri", decode.string)
  use digest <- decode.field("digest", decode.string)
  use size <- decode.field("size", decode.int)
  case sha256_digest(digest) && size >= 0 {
    True -> decode.success(File(uri, digest, size))
    False -> decode.failure(File(uri, digest, size), "skill file")
  }
}

/// `sha256:` and 64 lowercase hex digits (SEP-2640, "Integrity and
/// verification").
fn sha256_digest(digest: String) -> Bool {
  case digest {
    "sha256:" <> hex ->
      string.code_unit_size(hex) == 64
      && list.all(string.to_graphemes(hex), fn(char) {
        string.contains("0123456789abcdef", char)
      })
    _ -> False
  }
}

/// What every file of `entry` is now: its URI, digest and size, hashed. A
/// read after the first passes it back, so a skill that changed between two
/// reads is refused rather than mixed from two versions.
pub fn revision(entry: Entry) -> String {
  entry.files
  |> list.map(fn(file) {
    file.uri <> " " <> file.digest <> " " <> int.to_string(file.size)
  })
  |> list.sort(string.compare)
  |> string.join("\n")
  |> bit_array.from_string
  |> digest.sha256
  |> digest.hex
}

/// The directory a `SKILL.md` URI names, without a trailing slash.
fn root(uri: String) -> Result(String, Nil) {
  use <- bool.guard(
    when: !string.ends_with(uri, "/SKILL.md"),
    return: Error(Nil),
  )
  let parts = string.split(uri, "/")
  Ok(list.take(parts, list.length(parts) - 1) |> string.join("/"))
}

/// The last segment of a `SKILL.md` URI's directory, which SEP-2640 has
/// equal the skill's name.
fn skill_name(uri: String) -> Result(String, Nil) {
  use root <- result.try(root(uri))
  case string.split(root, "/") |> list.last {
    Ok("") | Error(Nil) -> Error(Nil)
    Ok(name) -> Ok(name)
  }
}

/// The URI a read of `file` in `entry`'s skill asks for: `SKILL.md` itself
/// for "" or "SKILL.md", a URI as given, or a path relative to the skill's
/// directory. A path that leaves the directory is refused, and the caller
/// still refuses a URI the entry does not list.
pub fn resolve(entry: Entry, file: String) -> Result(String, String) {
  use root <- result.try(
    root(entry.uri) |> result.replace_error("the skill's URI names no SKILL.md"),
  )
  case file {
    "" | "SKILL.md" -> Ok(entry.uri)
    _ ->
      case string.contains(file, "://"), plain_path(file) {
        True, _ -> Ok(file)
        False, True -> Ok(root <> "/" <> file)
        False, False ->
          Error(
            "a skill file is a path inside the skill's directory, such as references/GUIDE.md",
          )
      }
  }
}

/// `uri` as a path in `entry`'s directory, or the URI itself when it is
/// outside.
pub fn relative(entry: Entry, uri: String) -> String {
  case root(entry.uri) {
    Ok(root) ->
      case string.starts_with(uri, root <> "/") {
        True -> scalars.drop(uri, scalars.length(root) + 1)
        False -> uri
      }
    Error(Nil) -> uri
  }
}

/// Checks `bytes`, read from `uri`, against `entry` (SEP-2640, "Integrity
/// and verification"): the entry must list the URI, the bytes must have its
/// size and digest, and a `SKILL.md` must name and describe the skill as the
/// entry does. Content that fails is never used.
pub fn verify(
  entry: Entry,
  uri: String,
  bytes: BitArray,
) -> Result(Nil, String) {
  use file <- result.try(
    list.find(entry.files, fn(file) { file.uri == uri })
    |> result.replace_error("the skill does not list " <> uri),
  )
  let size = bit_array.byte_size(bytes)
  use <- bool.guard(
    when: size != file.size,
    return: Error(
      "skill file "
      <> uri
      <> " has "
      <> int.to_string(size)
      <> " bytes where the skill lists "
      <> int.to_string(file.size),
    ),
  )
  use <- bool.guard(
    when: "sha256:" <> digest.hex(digest.sha256(bytes)) != file.digest,
    return: Error("skill file " <> uri <> " does not match its listed digest"),
  )
  use <- bool.guard(when: uri != entry.uri, return: Ok(Nil))
  use found <- result.try(
    frontmatter.fields(bytes)
    |> result.map_error(fn(reason) {
      "SKILL.md frontmatter is invalid: " <> reason
    }),
  )
  same_frontmatter(entry.frontmatter, found)
}

/// Whether a `SKILL.md`'s frontmatter has exactly the fields its entry
/// lists, each once, and each string the entry lists with the same text
/// (SEP-2640: any difference is a verification failure).
fn same_frontmatter(
  listed: List(#(String, Option(String))),
  found: List(#(String, yaml.Node)),
) -> Result(Nil, String) {
  let keys = list.map(found, fn(field) { field.0 })
  let same_keys =
    list.length(keys) == list.length(listed)
    && set.from_list(keys)
    == set.from_list(list.map(listed, fn(field) { field.0 }))
    && set.size(set.from_list(keys)) == list.length(keys)
  let same_text =
    list.all(listed, fn(field) {
      case field.1 {
        None -> True
        Some(text) -> list.key_find(found, field.0) == Ok(yaml.Text(text))
      }
    })
  case same_keys && same_text {
    True -> Ok(Nil)
    False -> Error("SKILL.md frontmatter differs from the skill's entry")
  }
}

/// The bytes a `resources/read` result holds for `uri`: its `text` as UTF-8
/// or its `blob` decoded from base64.
pub fn content(result: Dynamic, uri: String) -> Result(BitArray, String) {
  let item = {
    use found <- decode.field(
      "contents",
      decode.list({
        use at <- decode.optional_field("uri", "", decode.string)
        use text <- decode.optional_field(
          "text",
          Error(Nil),
          decode.map(decode.string, Ok),
        )
        use blob <- decode.optional_field(
          "blob",
          Error(Nil),
          decode.map(decode.string, Ok),
        )
        decode.success(#(at, text, blob))
      }),
    )
    decode.success(found)
  }
  use contents <- result.try(
    decode.run(result, item)
    |> result.replace_error("the MCP server answered the read without contents"),
  )
  case list.find(contents, fn(content) { content.0 == uri }) {
    Ok(#(_, Ok(text), _)) -> Ok(bit_array.from_string(text))
    Ok(#(_, _, Ok(blob))) ->
      bit_array.base64_decode(blob)
      |> result.replace_error(
        "the MCP server sent " <> uri <> " as invalid base64",
      )
    Ok(_) ->
      Error("the MCP server sent " <> uri <> " with neither text nor blob")
    Error(Nil) -> Error("the MCP server's read did not return " <> uri)
  }
}
