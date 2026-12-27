//// The model-facing tool that runs a cell in the session's kernel. Core
//// recognizes calls to it for binding rewrites, progress, repetition, and the
//// composed instructions. `kernel/python_tool` declares the tool under this
//// name, and every session composes it.

/// The cell tool's name in tool calls and definitions.
pub const name = "python"
