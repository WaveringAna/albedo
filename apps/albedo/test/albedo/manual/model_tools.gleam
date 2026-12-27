//// Emit the model tool reference using the shipped extension registry.

import albedo/assembly/composition/extensions
import albedo/kernel/commands/base
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo_ext_agents/extension as agents
import albedo_ext_discord/extension as discord
import albedo_ext_honcho
import albedo_ext_macos_messages
import albedo_ext_mcp/extension as mcp
import albedo_ext_photon
import albedo_ext_skills/extension as skills
import albedo_model
import albedo_openai/request
import albedo_sdk/command
import albedo_sdk/extension
import albedo_sdk/skills/catalog
import albedo_sdk/store
import gleam/io
import gleam/json
import gleam/list
import gleam/string

pub fn main() -> Nil {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  io.println(
    "# Model tools

Every session has the `python` tool. Call extension bindings inside a Python cell. The remaining sections cover the
[shipped extensions](../apps/albedo/src/albedo/assembly/composition/extensions.gleam)
in alphabetical order. A session sees the contributions of its active
extensions. The tool schema uses the OpenAI Responses wire format.

The text blocks reproduce binding instructions and the callable rows of the
session command catalog, grouped here by owner. Call these commands through
`commands` when that extension is active. Inspect `commands.catalog()` for the
live list. The second instruction block under agents is sent to children.
The skills section shows the bundled skills. Workspace and user
skills can change that list. MCP servers
supply their own operation names and schemas through `mcp.tools()` and
`mcp.describe(name)`.

To regenerate this page, run these commands from the root inside `nix develop`.

```sh
(cd apps/albedo && gleam run -m albedo/manual/model_tools) > docs/model-tools.md
nix fmt
```",
  )
  section(base.contribution())
  extensions.declared().extensions
  |> list.sort(fn(a, b) { string.compare(a.name, b.name) })
  |> list.each(section)
  assert store.close(ledger) == Ok(Nil)
}

fn section(owner: extension.Extension) -> Nil {
  let declared = extension.declared(owner)
  let tools = list.flat_map(declared, fn(part) { part.tools })
  let instructions = list.map(declared, fn(part) { part.instructions })
  let extra = binding_instructions(owner.name)
  let declared_commands = list.flat_map(declared, fn(part) { part.commands })
  let prepared_commands = case owner.name {
    "skills" -> {
      let assert Ok(bundled) =
        catalog.scan_at("", "", "priv/skills", readable: Ok)
      list.map(catalog.commands(bundled), skills.skill_command(bundled, _))
    }
    _ -> []
  }
  let rows =
    list.append(declared_commands, prepared_commands)
    |> list.filter(fn(item) { item.model_callable })
    |> command.context_block
    |> string.split("\n")
    |> list.filter(string.starts_with(_, "  "))
    |> string.join("\n")
  let blocks =
    list.append(instructions, extra)
    |> list.append([rows])
    |> list.filter(fn(value) { value != "" })
  render_section(owner.name, tools, blocks)
}

fn binding_instructions(name: String) -> List(String) {
  // These plugins attach their bindings at startup or session preparation.
  case name {
    "agents" -> [agents.child_tool_instructions]
    "discord" -> [discord.instructions]
    "honcho" -> [albedo_ext_honcho.instructions]
    "macos-messages" -> [albedo_ext_macos_messages.instructions]
    "photon" -> [albedo_ext_photon.instructions]
    "editor-mcp" | "mcp" -> [mcp.instructions]
    _ -> []
  }
}

fn render_section(
  name: String,
  tools: List(extension.Tool),
  blocks: List(String),
) -> Nil {
  io.println("\n## " <> name <> "\n")
  case tools, blocks {
    [], [] -> io.println("Adds no model tool or callable command.")
    _, _ -> {
      case tools {
        [] -> Nil
        _ -> {
          let definitions = list.map(tools, fn(tool) { tool.definition })
          io.println(
            "```json\n"
            <> json.to_string(request.encode_tools(
              albedo_model.Responses,
              definitions,
            ))
            <> "\n```\n",
          )
        }
      }
      io.println(string.join(
        list.map(blocks, fn(block) { "```text\n" <> block <> "\n```" }),
        "\n\n",
      ))
    }
  }
}
