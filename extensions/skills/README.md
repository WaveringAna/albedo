# Skills (`albedo_ext_skills`)

`"skills"` ([`extension.gleam`](src/albedo_ext_skills/extension.gleam), on by
default) discovers Agent Skills and captures one immutable metadata snapshot per
session for instructions, slash commands, and Python resource reads. The package
exposes `extension()`.

- **Requires**: `["commands"]`
- **Uses**: `[]`
- **Tables**: `skill_loads`
- **Plugins**: `TransferPlugin`, `GlancePlugin`, `ServicePlugin`, `ToolPlugin`,
  `ManagedPlugin`

`skill_loads` references `sessions(id)` with `ON DELETE CASCADE`, so session
deletion removes its rows.

Core handles the per-session `skills` configuration alongside `instructions` and
`mcp`. Shared catalog types, frontmatter validation, prompt mentions, and native
scanning live under
[`sdk/skills`](../../packages/albedo_sdk/src/albedo_sdk/skills), and shared
command arguments live in `command.skill_arguments`
([`command.gleam`](../../packages/albedo_sdk/src/albedo_sdk/command.gleam)).
Core code must not import `albedo_ext_skills`.

## Discovery

[`catalog.scan_at`](../../packages/albedo_sdk/src/albedo_sdk/skills/catalog.gleam)
reads project skills through `Preparation.project_files`, bound in core to
[`project_files.readable`](../../apps/albedo/src/albedo/workspace/project_files.gleam)
(recording a diagnostic and skipping project skills if a remote mirror is
unavailable). Session preparation filters discovered skills through
`capabilities.Skills` preferences and the optional `albedo-requires` frontmatter
field. List required extension names and `plugin:<kind>` entries in one
space-separated string. All must be selected. For example,
[imagegen](../../apps/albedo/priv/skills/imagegen/SKILL.md) needs both the
imagegen binding and a provider with the imagegen plugin. A user's own
same-named skill has its own requirements. The
[management catalogue](../../apps/albedo/src/albedo/assembly/composition/capability_catalog.gleam)
applies the same requirements when reporting eligibility.

[`files.gleam`](../../packages/albedo_sdk/src/albedo_sdk/skills/files.gleam)
checks immediate subdirectories under these roots in precedence order:

1. `<workspace>/.albedo/skills`
2. `<workspace>/.agents/skills`
3. `$HOME/.albedo/skills`
4. `$HOME/.agents/skills`
5. `apps/albedo/priv/skills`

Each candidate needs a regular `SKILL.md` file whose declared `name` matches the
directory name. Symlinks resolve before reading.
[`frontmatter.gleam`](../../packages/albedo_sdk/src/albedo_sdk/skills/frontmatter.gleam)
validates YAML using `albedo_file.read_prefix` (`<= 65,536` bytes including
delimiters, CRLF accepted, duplicate `name` or `description` rejected). Names
use `1-64` lowercase ASCII letters, digits, and single separating hyphens, and
descriptions use `1-1,024` trimmed Unicode scalars.

## Activation and Python API

[`skills.py`](../../python/bindings/session/albedo_plugins/skills.py) exposes
two async helpers:

- `await skills.resources(name)` lists bundled resource names.
- `await skills.read(name, resource="SKILL.md", offset=0, limit=16384)` reads
  one bounded page (`content`, `next_offset`, `truncated`).

Failures raise `SkillsError`. Page reads cap at `65,536` bytes per call and `16`
MiB per resource through `albedo_file.read_range` after selected-skill identity,
path, and regular-file checks.

Each skill registers a slash command (`/skill:<name>` when its name collides).
User calls submit a turn, [ACP](../../robot-docs/acp.md) advertises and
refreshes skill commands and prompt mentions, and model calls return activation
data through `skill_command`.
[`service.gleam`](src/albedo_ext_skills/service.gleam) exposes recorded skill
loads and sidebar data. Recording failures do not block skill activation.

## Trust and execution

Reading or activating a skill never runs scripts, imports modules, fetches
links, or grants tools. `allowed-tools` metadata is descriptive only, and
relative paths resolve from the installed skill directory. Reading the built-in
[`imagegen` skill](../../apps/albedo/priv/skills/imagegen/SKILL.md) does not
enable [imagegen](../imagegen/README.md) or sign in to a provider.

Skills an MCP server serves are not in this catalogue. The
[MCP extension](../mcp/README.md#skills) lists and reads them by server and URI.

See also [commands](../../robot-docs/commands.md) and
[extensions](../../robot-docs/extensions.md).
