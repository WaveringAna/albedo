//// A table created by an extension is read and written only by that
//// extension (robot-docs/extensions.md: an extension owns its tables).
//// Tables of the daemon's core are shared and not checked by that part.
////
//// SQL in an extension may also name only the tables the extension declares
//// in a `pub const tables` list, plus SQLite's own schema tables and
//// table-valued functions. It names no core table: an extension reads and
//// changes those through typed core and SDK operations.
////
//// A shared library's SQL and `tables` count as the extension directory's
//// that owns its tables (`layout.library_tables`), and a library that owns
//// none names no table.
////
//// SQL in an SDK module names no core table either, the tables a source
//// outside the SDK and every extension creates. Core keeps their schema and
//// runs every statement on them, and the SDK calls the operations it
//// injects (`sdk/core_tables`; robot-docs/extensions.md, "Core table
//// operations"). The SDK's own tables, such as `session_extensions`, stay
//// open to it.

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import albedo_lint/sql
import glance
import gleam/bool
import gleam/dict
import gleam/list
import gleam/option
import gleam/result
import gleam/set
import gleam/string
import glinter/rule

/// Table-valued functions SQL may read without declaring them.
const functions = ["json_each", "json_tree"]

/// A table an extension module's SQL names, where, and whether the SQL
/// writes it.
pub type Reference {
  Reference(table: String, location: glance.Span, usage: sql.Use)
}

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_table_ownership",
    default_severity: rule.Warning,
    run: fn(module, source) {
      // Identical files share one source, so check it as each of them.
      index.paths_of(index, source)
      |> list.filter(layout.is_source)
      |> list.flat_map(fn(path) {
        let checked =
          rule.new(name: "albedo_table_ownership")
          |> rule.with_simple_expression_visitor(visitor: fn(expression, span) {
            on_expression(index, path, expression, span)
          })
        list.flatten([
          rule.visit_module(module:, schema: checked, source:).0,
          list.flat_map(module.constants, fn(constant) {
            check_constant(index, path, constant.definition.value)
          }),
          reference_errors(index, path, references(module)),
          owned(index, path, module),
        ])
      })
      |> list.unique
    },
  )
}

/// Runtime SQL is checked by the same visitor and tokenizer as ownership.
pub fn runtime_sql_rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name: "albedo_runtime_marmot",
    default_severity: rule.Error,
    run: fn(module, source) {
      let runtime_paths =
        index.paths_of(index, source)
        |> list.filter(fn(path) {
          layout.is_source(path)
          && !string.contains(path, "/generated/")
          && layout.module_of(path) != Ok("albedo_sqlite")
          && layout.module_of(path) != Ok("albedo_sqlite/schema")
        })
      case runtime_paths {
        [] -> []
        _ -> {
          let all_codec =
            list.all(runtime_paths, fn(path) {
              layout.module_of(path) == Ok("albedo/records/transfer/codec")
            })
          list.append(
            embedded(module, sql.is_statement),
            raw_execution(module, all_codec),
          )
        }
      }
    },
  )
}

fn raw_execution(
  module: glance.Module,
  is_codec: Bool,
) -> List(rule.RuleError) {
  let #(qualified, unqualified) = collect_raw_imports(module.imports, is_codec)
  expressions.in_module(module)
  |> list.filter_map(fn(expression) {
    raw_expression_location(expression, qualified, unqualified)
    |> result.map(fn(location) {
      rule.error(
        message: "Call an owner-local Marmot operation instead of raw SQLite execution.",
        details: "Raw execution belongs to generated bindings and the shared SQLite implementation.",
        location:,
      )
    })
  })
  |> list.unique
}

fn collect_raw_imports(
  imports: List(glance.Definition(glance.Import)),
  is_codec: Bool,
) -> #(dict.Dict(String, List(String)), List(String)) {
  list.fold(imports, #(dict.new(), []), fn(names, imported) {
    let item = imported.definition
    case raw_operations(item.module, is_codec) {
      [] -> names
      operations -> {
        let alias = import_alias(item)
        let direct = matching_unqualified(item.unqualified_values, operations)
        #(dict.insert(names.0, alias, operations), list.append(names.1, direct))
      }
    }
  })
}

fn raw_operations(module_name: String, is_codec: Bool) -> List(String) {
  case module_name {
    "albedo_sqlite" -> [
      "exec",
      "exec_native",
      "rows",
      "rows_native",
      "run",
      "run_native",
    ]
    "albedo_sqlite/schema" -> ["add_columns"]
    "albedo_sqlite/statement" if !is_codec -> ["prepare"]
    "sqlight" -> ["exec", "query"]
    _ -> []
  }
}

fn import_alias(item: glance.Import) -> String {
  case item.alias {
    option.Some(glance.Named(alias)) -> alias
    option.Some(glance.Discarded(_)) -> ""
    option.None ->
      string.split(item.module, "/")
      |> list.last
      |> result.unwrap(item.module)
  }
}

fn raw_expression_location(
  expression: glance.Expression,
  qualified: dict.Dict(String, List(String)),
  unqualified: List(String),
) -> Result(glance.Span, Nil) {
  case expression {
    glance.FieldAccess(location, glance.Variable(_, mod), fn_name) ->
      case list.contains(result.unwrap(dict.get(qualified, mod), []), fn_name) {
        True -> Ok(location)
        False -> Error(Nil)
      }
    glance.Variable(location, fn_name) ->
      case list.contains(unqualified, fn_name) {
        True -> Ok(location)
        False -> Error(Nil)
      }
    _ -> Error(Nil)
  }
}

fn on_expression(
  index: Index,
  path: String,
  expression: glance.Expression,
  span: glance.Span,
) -> List(rule.RuleError) {
  case expression {
    glance.String(_, text) -> {
      foreign_tables(index, path, sql.fragment_tables(unescape(text)), span)
    }
    _ -> []
  }
}

fn foreign_tables(
  index: Index,
  path: String,
  named: List(String),
  span: glance.Span,
) -> List(rule.RuleError) {
  dict.to_list(index.table_owners(index))
  |> list.filter(fn(table) { layout.table_owner_of(path) != Ok(table.1) })
  |> list.filter(fn(table) { list.contains(named, table.0) })
  |> list.map(fn(table) {
    rule.error(
      message: table.0 <> " belongs to the " <> table.1 <> " extension",
      details: "Go through a function of the "
        <> table.1
        <> " extension that owns the table; the daemon only collects extension tables.",
      location: span,
    )
  })
}

/// Checks owner-local SQL sources even when there is no generated module.
pub fn sql_source_errors(index: Index) -> List(#(String, rule.RuleError)) {
  list.flat_map(index.sql_sources(index), fn(file) {
    let #(path, source) = file
    let span = glance.Span(0, 0)
    let source_header = string.trim(source)
    let fragment =
      string.starts_with(source_header, "-- albedo: fragment\n")
      || string.starts_with(
        source_header,
        "-- albedo: native errors\n-- albedo: fragment\n",
      )
    let uses = sql.fragment_uses(source)
    let references =
      uses
      |> list.filter(fn(found) {
        // The transfer codec supplies these CTEs to owner-local fragments.
        !{
          fragment
          && found.1 == sql.Read
          && list.contains(
            ["transfer_scope", "transfer_workspace", "transfer_images"],
            found.0,
          )
        }
      })
      |> list.map(fn(found) { Reference(found.0, span, found.1) })
    list.append(
      foreign_tables(index, path, sql.fragment_tables(source), span),
      reference_errors(index, path, references),
    )
    |> list.map(fn(error) { #(path, error) })
  })
}

fn reference_errors(
  index: Index,
  path: String,
  references: List(Reference),
) -> List(rule.RuleError) {
  list.append(
    declared(index, path, references),
    core_in_sdk(index, path, references),
  )
}

/// Constants hold SQL too, and a visitor only walks function bodies.
fn check_constant(
  index: Index,
  path: String,
  value: glance.Expression,
) -> List(rule.RuleError) {
  case value {
    glance.String(location, _) -> on_expression(index, path, value, location)
    glance.BinaryOperator(_, glance.Concatenate, left, right) ->
      list.append(
        check_constant(index, path, left),
        check_constant(index, path, right),
      )
    glance.List(_, elements, _) ->
      list.flat_map(elements, check_constant(index, path, _))
    _ -> []
  }
}

/// Errors for the tables an extension or shared library module names
/// without declaring them. A library's SQL names only the tables of the
/// directory that owns them, and a library that owns none names no table.
fn declared(
  index: Index,
  path: String,
  references: List(Reference),
) -> List(rule.RuleError) {
  case layout.table_owner_of(path), layout.library_of(path) {
    Error(_), Ok(library) ->
      references
      |> list.filter(fn(reference) { !exempt(reference.table) })
      |> list.map(fn(reference) {
        rule.error(
          message: reference.table
            <> " is a table the "
            <> library
            <> " library does not own",
          details: "A shared library owns tables only through the extension directory layout.library_tables names for it. Take what it needs as a parameter, or call the library that owns the table.",
          location: reference.location,
        )
      })
    Error(_), Error(_) -> []
    Ok(extension), _ ->
      references
      |> list.filter(fn(reference) {
        !list.contains(index.declared_by(index, extension), reference.table)
        && !exempt(reference.table)
        && !drops_retired_table(extension, reference)
      })
      |> list.map(fn(reference) {
        rule.error(
          message: reference.table
            <> " is not a table the "
            <> extension
            <> " extension declares",
          details: "Add it to the extension's `pub const tables` if the extension creates it. Reach a core table through a typed core or SDK operation that takes the extension's handle, and another extension's table through the shared library that owns it.",
          location: reference.location,
        )
      })
  }
}

/// Errors for the core tables an SDK module's SQL names.
fn core_in_sdk(
  index: Index,
  path: String,
  references: List(Reference),
) -> List(rule.RuleError) {
  case layout.is_sdk(path) {
    False -> []
    True -> {
      let core = index.core_tables_of(index)
      references
      |> list.filter(fn(reference) { set.contains(core, reference.table) })
      |> list.map(fn(reference) {
        rule.error(
          message: reference.table <> " is a core table",
          details: "Core keeps the schema of its tables and runs every statement on them. Add an operation to the area's record in sdk/core_tables, implement it next to the table's schema, and call it through storage.core (robot-docs/extensions.md, \"Core table operations\").",
          location: reference.location,
        )
      })
    }
  }
}

/// Tables an extension declares in `tables` without creating them, with
/// the reason each is allowed. Keep this list short and explained.
const adopted = [
  #(
    "links",
    "workspace_links",
    "The SDK's albedo_sdk/links owns the schema because core reads link groups for memory and work; the links extension initialises the table via links.create_in and is its only writer.",
  ),
]

/// Rolling still drops its old observation cache when opening an old home.
fn drops_retired_table(extension: String, reference: Reference) -> Bool {
  extension == "rolling"
  && reference.table == "rolling_compaction_observation"
  && reference.usage == sql.Drop
}

/// Errors for each table a `pub const tables` list in `path` names that no
/// module of the extension creates. `tables` lists only the extension's own
/// tables, so it never makes a core table writable.
fn owned(
  index: Index,
  path: String,
  module: glance.Module,
) -> List(rule.RuleError) {
  case layout.table_owner_of(path) {
    Error(_) -> []
    Ok(extension) ->
      index.declared_list(module, "tables")
      |> list.filter_map(fn(declared) {
        let #(table, location) = declared
        let allowed =
          list.any(adopted, fn(entry) {
            entry.0 == extension && entry.1 == table
          })
        case dict.get(index.table_owners(index), table), allowed {
          Ok(owner), _ if owner == extension -> Error(Nil)
          _, True -> Error(Nil)
          _, False ->
            Ok(rule.error(
              message: table
                <> " is not a table the "
                <> extension
                <> " extension creates",
              details: "`tables` lists only tables a CREATE TABLE in the extension's own directory, or in the shared library whose tables it owns, makes. Read and change core tables through typed core or SDK operations.",
              location:,
            ))
        }
      })
  }
}

/// SQLite's own schema tables, pragma functions, and table-valued functions.
fn exempt(table: String) -> Bool {
  string.starts_with(table, "sqlite_")
  || string.starts_with(table, "pragma_")
  || list.contains(functions, table)
}

/// The tables named by a module's embedded SQL statements.
fn references(module: glance.Module) -> List(Reference) {
  embedded(module, fn(text) { sql.statement_uses(text) != [] })
  |> list.flat_map(fn(item) {
    sql.statement_uses(rule.error_details(item))
    |> list.map(fn(found) {
      Reference(found.0, rule.error_location(item), found.1)
    })
  })
  |> list.unique
}

fn matching_unqualified(
  values: List(glance.UnqualifiedImport),
  operations: List(String),
) -> List(String) {
  list.filter_map(values, fn(value) {
    case list.contains(operations, value.name) {
      True -> Ok(option.unwrap(value.alias, value.name))
      False -> Error(Nil)
    }
  })
}

fn embedded_error(
  expression: glance.Expression,
  span: glance.Span,
  constants: dict.Dict(String, String),
  matches: fn(String) -> Bool,
) -> List(rule.RuleError) {
  case expression {
    glance.String(_, _) | glance.BinaryOperator(_, glance.Concatenate, _, _) ->
      case chain(expression, constants) {
        Ok(text) ->
          case matches(text) {
            True -> [
              rule.error(
                message: "Move embedded SQL to its owner-local Marmot source.",
                details: text,
                location: span,
              ),
            ]
            False -> []
          }
        Error(_) -> []
      }
    _ -> []
  }
}

fn embedded(
  module: glance.Module,
  matches: fn(String) -> Bool,
) -> List(rule.RuleError) {
  let constants = string_constants(module)
  let found =
    expressions.in_module(module)
    |> list.flat_map(fn(expression) {
      embedded_error(expression, expression.location, constants, matches)
    })
  // A string inside a chain is visited again on its own: keep the chain.
  list.filter(found, fn(item) {
    !list.any(found, fn(other) {
      contains(rule.error_location(other), rule.error_location(item))
    })
  })
  |> list.unique
}

fn contains(outer: glance.Span, inner: glance.Span) -> Bool {
  outer != inner && outer.start <= inner.start && inner.end <= outer.end
}

/// The text of a string or `<>` chain, with `?` for each part that is not a
/// literal; an error when no part is a literal. A part naming one of the
/// module's string constants is that constant's text, so a table name kept
/// in a constant is still read.
fn chain(
  expression: glance.Expression,
  constants: dict.Dict(String, String),
) -> Result(String, Nil) {
  let parts = flatten(expression, constants)
  case list.any(parts, result.is_ok) {
    True ->
      Ok(
        list.map(parts, fn(part) { result.unwrap(part, " ? ") })
        |> string.concat,
      )
    False -> Error(Nil)
  }
}

fn flatten(
  expression: glance.Expression,
  constants: dict.Dict(String, String),
) -> List(Result(String, Nil)) {
  case expression {
    glance.String(_, text) -> [Ok(unescape(text))]
    glance.BinaryOperator(_, glance.Concatenate, left, right) ->
      list.append(flatten(left, constants), flatten(right, constants))
    glance.Variable(_, name) ->
      case dict.get(constants, name) {
        Ok(text) -> [Ok(text)]
        Error(Nil) -> [Error(Nil)]
      }
    _ -> [Error(Nil)]
  }
}

/// The text of each of the module's constants that is a string, or a `<>`
/// chain of strings and earlier such constants.
fn string_constants(module: glance.Module) -> dict.Dict(String, String) {
  resolve_constants(module.constants, dict.new())
}

/// Constants may name others in any order, so resolve again until a pass
/// learns nothing new.
fn resolve_constants(
  constants: List(glance.Definition(glance.Constant)),
  known: dict.Dict(String, String),
) -> dict.Dict(String, String) {
  let next =
    list.fold(constants, known, fn(known, constant) {
      let parts = flatten(constant.definition.value, known)
      case list.all(parts, result.is_ok) {
        True ->
          dict.insert(
            known,
            constant.definition.name,
            string.concat(result.values(parts)),
          )
        False -> known
      }
    })
  case dict.size(next) == dict.size(known) {
    True -> next
    False -> resolve_constants(constants, next)
  }
}

/// The text a Gleam string literal stands for: glance keeps its escapes, and
/// SQL quotes identifiers with `\"`.
fn unescape(text: String) -> String {
  use <- bool.guard(!string.contains(text, "\\"), text)
  unescaped(text, "")
}

fn unescaped(text: String, kept: String) -> String {
  case text {
    "" -> kept
    "\\\"" <> rest -> unescaped(rest, kept <> "\"")
    "\\\\" <> rest -> unescaped(rest, kept <> "\\")
    "\\n" <> rest -> unescaped(rest, kept <> "\n")
    "\\t" <> rest -> unescaped(rest, kept <> "\t")
    "\\r" <> rest -> unescaped(rest, kept <> "\r")
    "\\f" <> rest -> unescaped(rest, kept <> "\f")
    _ ->
      case string.pop_grapheme(text) {
        Ok(#(character, rest)) -> unescaped(rest, kept <> character)
        Error(_) -> kept
      }
  }
}
