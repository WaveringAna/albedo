//// The agent definition Antigravity is launched with, and albedo's entry in
//// the manifest that tells it where definitions live. A definition with a
//// `tools` key, or without `excludeDefaultComponents`, leaves the agent on
//// its own prompt and tools; a manifest rewritten carelessly loses the
//// person's own agents. Definitions pile up, one per set of instructions,
//// unless the ones no turn uses any more are removed, and removing one a
//// turn used lately, or a directory the person made, would be worse.

import albedo/agent/acp_client/agent_file
import albedo/support/scratch
import albedo_file
import albedo_file/info
import albedo_file/revision
import albedo_sdk/profiles
import gleam/bit_array
import gleam/dict
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{None, Some}
import gleam/string

pub fn a_definition_replaces_the_prompt_and_names_no_tools_test() -> Nil {
  let made = agent_file.definition("Be albedo.\n---\nStill the body.")
  let assert [_, header, ..body] = string.split(made.content, "---\n")
  let fields =
    string.split(string.trim(header), "\n")
    |> list.filter_map(string.split_once(_, ": "))
    |> dict.from_list
  assert dict.get(fields, "name") == Ok(made.name)
  assert dict.get(fields, "excludeDefaultComponents") == Ok("true")
  assert dict.get(fields, "mainAgent") == Ok("true")
  assert dict.get(fields, "subagent") == Ok("false")
  assert !dict.has_key(fields, "tools")
  // The body is whole, a line of dashes in it included.
  let body = string.join(body, "---\n")
  assert string.contains(body, "Be albedo.\n---\nStill the body.")
  assert string.contains(body, agent_file.tool_note(profiles.Antigravity))
  assert string.contains(
    agent_file.tool_note(profiles.Antigravity),
    "call_mcp_tool",
  )
  assert string.contains(body, "\"" <> agent_file.server <> "\"")
  // Only Antigravity reaches MCP through a tool of its own.
  assert !string.contains(
    agent_file.tool_note(profiles.GenericAgent),
    "call_mcp_tool",
  )
}

pub fn the_same_instructions_share_a_name_and_others_do_not_test() -> Nil {
  let one = agent_file.definition("one")
  assert agent_file.definition("one") == one
  assert agent_file.definition("two").name != one.name
  // The name is a directory and a command line argument.
  assert string.starts_with(one.name, "albedo-")
  assert string.to_graphemes(one.name)
    |> list.all(string.contains("abcdefghijklmnopqrstuvwxyz0123456789-", _))
}

fn paths(manifest: String) -> List(String) {
  let assert Ok(found) =
    json.parse(
      manifest,
      decode.at(["entries"], decode.list(decode.at(["path"], decode.string))),
    )
  found
}

pub fn a_missing_or_empty_manifest_gets_the_one_entry_test() -> Nil {
  let assert Ok(Some(made)) = agent_file.registered(None, "/a")
  assert paths(made) == ["/a"]
  let assert Ok(Some(made)) = agent_file.registered(Some("  \n"), "/a")
  assert paths(made) == ["/a"]
}

pub fn registering_keeps_what_the_manifest_held_test() -> Nil {
  let held =
    "{\"version\":2,\"entries\":[{\"path\":\"~/mine\",\"trusted\":true},{\"path\":\"/other\"}]}"
  let assert Ok(Some(made)) = agent_file.registered(Some(held), "/a")
  assert paths(made) == ["~/mine", "/other", "/a"]
  assert json.parse(made, decode.at(["version"], decode.int)) == Ok(2)
  assert json.parse(
      made,
      decode.at(
        ["entries"],
        decode.list(decode.optionally_at(["trusted"], False, decode.bool)),
      ),
    )
    == Ok([True, False, False])
  // Listed once: registering again writes nothing.
  assert agent_file.registered(Some(made), "/a") == Ok(None)
  // A manifest with no entries yet keeps its other fields.
  let assert Ok(Some(made)) =
    agent_file.registered(Some("{\"version\":2}"), "/a")
  assert paths(made) == ["/a"]
  assert json.parse(made, decode.at(["version"], decode.int)) == Ok(2)
}

pub fn a_manifest_albedo_cannot_read_is_refused_test() -> Nil {
  let assert Error(_) = agent_file.registered(Some("[1,2]"), "/a")
  let assert Error(_) = agent_file.registered(Some("{\"entries\":3}"), "/a")
  let assert Error(_) = agent_file.registered(Some("{not json"), "/a")
  Nil
}

pub fn installing_writes_the_file_once_and_spares_a_broken_manifest_test() -> Nil {
  let home = scratch.directory("albedo-agent-file-")
  let directory = home <> "/acp/agents"
  let manifest = home <> "/gemini/config/agents.json"
  let made = agent_file.definition("instructions")
  let file = directory <> "/" <> made.name <> "/agent.md"
  let assert Ok(Nil) = agent_file.install(directory, manifest, made, 1000)
  assert albedo_file.read(file) == Ok(bit_array.from_string(made.content))
  let assert Ok(listed) = albedo_file.read(manifest)
  let assert Ok(listed) = bit_array.to_string(listed)
  assert paths(listed) == [directory]
  // A second session with other instructions adds a file, not an entry.
  let other = agent_file.definition("other instructions")
  let assert Ok(Nil) = agent_file.install(directory, manifest, other, 1000)
  assert albedo_file.read(manifest) == Ok(bit_array.from_string(listed))
  assert albedo_file.is_file(directory <> "/" <> other.name <> "/agent.md")
  // A manifest that is not one is reported and left as it was.
  let assert Ok(Nil) = albedo_file.write(manifest, <<"[]":utf8>>)
  let assert Error(_) = agent_file.install(directory, manifest, made, 1000)
  assert albedo_file.read(manifest) == Ok(<<"[]":utf8>>)
  scratch.cleanup(home)
}

pub fn definitions_no_turn_used_for_a_week_are_removed_test() -> Nil {
  let home = scratch.directory("albedo-agent-file-")
  let directory = home <> "/acp/agents"
  let manifest = home <> "/gemini/config/agents.json"
  let day = 86_400
  let now = 100 * day
  let install = fn(instructions, at) {
    let made = agent_file.definition(instructions)
    let assert Ok(Nil) = agent_file.install(directory, manifest, made, at)
    made.name
  }
  let stale = install("stale", now - 8 * day)
  let own = install("own", now - 8 * day)
  let recent = install("recent", now - 6 * day)
  // A definition a turn was launched with again is in use from then on.
  let revived = install("revived", now - 30 * day)
  assert install("revived", now - day) == revived
  // What albedo did not generate is not its to remove.
  let theirs = directory <> "/reviewer/agent.md"
  let assert Ok(Nil) = albedo_file.ensure_directory(directory <> "/reviewer")
  let assert Ok(Nil) = albedo_file.write(theirs, <<"theirs":utf8>>)
  let assert Ok(Nil) = albedo_file.ensure_directory(directory <> "/albedo-x")

  assert agent_file.sweep(directory, own, now) == [stale]
  let assert Ok(left) = info.list(directory)
  assert list.sort(left, string.compare)
    == list.sort([own, recent, revived, "reviewer", "albedo-x"], string.compare)
  assert agent_file.sweep(directory, own, now) == []
  // The manifest still lists the directory, and a turn writes its
  // definition again when it is gone.
  assert install("stale", now) == stale
  assert albedo_file.is_file(directory <> "/" <> stale <> "/agent.md")
  scratch.cleanup(home)
}

// `omp` shows its model the python tool as an MCP server's, so it is told no
// more of the call than an agent albedo does not know.
pub fn omp_is_told_how_it_calls_python_as_any_agent_is_test() -> Nil {
  assert agent_file.tool_note(profiles.OhMyPi)
    == agent_file.tool_note(profiles.GenericAgent)
  assert agent_file.tool_note(profiles.OhMyPi)
    != agent_file.tool_note(profiles.Antigravity)
}

// `omp` reads the file as its whole system prompt, so it holds the text and
// nothing else.
pub fn an_omp_prompt_file_is_the_text_test() -> Nil {
  let made = agent_file.system_prompt("Be albedo.")
  assert made.content == "Be albedo.\n"
  assert string.starts_with(made.name, "albedo-")
  assert agent_file.system_prompt("Be albedo.") == made
  assert agent_file.system_prompt("Be someone else.").name != made.name
}

pub fn generated_files_are_kept_once_and_swept_after_a_week_test() -> Nil {
  let home = scratch.directory("albedo-agent-file-")
  let directory = home <> "/acp/omp"
  let day = 86_400
  let now = 100 * day
  let keep = fn(text, at) {
    let made = agent_file.system_prompt(text)
    let assert Ok(file) = agent_file.keep(directory, made, ".md", at)
    assert file == directory <> "/" <> made.name <> ".md"
    assert albedo_file.read(file) == Ok(bit_array.from_string(made.content))
    made.name
  }
  let stale = keep("stale", now - 8 * day)
  let own = keep("own", now - 8 * day)
  let recent = keep("recent", now - 6 * day)
  let revived = keep("revived", now - 30 * day)
  assert keep("revived", now - day) == revived
  // A file of another kind, and one albedo did not write, are not swept
  // however old they are.
  list.each(["albedo-notes.txt", "reviewer.md"], fn(name) {
    let file = directory <> "/" <> name
    let assert Ok(Nil) = albedo_file.write(file, <<"x":utf8>>)
    let assert Ok(Nil) = revision.set_modified(file, now - 30 * day)
  })
  assert agent_file.sweep_files(directory, ".md", own, now) == [stale <> ".md"]
  let assert Ok(left) = info.list(directory)
  assert list.sort(left, string.compare)
    == list.sort(
      [
        own <> ".md",
        recent <> ".md",
        revived <> ".md",
        "albedo-notes.txt",
        "reviewer.md",
      ],
      string.compare,
    )
  assert agent_file.sweep_files(directory, ".md", own, now) == []
  scratch.cleanup(home)
}
