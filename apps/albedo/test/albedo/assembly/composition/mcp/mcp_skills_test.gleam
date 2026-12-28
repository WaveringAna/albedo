//// Agent Skills a configured MCP server serves (SEP-2640), through the
//// session's bundle against the fake stdio server, opened with `initialize`
//// and as a stateless 2026-07-28 server: the session's context lists the
//// skill by its server and URI, a read returns a listed file only when it
//// matches the size and digest the server lists, and a file the skill does
//// not list, or a path out of its directory, is never asked for.

import albedo/support/scratch
import albedo_ext_mcp/host/bundle.{type Bundle}
import albedo_ext_mcp/resources/skills_rpc
import albedo_ext_mcp/servers/servers
import albedo_ports/subprocess
import albedo_sdk/capabilities
import albedo_sdk/extension
import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const skill = "skill://docs/atproto/SKILL.md"

const skill_md =
  "---\nname: atproto\ndescription: Answer questions about atproto\n---\nRead references/LEXICONS.md first.\n"

const lexicons = "Lexicons are schemas.\n"

fn served() -> String {
  json.object([
    #(skill, json.string(skill_md)),
    #("skill://docs/atproto/references/LEXICONS.md", json.string(lexicons)),
  ])
  |> json.to_string
}

/// A bundle of one configured server, `docs`, serving the skill above, in
/// `mode` ("" for a server opened with `initialize`).
fn prepared(control: String, mode: String) -> Bundle {
  let _ = scratch.write(control, "skills", served())
  let _ = case mode {
    "" -> ""
    _ -> scratch.write(control, "mode", mode)
  }
  let assert Ok(python) = subprocess.on_path("python3")
  let server =
    servers.Server(
      transport: servers.Stdio(
        command: python,
        arguments: [absname("../../e2e/fake_mcp_server.py")],
        cwd: None,
        environment: dict.from_list([
          #("FAKE_MCP_CONTROL", servers.Literal(control)),
        ]),
      ),
      enabled: True,
      enabled_tools: None,
      disabled_tools: [],
      channel: False,
      startup_timeout_ms: 20_000,
      call_timeout_ms: 60_000,
      max_call_timeout_ms: None,
    )
  let config =
    servers.Config(
      servers: dict.from_list([#("docs", server)]),
      retry_ms: servers.default_retry(),
    )
  let assert Ok(prepared) =
    bundle.prepare(
      config,
      fn() { Ok(capabilities.unscoped()) },
      fn(_, _) { None },
      fn(_, _, _) { Nil },
      extension.preparation_owner(process.self()),
      None,
    )
  let assert Ok(Nil) = bundle.adopt(bundle.closer(prepared))
  prepared
}

/// The `content` of a read of `file`, or why it was refused.
fn read(prepared: Bundle, file: String) -> Result(String, String) {
  read_field(prepared, file, None, "content")
}

/// `field` of a read of `file` that names `revision`, or why it was refused.
fn read_field(
  prepared: Bundle,
  file: String,
  revision: Option(String),
  field: String,
) -> Result(String, String) {
  let assert Ok(docs) = bundle.server(bundle.servers(prepared), "docs")
  use page <- result.try(skills_rpc.read(docs, skill, file, 0, 16_384, revision))
  let assert Ok(value) =
    json.parse(json.to_string(page), decode.at([field], decode.string))
  Ok(value)
}

fn served_skills_test(mode: String) -> Nil {
  let control = scratch.directory("albedo-mcp-skills-")
  let prepared = prepared(control, mode)
  // The context names the skill by its URI, beside its server.
  let assert Ok(line) =
    bundle.context(prepared)
    |> string.split("\n")
    |> list.find(fn(line) { string.contains(line, "\"server\":\"docs\"") })
  assert json.parse(
      line,
      decode.at(["skills"], decode.list(decode.at(["uri"], decode.string))),
    )
    == Ok([skill])
  assert read(prepared, "SKILL.md") == Ok(skill_md)
  assert read(prepared, "references/LEXICONS.md") == Ok(lexicons)
  // Unlisted, and out of the skill's directory: refused before any read.
  let assert Error(_) = read(prepared, "references/OTHER.md")
  let assert Error(_) = read(prepared, "../other/SKILL.md")
  // The server now serves a file that differs from its listing.
  let _ =
    scratch.write(
      control,
      "skills-served",
      json.object([
        #(
          "skill://docs/atproto/references/LEXICONS.md",
          json.string("Lexicons are systems.\n"),
        ),
      ])
        |> json.to_string,
    )
  let assert Error(_) = read(prepared, "references/LEXICONS.md")
  let reads =
    scratch.read(control, "seen")
    |> string.split("\n")
    |> list.filter(fn(method) { method == "resources/read" })
  // SKILL.md, the listed file, and the differing one; never the others.
  assert list.length(reads) == 3
  // A read that names the revision it began with is refused once the server
  // lists the skill's files differently.
  let assert Ok(revision) = read_field(prepared, "SKILL.md", None, "revision")
  let _ = scratch.write(control, "skills-served", "{}")
  let _ =
    scratch.write(
      control,
      "skills",
      json.object([
        #(skill, json.string(skill_md)),
        #(
          "skill://docs/atproto/references/LEXICONS.md",
          json.string("Lexicons are optional.\n"),
        ),
      ])
        |> json.to_string,
    )
  let assert Error(_) =
    read_field(prepared, "references/LEXICONS.md", Some(revision), "content")
  assert read_field(prepared, "references/LEXICONS.md", None, "content")
    == Ok("Lexicons are optional.\n")
  bundle.close(bundle.closer(prepared))
  scratch.cleanup(control)
}

pub fn a_server_opened_with_initialize_serves_its_skills_test() -> Nil {
  served_skills_test("")
}

pub fn a_stateless_server_serves_its_skills_test() -> Nil {
  served_skills_test("modern")
}

@external(erlang, "filename", "absname")
fn absname(path: String) -> String
