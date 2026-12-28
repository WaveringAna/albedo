# Customization details

## Write a skill file

The catalog exposes selected skills' names and descriptions. The body loads when
read or activated, so make the description identify concrete tasks.

```markdown
---
name: release-notes
description: Draft release notes from merged pull requests and tags. Use for changelogs or summaries of shipped changes.
---

# Release notes

Read the selected release's merged changes and tags before drafting.
```

- `name` has 1 to 64 ASCII lowercase letters, digits, and single separating
  hyphens, matching the directory. Write it explicitly. Albedo accepts a missing
  name by using the directory name.
- `description` is required and has at most 1024 characters.
- `license`, `compatibility`, and `metadata` are optional. `allowed-tools`
  grants neither tools nor permissions.

Put decisions, inputs, constraints, and completion criteria first. State
required tools or accounts early. Keep occasional detail in linked supporting
files. Put longer guidance in `references/`, helpers in `scripts/`, and
templates in `assets/`. Add only resources the workflow needs and say when to
use them. Loading a skill runs no scripts or imports and fetches no links.
Execute helpers only within the authorized task.

Invalid names, missing descriptions, or directory-name mismatches produce
catalog diagnostics. Valid files can also be disabled, shadowed, or unavailable.
Selected skills have slash commands. Reserved names use `/skill:<name>`.

## Override the system prompt

`SYSTEM.md` and `APPEND_SYSTEM.md` are case-insensitive special names, excluded
from ordinary instruction loading. Discovery order is:

1. Project root.
2. Project `.agents/`.
3. Project `.albedo/`.
4. User `.agents/`.
5. User `.albedo/`.

`APPEND_SYSTEM.md` uses every match in that order, after the base prompt and
extension context, ahead of ordinary instruction files.

`SYSTEM.md` uses only the highest-priority match and replaces the base prompt.
Extension context and instruction files still follow it. Prefer appending unless
the user wants to replace built-in guidance.

After a reload, a changed `SYSTEM.md` replaces the base prompt from the next
turn. For other changes, reload can retain the cached prompt and communicate
changed text as a note. The revised prompt then takes over after compaction or
in a new session. Tool-set changes can invalidate the cache instead. A retained
cache does not imply a failed reload.

## Personas

A persona is a named library entry that loads into a reusable prompt value. Its
instructions can describe behavior or identity. It is not a tool-permission
boundary, separate memory store, or replacement for project conventions. Choose
a skill instead for a procedure that should load only for a matching task.

`await personas.load("reviewer")` returns a `PromptSet` that you can pass
directly to `agents.self.spawn(..., prompts=value)` or
`agents.start(..., prompts=value)`. `prompts.compose` adds ordered instruction
text. Agent creation does not look up a persona ID or infer model and effort
defaults from the value. Assistant display attribution uses a separate
`assistant_name` argument. A source label is not an identity instruction.

For example, save `.albedo/personas/reviewer.md`:

```markdown
---
name: Careful Reviewer
description: Reviews changes for concrete defects and missing failure handling.
includes:
  - ../persona-blocks/coding.md
compaction:
  mode: augment
  instructions: |
    Keep verified findings, reproduction steps, and unverified concerns distinct.
---
Read the surrounding implementation before judging a change. Report actionable
findings with evidence; distinguish a demonstrated bug from a concern.
```

When using this include, create `.albedo/persona-blocks/coding.md` as plain
Markdown. Omit `includes` when no shared block is needed. Blocks do not contain
nested persona frontmatter. Optional `model` uses a canonical `provider/model`
selection. Optional `effort` must use advertised choices, including `inherit` or
`default` where applicable, rather than a guessed model capability.

Optional `compaction` guidance applies only to history summaries and summary
merges, not ordinary turns, notes rewriting, or abandoned-branch summaries.
Prefer `augment` to keep the built-in summary instructions. Use `replace_system`
only for a complete summarizer system prompt. The strategy task remains
separate, and summarization uses a standalone request rather than the main
prompt cache.

Instructions must be nonblank and at most 32768 UTF-8 bytes. Omit `compaction`
or set it to null for built-in behavior. Loading captures this policy with the
resolved main instructions, and the session pins that value.

Import explicitly, or have the user run `/reload personas`. A project entry
shadows the global entry with the same filename. Invalid changes keep the last
good catalog revision. If a file changed after a UI edit, inspect the conflict
and deliberately import or edit the version to keep. Do not force an unseen
replacement.

UI edits save to the database, not back to the source file. Existing sessions
keep their selected revision until an explicit switch or refresh. A switch
affects future turns, not the conversation's past.
