//// Emit the capability table of robot-docs/extensions.md from
//// `capability.fields`.

import albedo_sdk/capability.{type Capability}
import gleam/io
import gleam/list
import gleam/string

pub fn main() -> Nil {
  // Prettier would pad every row to the longest one.
  io.println("<!-- prettier-ignore -->")
  io.println("| Capability | Context fields |")
  io.println("| --- | --- |")
  capability.fields
  |> list.map(fn(entry) { entry.2 })
  |> list.unique
  |> list.sort(fn(a, b) { string.compare(constructor(a), constructor(b)) })
  |> list.each(fn(wanted) { io.println(row(wanted)) })
}

fn row(wanted: Capability) -> String {
  let fields =
    capability.fields
    |> list.filter(fn(entry) { entry.2 == wanted })
    |> list.map(fn(entry) { field(entry.0, entry.1, wanted) })
    |> string.join(", ")
  "| `" <> constructor(wanted) <> "` | " <> fields <> " |"
}

/// The field, with any other capability it also needs.
fn field(context: String, name: String, wanted: Capability) -> String {
  let others =
    capability.fields
    |> list.filter(fn(entry) {
      entry.0 == context && entry.1 == name && entry.2 != wanted
    })
    |> list.map(fn(entry) { " with `" <> constructor(entry.2) <> "`" })
    |> string.concat
  "`" <> context <> "." <> name <> "`" <> others
}

fn constructor(capability: Capability) -> String {
  string.inspect(capability)
}
