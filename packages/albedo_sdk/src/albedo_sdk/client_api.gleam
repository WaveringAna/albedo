//// Declarative client operations contributed by an extension. These values
//// describe resource requests; they never invoke a model command.

import gleam/bool
import gleam/dynamic/decode
import gleam/http
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Binding {
  Literal(json.Json)
  Session(pointer: String)
  Row(pointer: String)
  Form(pointer: String)
}

pub type Delivery {
  Read
  Mutation
}

pub type FieldKind {
  Text
  Secret
  Boolean
  Choice
  Integer
  Hidden
}

pub type Field {
  Field(
    name: String,
    label: String,
    kind: FieldKind,
    required: Bool,
    default: json.Json,
    choices: List(#(json.Json, String)),
    description: String,
    default_binding: Option(Binding),
  )
}

pub type Operation {
  Operation(
    id: String,
    method: http.Method,
    path_template: String,
    path: List(#(String, Binding)),
    query: List(#(String, Binding)),
    headers: List(#(String, Binding)),
    body: List(#(String, Binding)),
    result_schema: json.Json,
    success_status: Option(Int),
  )
}

pub type Command {
  Command(
    slash_name: String,
    delivery: Delivery,
    arguments: List(Field),
    operation: Operation,
  )
}

/// A human action offered by a resource page.
pub type Action {
  Action(
    id: String,
    label: String,
    // The key chord the TUI binds to the action, spelled as it names keys
    // ("ctrl+o"); empty leaves it to the actions menu. Never a bare letter:
    // every list screen's search box takes those.
    keyboard_hint: String,
    confirmation: Option(String),
    fields: List(Field),
    operation: Operation,
  )
}

fn action(value: Action) -> json.Json {
  json.object([
    #("id", json.string(value.id)),
    #("label", json.string(value.label)),
    #("keyboard_hint", json.string(value.keyboard_hint)),
    #("confirmation", json.nullable(value.confirmation, json.string)),
    #("fields", json.array(value.fields, field)),
    #("operation", operation(value.operation)),
  ])
}

/// Bind each named form input to its matching request-body property.
pub fn form_body(names: List(String)) -> List(#(String, Binding)) {
  list.map(names, fn(name) { #("/" <> name, Form("/" <> name)) })
}

/// Encode a literal or a session, row, or form JSON-pointer binding for clients.
fn binding(binding: Binding) -> json.Json {
  case binding {
    Literal(value) ->
      json.object([#("source", json.string("literal")), #("value", value)])
    Session(pointer) ->
      json.object([
        #("source", json.string("session")),
        #("pointer", json.string(pointer)),
      ])
    Row(pointer) ->
      json.object([
        #("source", json.string("row")),
        #("pointer", json.string(pointer)),
      ])
    Form(pointer) ->
      json.object([
        #("source", json.string("form")),
        #("pointer", json.string(pointer)),
      ])
  }
}

/// Encode the request method, path, bindings, and result constraints.
/// This describes an HTTP operation without executing it.
pub fn operation(operation: Operation) -> json.Json {
  let bindings = fn(items: List(#(String, Binding))) {
    json.object(list.map(items, fn(item) { #(item.0, binding(item.1)) }))
  }
  json.object([
    #("operation_id", json.string(operation.id)),
    #("method", json.string(http.method_to_string(operation.method))),
    #("path_template", json.string(operation.path_template)),
    #("path", bindings(operation.path)),
    #("query", bindings(operation.query)),
    #("headers", bindings(operation.headers)),
    #("body", bindings(operation.body)),
    #("result_schema", operation.result_schema),
    ..case operation.success_status {
      None -> []
      Some(status) -> [#("success_status", json.int(status))]
    }
  ])
}

/// Encode a form field, including its optional displayed default binding.
pub fn field(field: Field) -> json.Json {
  json.object([
    #("name", json.string(field.name)),
    #("label", json.string(field.label)),
    #("type", json.string(kind_name(field.kind))),
    #("required", json.bool(field.required)),
    #("default", field.default),
    #(
      "choices",
      json.array(field.choices, fn(choice) {
        json.object([#("value", choice.0), #("label", json.string(choice.1))])
      }),
    ),
    #("minimum", json.null()),
    #("maximum", json.null()),
    #("description", json.string(field.description)),
    ..case field.default_binding {
      None -> []
      Some(value) -> [#("default_binding", binding(value))]
    }
  ])
}

/// A resource page keeps extension-specific resource bodies explicit.
pub type PageRow {
  PageRow(
    id: String,
    text: String,
    badge: Option(String),
    tone: String,
    detail: Option(String),
    resource: json.Json,
  )
}

pub type Glance {
  Glance(
    extension: String,
    title: String,
    url: String,
    rows: List(PageRow),
    data: Option(json.Json),
  )
}

pub type Page {
  Page(
    title: String,
    summary: String,
    empty_state: String,
    glance: Option(Glance),
    actions: Actions,
    rows: List(PageRow),
  )
}

fn page_row(row: PageRow) -> json.Json {
  json.object([
    #("id", json.string(row.id)),
    #("text", json.string(row.text)),
    #("badge", json.nullable(row.badge, json.string)),
    #("tone", json.string(row.tone)),
    #("detail", json.nullable(row.detail, json.string)),
    #("resource", row.resource),
  ])
}

/// Encode a glance summary, bounding rows to OpenAPI's 12-item ceiling.
fn glance(value: Glance) -> json.Json {
  json.object([
    #("extension", json.string(value.extension)),
    #("title", json.string(value.title)),
    #("rows", json.array(list.take(value.rows, 12), page_row)),
    #("url", json.string(value.url)),
    ..case value.data {
      None -> []
      Some(data) -> [#("data", data)]
    }
  ])
}

/// Encode a whole collection: `value` and the resource of each of its rows.
pub fn collection(value: Page) -> json.Json {
  json.object([
    #(
      "items",
      json.preprocessed_array(list.map(value.rows, fn(row) { row.resource })),
    ),
    #("next", json.null()),
    #("page", page(value)),
  ])
}

/// Encode a resource page with validated actions and extension-owned row data.
pub fn page(value: Page) -> json.Json {
  json.object([
    #("title", json.string(value.title)),
    #("summary", json.string(value.summary)),
    #("empty_state", json.string(value.empty_state)),
    #("glance", json.nullable(value.glance, glance)),
    #("actions", json.array(value.actions.values, action)),
    #("rows", json.array(value.rows, page_row)),
  ])
}

/// Standard field defaults; callers can update labels, bindings, or choices.
pub fn text_field(name: String, required: Bool) -> Field {
  Field(name, name, Text, required, json.null(), [], "", None)
}

/// Build an integer field with its name as its label and no preset value.
/// `required` controls whether the client requires input.
pub fn integer_field(name: String, required: Bool) -> Field {
  Field(..text_field(name, required), kind: Integer)
}

/// Build a choice field whose string choices are both labels and values.
/// There is no preset value. Validation rejects an empty choice list.
pub fn choice_field(
  name: String,
  required: Bool,
  choices: List(String),
) -> Field {
  Field(
    ..text_field(name, required),
    kind: Choice,
    choices: list.map(choices, fn(value) { #(json.string(value), value) }),
  )
}

/// An operation with no bindings or result constraints.
pub fn operation_defaults(
  id: String,
  method: http.Method,
  path_template: String,
  success_status: Int,
) -> Operation {
  Operation(
    id,
    method,
    path_template,
    [],
    [],
    [],
    [],
    json.object([]),
    Some(success_status),
  )
}

/// Only validated actions can be published in a resource page.
pub opaque type Actions {
  Actions(values: List(Action))
}

/// Validate unique, nonempty action IDs and each action's fields and bindings.
/// Return publishable actions, or a diagnostic naming the invalid declaration.
pub fn actions(values: List(Action)) -> Result(Actions, String) {
  use _ <- result.try(unique_names(list.map(values, fn(value) { value.id })))
  use _ <- result.try(
    list.try_each(values, fn(value) {
      validate(value.fields, value.operation)
      |> result.map_error(fn(error) { "action " <> value.id <> ": " <> error })
    }),
  )
  Ok(Actions(values))
}

/// Installation rejects malformed declarations before running the initializer.
pub fn validate_commands(commands: List(Command)) -> Result(Nil, String) {
  // Read and mutation declarations may share a slash command.
  let keys =
    list.map(commands, fn(value) { #(value.slash_name, value.delivery) })
  use <- bool.guard(
    list.length(list.unique(keys)) != list.length(keys),
    Error("a command repeats the same delivery"),
  )
  list.try_each(commands, fn(value) {
    use <- bool.guard(
      value.slash_name == "",
      Error("a command name must not be empty"),
    )
    validate(value.arguments, value.operation)
    |> result.map_error(fn(error) {
      "command " <> value.slash_name <> ": " <> error
    })
  })
}

fn kind_name(kind: FieldKind) -> String {
  case kind {
    Text -> "text"
    Secret -> "secret"
    Boolean -> "boolean"
    Choice -> "choice"
    Integer -> "integer"
    Hidden -> "hidden"
  }
}

fn unique_names(names: List(String)) -> Result(Nil, String) {
  use <- bool.guard(list.contains(names, ""), Error("names must not be empty"))
  use <- bool.guard(
    list.length(list.unique(names)) != list.length(names),
    Error("names must not repeat"),
  )
  Ok(Nil)
}

fn validate(fields: List(Field), operation: Operation) -> Result(Nil, String) {
  let names = list.map(fields, fn(field) { field.name })
  use _ <- result.try(unique_names(names))
  use _ <- result.try(
    list.try_each(fields, fn(field) {
      validate_field(field)
      |> result.map_error(fn(error) { "field " <> field.name <> ": " <> error })
    }),
  )
  use _ <- result.try(
    list.try_each(operation.body, fn(entry) {
      pointer_segments(entry.0) |> result.map(fn(_) { Nil })
    }),
  )
  use remaining_path <- result.try(
    list.try_fold(operation.path, operation.path_template, fn(template, entry) {
      let placeholder = "{" <> entry.0 <> "}"
      case string.contains(template, placeholder) {
        True -> Ok(string.replace(template, placeholder, ""))
        False -> Error("path binding has no placeholder: " <> entry.0)
      }
    }),
  )
  use <- bool.guard(
    string.contains(remaining_path, "{") || string.contains(remaining_path, "}"),
    Error("path template has an unbound placeholder"),
  )
  list.try_each(
    [operation.path, operation.query, operation.headers, operation.body],
    fn(bindings) {
      use _ <- result.try(
        unique_names(list.map(bindings, fn(entry) { entry.0 })),
      )
      list.try_each(bindings, fn(entry) { validate_binding(entry.1, names) })
    },
  )
}

fn validate_field(field: Field) -> Result(Nil, String) {
  use <- bool.guard(
    field.kind == Choice && field.choices == [],
    Error("a choice field needs choices"),
  )
  use <- bool.guard(
    field.kind != Choice && field.choices != [],
    Error("only choice fields have choices"),
  )
  use _ <- result.try(case field.default_binding {
    None -> Ok(Nil)
    Some(Row(pointer)) | Some(Session(pointer)) ->
      pointer_segments(pointer) |> result.map(fn(_) { Nil })
    Some(_) -> Error("a displayed default must bind to a row or session")
  })
  // Null means no preset value, including on required fields.
  case json.to_string(field.default) {
    "null" -> Ok(Nil)
    _ -> {
      let valid = case field.kind {
        Text | Secret ->
          json.parse(json.to_string(field.default), decode.string)
          |> result.is_ok
        Boolean ->
          json.parse(json.to_string(field.default), decode.bool) |> result.is_ok
        Integer ->
          json.parse(json.to_string(field.default), decode.int) |> result.is_ok
        Hidden -> True
        Choice ->
          list.any(field.choices, fn(choice) {
            json.parse(json.to_string(choice.0), decode.dynamic)
            == json.parse(json.to_string(field.default), decode.dynamic)
          })
      }
      case valid {
        True -> Ok(Nil)
        False -> Error("default does not match its field type or choices")
      }
    }
  }
}

fn validate_binding(
  binding: Binding,
  fields: List(String),
) -> Result(Nil, String) {
  case binding {
    Literal(_) -> Ok(Nil)
    Row(pointer) | Session(pointer) ->
      pointer_segments(pointer) |> result.map(fn(_) { Nil })
    Form(pointer) -> {
      use segments <- result.try(pointer_segments(pointer))
      case segments {
        [] -> Ok(Nil)
        [name, ..] ->
          case list.contains(fields, name) {
            True -> Ok(Nil)
            False -> Error("form binding refers to undeclared field " <> name)
          }
      }
    }
  }
}

fn pointer_segments(pointer: String) -> Result(List(String), String) {
  case pointer {
    "" -> Ok([])
    "/" <> rest -> {
      list.try_map(string.split(rest, "/"), fn(segment) {
        let unescaped =
          segment |> string.replace("~1", "/") |> string.replace("~0", "~")
        let remaining =
          segment |> string.replace("~1", "") |> string.replace("~0", "")
        case string.contains(remaining, "~") {
          True -> Error("invalid JSON pointer escape")
          False -> Ok(unescaped)
        }
      })
    }
    _ -> Error("a JSON pointer must be empty or start with /")
  }
}
