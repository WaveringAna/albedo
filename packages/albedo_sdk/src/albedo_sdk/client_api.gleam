//// Declarative client operations contributed by an extension. These values
//// describe resource requests; they never invoke a model command.

import albedo_wire/common
import albedo_wire_operations as ops
import gleam/bool
import gleam/dict
import gleam/dynamic/decode
import gleam/http
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Delivery {
  Read
  Mutation
}

pub type Operation {
  Operation(
    id: String,
    method: http.Method,
    path_template: String,
    path: List(#(String, common.Binding)),
    query: List(#(String, common.Binding)),
    headers: List(#(String, common.Binding)),
    body: List(#(String, common.Binding)),
    result_schema: json.Json,
    success_status: Option(Int),
  )
}

pub type Command {
  Command(
    slash_name: String,
    delivery: Delivery,
    arguments: List(common.FormField),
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
    fields: List(common.FormField),
    operation: Operation,
  )
}

fn action(value: Action) -> Result(common.PageAction, String) {
  use operation <- result.map(
    validated_operation(value.fields, value.operation)
    |> result.map_error(fn(error) { "action " <> value.id <> ": " <> error }),
  )
  common.PageAction(
    id: value.id,
    label: value.label,
    keyboard_hint: Some(value.keyboard_hint),
    confirmation: value.confirmation,
    fields: value.fields,
    operation:,
  )
}

/// Bind each named form input to its matching request-body property.
pub fn form_body(names: List(String)) -> List(#(String, common.Binding)) {
  list.map(names, fn(name) { #("/" <> name, common.BindingForm("/" <> name)) })
}

/// Convert a declaration to its catalog representation. A method or status
/// outside the contract is an installation error.
pub fn wire_operation(
  operation: Operation,
) -> Result(common.ActionOperation, String) {
  use method <- result.try(
    common.action_operation_method_from_string(http.method_to_string(
      operation.method,
    ))
    |> result.replace_error("unsupported action method"),
  )
  use success_status <- result.try(case operation.success_status {
    None -> Ok(None)
    Some(code) ->
      common.action_operation_success_status_from_int(code)
      |> result.map(Some)
      |> result.replace_error("unsupported action success status")
  })
  Ok(common.ActionOperation(
    operation_id: operation.id,
    method:,
    path_template: operation.path_template,
    path: dict.from_list(operation.path),
    query: dict.from_list(operation.query),
    headers: dict.from_list(operation.headers),
    body: dict.from_list(operation.body),
    success_status:,
    result_schema: operation.result_schema,
  ))
}

/// Publish only validated actions. Rows retain their encoded resource data.
pub fn page(
  title title: String,
  summary summary: String,
  empty_state empty_state: String,
  glance glance: Option(common.Glance),
  actions actions: Actions,
  rows rows: List(common.PageRow),
) -> common.PageDescriptor {
  common.PageDescriptor(
    title:,
    summary:,
    empty_state:,
    glance: option.map(glance, fn(g) {
      common.Glance(..g, rows: list.take(g.rows, 12))
    }),
    actions: actions.values,
    rows:,
  )
}

/// Standard field defaults; callers can update labels, bindings, or choices.
pub fn text_field(name: String, required: Bool) -> common.FormField {
  common.FormField(
    name:,
    label: name,
    type_: common.FormFieldTypeText,
    required:,
    default: json.null(),
    default_binding: None,
    choices: [],
    minimum: None,
    maximum: None,
    description: "",
  )
}

/// Prefill a form from the selected resource row.
pub fn row_default(pointer: String) -> common.FormFieldDefaultBinding {
  common.FormFieldDefaultBinding(
    common.FormFieldDefaultBindingSourceRow,
    pointer,
  )
}

/// Build an integer field with its name as its label and no preset value.
/// `required` controls whether the client requires input.
pub fn integer_field(name: String, required: Bool) -> common.FormField {
  common.FormField(
    ..text_field(name, required),
    type_: common.FormFieldTypeInteger,
  )
}

/// Build a choice field whose string choices are both labels and values.
/// There is no preset value. Validation rejects an empty choice list.
pub fn choice_field(
  name: String,
  required: Bool,
  choices: List(String),
) -> common.FormField {
  common.FormField(
    ..text_field(name, required),
    type_: common.FormFieldTypeChoice,
    choices: list.map(choices, fn(value) {
      common.FormFieldChoicesItem(json.string(value), value)
    }),
  )
}

/// Start a client declaration from its documented method, path and success
/// response. An operation with no concrete success code has no status constraint.
pub fn operation(op: ops.Operation) -> Operation {
  let success_status =
    list.find_map(op.responses, fn(response) {
      case response.status {
        "2" <> _ -> int.parse(response.status)
        _ -> Error(Nil)
      }
    })
    |> option.from_result
  unbound(
    op.id,
    http.parse_method(op.method) |> result.unwrap(http.Other(op.method)),
    op.path,
    success_status,
  )
}

/// An operation with no bindings or result constraints.
pub fn operation_defaults(
  id: String,
  method: http.Method,
  path_template: String,
  success_status: Int,
) -> Operation {
  unbound(id, method, path_template, Some(success_status))
}

fn unbound(
  id: String,
  method: http.Method,
  path_template: String,
  success_status: Option(Int),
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
    success_status,
  )
}

/// Only validated actions can be published in a resource page.
pub opaque type Actions {
  Actions(values: List(common.PageAction))
}

/// Validate unique, nonempty action IDs and each action's fields and bindings.
/// Return publishable actions, or a diagnostic naming the invalid declaration.
pub fn actions(values: List(Action)) -> Result(Actions, String) {
  use _ <- result.try(unique_names(list.map(values, fn(value) { value.id })))
  list.try_map(values, action) |> result.map(Actions)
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
    validated_operation(value.arguments, value.operation)
    |> result.replace(Nil)
    |> result.map_error(fn(error) {
      "command " <> value.slash_name <> ": " <> error
    })
  })
}

fn unique_names(names: List(String)) -> Result(Nil, String) {
  use <- bool.guard(list.contains(names, ""), Error("names must not be empty"))
  use <- bool.guard(
    list.length(list.unique(names)) != list.length(names),
    Error("names must not repeat"),
  )
  Ok(Nil)
}

fn validated_operation(
  fields: List(common.FormField),
  operation: Operation,
) -> Result(common.ActionOperation, String) {
  use descriptor <- result.try(wire_operation(operation))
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
  |> result.replace(descriptor)
}

fn validate_field(field: common.FormField) -> Result(Nil, String) {
  use <- bool.guard(
    field.type_ == common.FormFieldTypeChoice && field.choices == [],
    Error("a choice field needs choices"),
  )
  use <- bool.guard(
    field.type_ != common.FormFieldTypeChoice && field.choices != [],
    Error("only choice fields have choices"),
  )
  use _ <- result.try(case field.default_binding {
    None -> Ok(Nil)
    Some(binding) -> pointer_segments(binding.pointer) |> result.replace(Nil)
  })
  // Null means no preset value, including on required fields.
  let default = json.to_string(field.default)
  case default {
    "null" -> Ok(Nil)
    _ -> {
      let valid = case field.type_ {
        common.FormFieldTypeText | common.FormFieldTypeSecret ->
          json.parse(default, decode.string)
          |> result.is_ok
        common.FormFieldTypeBoolean ->
          json.parse(default, decode.bool) |> result.is_ok
        common.FormFieldTypeInteger ->
          json.parse(default, decode.int) |> result.is_ok
        common.FormFieldTypeHidden -> True
        common.FormFieldTypeChoice ->
          list.any(field.choices, fn(choice) {
            json.parse(json.to_string(choice.value), decode.dynamic)
            == json.parse(default, decode.dynamic)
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
  binding: common.Binding,
  fields: List(String),
) -> Result(Nil, String) {
  case binding {
    common.BindingLiteral(_) -> Ok(Nil)
    common.BindingRow(pointer) | common.BindingSession(pointer) ->
      pointer_segments(pointer) |> result.map(fn(_) { Nil })
    common.BindingForm(pointer) -> {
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
