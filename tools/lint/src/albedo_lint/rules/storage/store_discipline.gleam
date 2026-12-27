//// Store discipline checks (robot-docs/contributing.md):
//// 1. Writer lock-order deadlock check: never read settings or take the
////    settings lock inside a `store`/`storage` writer callback (`query`,
////    `query_then`, `writing`).
//// 2. SQL read/write separation: never call a write or unclassified Marmot
////    SQL query inside a reader callback (`reading`, `snapshot`), and do not
////    run a pure single read Marmot SQL query on the shared writer (`query`,
////    `writing`).

import albedo_lint/expressions
import albedo_lint/index.{type Index}
import albedo_lint/layout
import albedo_lint/rules/storage/store_scope.{type Scope, Callback, Value}
import albedo_lint/sql_kind.{SqlRead, SqlUnknown, SqlWrite}
import glance
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import glinter/rule

const name = "albedo_store_discipline"

const store_modules = ["albedo_sdk/store", "albedo_sdk/storage"]

/// Settings modules and their lock-taking or settings-reading functions that
/// must never be called inside a store writer callback.
const settings_lock_functions = [
  #("albedo_sdk/settings_store", [
    "lock", "with_lock", "load", "read", "read_dynamic", "read_capabilities",
    "read_json", "read_object", "object", "commit", "commit_group", "check",
    "recover",
  ]),
  #("albedo_sdk/settings_documents", [
    "with_lock",
    "read",
    "commit_group",
  ]),
  #("albedo_sdk/settings", [
    "load", "load_section", "update", "sections", "read_extension_section",
    "rename_key",
  ]),
  #("albedo/platform/settings/settings", ["observe_group", "patch_group"]),
  #("albedo/platform/settings/capability_preferences", ["load"]),
  #("albedo/platform/settings/composition", [
    "mcp_definitions",
    "composition_revision",
  ]),
]

/// Pure standard-library modules whose data transforms do not perform writes or
/// side effects when wrapping a single SQL read inside a writer callback.
const pure_transform_modules = [
  "gleam/bit_array", "gleam/bool", "gleam/dict", "gleam/dynamic",
  "gleam/dynamic/decode", "gleam/float", "gleam/int", "gleam/json", "gleam/list",
  "gleam/option", "gleam/order", "gleam/pair", "gleam/result", "gleam/set",
  "gleam/string",
]

/// Pure row-extraction helpers in `albedo_sqlite` that never write to SQLite.
const pure_sqlite_helpers = ["first", "one", "optional"]

type Imports {
  Imports(
    /// Qualifier (alias or default last segment) -> full module path.
    qualified: Dict(String, String),
    /// Local unqualified name -> #(full module path, original function name).
    unqualified: Dict(String, #(String, String)),
  )
}

type Context {
  Context(index: Index, imports: Imports)
}

type StoreOp {
  Writer(op: String)
  WriterThen
  Reader(op: String)
}

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) {
      let is_src =
        index.paths_of(index, source)
        |> list.any(layout.is_source)
      case is_src {
        False -> []
        True -> check_module(index, module)
      }
    },
  )
}

fn check_module(index: Index, module: glance.Module) -> List(rule.RuleError) {
  let imports = collect_imports(module)
  let ctx = Context(index:, imports:)
  let empty_scope = store_scope.empty()
  let from_functions =
    list.flat_map(module.functions, fn(definition) {
      let scope =
        store_scope.bind_function_parameters(
          empty_scope,
          definition.definition.parameters,
        )
      walk_statements(definition.definition.body, scope, ctx, [])
    })
  let from_constants =
    list.flat_map(module.constants, fn(definition) {
      walk_expression(definition.definition.value, empty_scope, ctx, [])
    })
  list.append(from_functions, from_constants)
  |> list.reverse
  |> list.unique
}

fn collect_imports(module: glance.Module) -> Imports {
  list.fold(module.imports, Imports(dict.new(), dict.new()), fn(acc, def) {
    let imported = def.definition
    let qualified = case imported.alias {
      Some(glance.Named(alias)) ->
        dict.insert(acc.qualified, alias, imported.module)
      Some(glance.Discarded(_)) -> acc.qualified
      None -> {
        let default =
          string.split(imported.module, "/")
          |> list.last
          |> result.unwrap(imported.module)
        dict.insert(acc.qualified, default, imported.module)
      }
    }
    let unqualified =
      list.fold(imported.unqualified_values, acc.unqualified, fn(unq, value) {
        let local = option.unwrap(value.alias, value.name)
        dict.insert(unq, local, #(imported.module, value.name))
      })
    Imports(qualified:, unqualified:)
  })
}

fn resolve_reference(
  imports: Imports,
  scope: Scope,
  expression: glance.Expression,
) -> Result(#(String, String), Nil) {
  case expression {
    glance.FieldAccess(_, glance.Variable(_, qualifier), member) ->
      dict.get(imports.qualified, qualifier)
      |> result.map(fn(mod) { #(mod, member) })
    glance.Variable(_, local) ->
      case dict.has_key(scope.locals, local) {
        True -> Error(Nil)
        False -> dict.get(imports.unqualified, local)
      }
    _ -> Error(Nil)
  }
}

fn store_op(
  imports: Imports,
  scope: Scope,
  expression: glance.Expression,
) -> Result(StoreOp, Nil) {
  use #(mod, member) <- result.try(resolve_reference(imports, scope, expression))
  case list.contains(store_modules, mod) {
    False -> Error(Nil)
    True ->
      case member {
        "query" | "writing" -> Ok(Writer(member))
        "query_then" -> Ok(WriterThen)
        "reading" | "snapshot" -> Ok(Reader(member))
        _ -> Error(Nil)
      }
  }
}

// ---- AST traversal ----------------------------------------------------------

fn walk_statements(
  statements: List(glance.Statement),
  scope: Scope,
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  case statements {
    [] -> acc
    [statement, ..rest] -> {
      let acc =
        expressions.fold_statement(statement, acc, fn(child, acc) {
          walk_expression(child, scope, ctx, acc)
        })
      case statement {
        glance.Use(location, patterns, function) -> {
          let next = store_scope.bind_use_patterns(scope, patterns)
          let acc =
            walk_use_store_op(
              location,
              patterns,
              function,
              rest,
              scope,
              next,
              ctx,
              acc,
            )
          walk_statements(rest, next, ctx, acc)
        }
        glance.Assignment(pattern:, value:, ..) -> {
          let next = store_scope.bind_assignment(scope, pattern, value)
          walk_statements(rest, next, ctx, acc)
        }
        _ -> walk_statements(rest, scope, ctx, acc)
      }
    }
  }
}

fn walk_use_store_op(
  location: glance.Span,
  patterns: List(glance.UsePattern),
  function: glance.Expression,
  rest: List(glance.Statement),
  outer_scope: Scope,
  body_scope: Scope,
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  case use_store_op(ctx.imports, outer_scope, function) {
    Ok(#(op, extra_callbacks)) -> {
      let acc =
        list.fold(extra_callbacks, acc, fn(acc, cb) {
          check_lock_only_callback(cb, outer_scope, ctx, acc)
        })
      check_body_callback(op, location, patterns, rest, body_scope, ctx, acc)
    }
    Error(Nil) -> acc
  }
}

fn walk_piped_right(
  left: glance.Expression,
  right: glance.Expression,
  scope: Scope,
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  let visit = fn(child, acc) { walk_expression(child, scope, ctx, acc) }
  case right {
    glance.Call(call_loc, callee, arguments) ->
      case store_op(ctx.imports, scope, callee) {
        Ok(op) -> {
          let acc = check_piped_call(op, call_loc, arguments, scope, ctx, acc)
          expressions.fold_fields(arguments, acc, visit)
        }
        Error(Nil) -> visit(right, acc)
      }
    glance.FnCapture(cap_loc, label, callee, before, after) ->
      case store_op(ctx.imports, scope, callee) {
        Ok(op) -> {
          let piped_field = case label {
            Some(field_label) ->
              glance.LabelledField(field_label, cap_loc, left)
            None -> glance.UnlabelledField(left)
          }
          let full_arguments = list.flatten([before, [piped_field], after])
          let acc =
            check_direct_call(op, cap_loc, full_arguments, scope, ctx, acc)
          let acc = expressions.fold_fields(before, acc, visit)
          expressions.fold_fields(after, acc, visit)
        }
        Error(Nil) -> visit(right, acc)
      }
    _ -> visit(right, acc)
  }
}

fn delivered_callbacks(
  before: List(glance.Field(glance.Expression)),
  after: List(glance.Field(glance.Expression)),
) -> List(glance.Expression) {
  list.filter_map(list.append(before, after), fn(field) {
    case field {
      glance.LabelledField("delivered", _, item) -> Ok(item)
      glance.UnlabelledField(item) ->
        case after {
          [glance.UnlabelledField(after_item)] if after_item == item -> Ok(item)
          _ -> Error(Nil)
        }
      _ -> Error(Nil)
    }
  })
}

fn walk_expression(
  expression: glance.Expression,
  scope: Scope,
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  let visit = fn(child, acc) { walk_expression(child, scope, ctx, acc) }
  case expression {
    glance.BinaryOperator(_, glance.Pipe, left, right) ->
      walk_piped_right(left, right, scope, ctx, visit(left, acc))
    glance.Call(location, callee, arguments) -> {
      let acc = case store_op(ctx.imports, scope, callee) {
        Ok(op) -> check_direct_call(op, location, arguments, scope, ctx, acc)
        Error(Nil) -> acc
      }
      expressions.fold_children(expression, acc, visit)
    }
    glance.Block(_, body) -> walk_statements(body, scope, ctx, acc)
    glance.Fn(arguments:, body:, ..) -> {
      let inner = store_scope.bind_fn_parameters(scope, arguments)
      walk_statements(body, inner, ctx, acc)
    }
    glance.Case(_, subjects, clauses) ->
      expressions.fold_scoped_case(
        subjects,
        clauses,
        scope,
        acc,
        store_scope.bind_clause_patterns,
        fn(child, inner, acc) { walk_expression(child, inner, ctx, acc) },
      )
    _ -> expressions.fold_children(expression, acc, visit)
  }
}

/// Identifies a `use` target calling a store writer or reader, returning the
/// operation and any extra writer callbacks (such as `query_then`'s `delivered`).
fn use_store_op(
  imports: Imports,
  scope: Scope,
  function: glance.Expression,
) -> Result(#(StoreOp, List(glance.Expression)), Nil) {
  case function {
    glance.Call(_, callee, _) ->
      store_op(imports, scope, callee) |> result.map(fn(op) { #(op, []) })
    glance.BinaryOperator(_, glance.Pipe, _, right) ->
      case right {
        glance.Call(_, callee, _) ->
          store_op(imports, scope, callee) |> result.map(fn(op) { #(op, []) })
        callee ->
          store_op(imports, scope, callee) |> result.map(fn(op) { #(op, []) })
      }
    glance.FnCapture(_, _, callee, before, after) -> {
      use op <- result.map(store_op(imports, scope, callee))
      let extras = case op {
        WriterThen -> delivered_callbacks(before, after)
        _ -> []
      }
      #(op, extras)
    }
    _ -> Error(Nil)
  }
}

fn check_direct_call(
  op: StoreOp,
  location: glance.Span,
  arguments: List(glance.Field(glance.Expression)),
  scope: Scope,
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  let acc = case find_argument(arguments, "run", 1) {
    Ok(run_expr) -> check_expr_callback(op, location, run_expr, scope, ctx, acc)
    Error(Nil) -> acc
  }
  case op {
    WriterThen ->
      case find_argument(arguments, "delivered", 2) {
        Ok(delivered_expr) ->
          check_lock_only_callback(delivered_expr, scope, ctx, acc)
        Error(Nil) -> acc
      }
    _ -> acc
  }
}

fn check_piped_call(
  op: StoreOp,
  location: glance.Span,
  arguments: List(glance.Field(glance.Expression)),
  scope: Scope,
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  let acc = case find_argument(arguments, "run", 0) {
    Ok(run_expr) -> check_expr_callback(op, location, run_expr, scope, ctx, acc)
    Error(Nil) -> acc
  }
  case op {
    WriterThen ->
      case find_argument(arguments, "delivered", 1) {
        Ok(delivered_expr) ->
          check_lock_only_callback(delivered_expr, scope, ctx, acc)
        Error(Nil) -> acc
      }
    _ -> acc
  }
}

fn find_argument(
  arguments: List(glance.Field(glance.Expression)),
  label: String,
  position: Int,
) -> Result(glance.Expression, Nil) {
  case find_labelled(arguments, label) {
    Ok(expression) -> Ok(expression)
    Error(Nil) -> find_positional(arguments, position, 0)
  }
}

fn find_labelled(
  arguments: List(glance.Field(glance.Expression)),
  label: String,
) -> Result(glance.Expression, Nil) {
  list.find_map(arguments, fn(field) {
    case field {
      glance.LabelledField(name, _, item) if name == label -> Ok(item)
      glance.ShorthandField(name, span) if name == label ->
        Ok(glance.Variable(span, name))
      _ -> Error(Nil)
    }
  })
}

fn find_positional(
  arguments: List(glance.Field(glance.Expression)),
  target: Int,
  index: Int,
) -> Result(glance.Expression, Nil) {
  case arguments {
    [] -> Error(Nil)
    [glance.UnlabelledField(item), ..] if index == target -> Ok(item)
    [glance.UnlabelledField(_), ..rest] ->
      find_positional(rest, target, index + 1)
    [_, ..rest] -> find_positional(rest, target, index + 1)
  }
}

// ---- Callback checks --------------------------------------------------------

fn check_expr_callback(
  op: StoreOp,
  call_location: glance.Span,
  callback: glance.Expression,
  scope: Scope,
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  case callback {
    glance.Fn(arguments:, body:, ..) -> {
      let param = case arguments {
        [glance.FnParameter(glance.Named(param_name), _), ..] ->
          Some(param_name)
        _ -> None
      }
      let fn_scope = store_scope.bind_fn_parameters(scope, arguments)
      check_statements_callback(
        op,
        call_location,
        param,
        body,
        fn_scope,
        ctx,
        acc,
      )
    }
    glance.FnCapture(span, _, callee, _before, _after) ->
      // Capture arguments (`before` / `after`) are evaluated eagerly at the
      // call site before the store callback runs; only `callee` executes
      // inside the writer or reader.
      check_direct_target(op, span, callee, scope, ctx, acc)
    glance.Block(_, body) ->
      case store_scope.final_block_expression(body, scope) {
        Ok(#(final_expr, final_scope)) ->
          check_expr_callback(
            op,
            call_location,
            final_expr,
            final_scope,
            ctx,
            acc,
          )
        Error(Nil) -> acc
      }
    glance.Variable(_, local) ->
      case dict.get(scope.locals, local) {
        Ok(Callback(bound_expr, def_scope)) ->
          check_expr_callback(
            op,
            call_location,
            bound_expr,
            def_scope,
            ctx,
            acc,
          )
        Ok(Value) -> acc
        Error(Nil) ->
          check_direct_target(
            op,
            store_scope.expression_span(callback),
            callback,
            scope,
            ctx,
            acc,
          )
      }
    glance.FieldAccess(..) ->
      check_direct_target(
        op,
        store_scope.expression_span(callback),
        callback,
        scope,
        ctx,
        acc,
      )
    _ -> acc
  }
}

fn check_lock_only_callback(
  callback: glance.Expression,
  scope: Scope,
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  check_expr_callback(
    WriterThen,
    store_scope.expression_span(callback),
    callback,
    scope,
    ctx,
    acc,
  )
}

fn check_direct_target(
  op: StoreOp,
  span: glance.Span,
  target: glance.Expression,
  scope: Scope,
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  let target_list = [#(target, scope)]
  case op {
    Writer(op_name) -> {
      let acc = check_lock_order_expressions(target_list, ctx, acc)
      check_pure_read_target(op_name, span, target, scope, ctx, acc)
    }
    WriterThen -> check_lock_order_expressions(target_list, ctx, acc)
    Reader(op_name) -> check_writes_in_reader(op_name, target_list, ctx, acc)
  }
}

fn check_body_callback(
  op: StoreOp,
  use_location: glance.Span,
  patterns: List(glance.UsePattern),
  body: List(glance.Statement),
  scope: Scope,
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  let param = case patterns {
    [glance.UsePattern(glance.PatternVariable(_, param_name), _), ..] ->
      Some(param_name)
    _ -> None
  }
  check_statements_callback(op, use_location, param, body, scope, ctx, acc)
}

fn check_statements_callback(
  op: StoreOp,
  location: glance.Span,
  param: Option(String),
  body: List(glance.Statement),
  scope: Scope,
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  let all = store_scope.scoped_in_body(body, scope)
  case op {
    Writer(op_name) -> {
      let acc = check_lock_order_expressions(all, ctx, acc)
      check_pure_read_body(op_name, location, param, all, ctx, acc)
    }
    WriterThen -> check_lock_order_expressions(all, ctx, acc)
    Reader(op_name) -> check_writes_in_reader(op_name, all, ctx, acc)
  }
}

// ---- Invariant 1: Writer lock-order deadlock check --------------------------

fn check_lock_order_expressions(
  exprs: List(#(glance.Expression, Scope)),
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  list.fold(exprs, acc, fn(acc, entry) {
    let #(expr, scope) = entry
    case resolve_reference(ctx.imports, scope, expr) {
      Ok(#(mod, member)) ->
        case is_settings_lock_fn(mod, member) {
          True -> [
            lock_order_error(mod, member, store_scope.expression_span(expr)),
            ..acc
          ]
          False -> acc
        }
      Error(Nil) -> acc
    }
  })
}

fn is_settings_lock_fn(mod: String, member: String) -> Bool {
  list.any(settings_lock_functions, fn(entry) {
    entry.0 == mod && list.contains(entry.1, member)
  })
}

// ---- Invariant 2A: Write or unknown SQL inside reading / snapshot -----------

fn check_writes_in_reader(
  op_name: String,
  exprs: List(#(glance.Expression, Scope)),
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  list.fold(exprs, acc, fn(acc, entry) {
    let #(expr, scope) = entry
    case resolve_reference(ctx.imports, scope, expr) {
      Ok(#(mod, member)) ->
        case index.sql_kind(ctx.index, mod, member) {
          Ok(SqlWrite) -> [
            write_in_reader_error(
              op_name,
              mod,
              member,
              store_scope.expression_span(expr),
            ),
            ..acc
          ]
          Ok(SqlUnknown) -> [
            unknown_sql_in_reader_error(
              op_name,
              mod,
              member,
              store_scope.expression_span(expr),
            ),
            ..acc
          ]
          _ -> acc
        }
      Error(Nil) -> acc
    }
  })
}

// ---- Invariant 2B: Pure single read SQL on query / writing ------------------

fn check_pure_read_target(
  op_name: String,
  span: glance.Span,
  target: glance.Expression,
  scope: Scope,
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  case resolve_reference(ctx.imports, scope, target) {
    Ok(#(mod, member)) ->
      case index.sql_kind(ctx.index, mod, member) {
        Ok(SqlRead) -> [
          pure_read_on_writer_error(op_name, mod, member, span),
          ..acc
        ]
        _ -> acc
      }
    Error(Nil) -> acc
  }
}

fn check_pure_read_body(
  op_name: String,
  _location: glance.Span,
  param: Option(String),
  all: List(#(glance.Expression, Scope)),
  ctx: Context,
  acc: List(rule.RuleError),
) -> List(rule.RuleError) {
  // Find every SQL function reference in the callback body.
  let sql_refs =
    list.filter_map(all, fn(entry) {
      let #(expr, scope) = entry
      use #(mod, member) <- result.try(resolve_reference(
        ctx.imports,
        scope,
        expr,
      ))
      case string.contains(mod, "/generated/sql/") {
        False -> Error(Nil)
        True -> Ok(#(mod, member, index.sql_kind(ctx.index, mod, member), expr))
      }
    })
  case sql_refs {
    [#(mod, member, Ok(SqlRead), read_expr)] -> {
      // Ensure the callback contains no other non-pure calls (no writes,
      // transactions, after_commit, or helpers that could write or serialize
      // side effects) and does not pass the connection anywhere else.
      let pure = all_pure_calls(all, #(mod, member), ctx)
      let conn_clean = case param {
        None -> True
        Some(conn_name) -> count_variable(all, conn_name) <= 1
      }
      case pure && conn_clean {
        True -> [
          pure_read_on_writer_error(
            op_name,
            mod,
            member,
            store_scope.expression_span(read_expr),
          ),
          ..acc
        ]
        False -> acc
      }
    }
    _ -> acc
  }
}

/// Whether every call and capture in `exprs` is either the single allowed SQL
/// read, a constructor, or a pure standard-library / row-decoding helper.
fn all_pure_calls(
  exprs: List(#(glance.Expression, Scope)),
  allowed_sql: #(String, String),
  ctx: Context,
) -> Bool {
  list.all(exprs, fn(entry) {
    let #(expr, scope) = entry
    case expr {
      glance.Call(_, callee, _) | glance.FnCapture(_, _, callee, _, _) ->
        is_pure_callee(callee, scope, allowed_sql, ctx)
      _ -> True
    }
  })
}

fn is_pure_callee(
  callee: glance.Expression,
  scope: Scope,
  allowed_sql: #(String, String),
  ctx: Context,
) -> Bool {
  use <- bool.guard(is_constructor(callee), True)
  case resolve_reference(ctx.imports, scope, callee) {
    Ok(target) if target == allowed_sql -> True
    Ok(#("albedo_sqlite", helper)) -> list.contains(pure_sqlite_helpers, helper)
    Ok(#(mod, _)) -> list.contains(pure_transform_modules, mod)
    Error(Nil) -> False
  }
}

fn is_constructor(expression: glance.Expression) -> Bool {
  case expression {
    glance.Variable(_, name) | glance.FieldAccess(_, _, name) ->
      starts_uppercase(name)
    _ -> False
  }
}

fn starts_uppercase(text: String) -> Bool {
  case string.pop_grapheme(text) {
    Ok(#(first, _)) -> string.contains("ABCDEFGHIJKLMNOPQRSTUVWXYZ", first)
    Error(Nil) -> False
  }
}

fn count_variable(
  exprs: List(#(glance.Expression, Scope)),
  target: String,
) -> Int {
  list.fold(exprs, 0, fn(total, entry) {
    case entry.0 {
      glance.Variable(_, name) if name == target -> total + 1
      glance.Call(_, _, arguments) -> total + count_shorthand(arguments, target)
      glance.FnCapture(_, _, _, before, after) ->
        total + count_shorthand(list.append(before, after), target)
      _ -> total
    }
  })
}

fn count_shorthand(
  fields: List(glance.Field(glance.Expression)),
  target: String,
) -> Int {
  list.count(fields, fn(field) {
    case field {
      glance.ShorthandField(name, _) -> name == target
      _ -> False
    }
  })
}

// ---- Diagnostics ------------------------------------------------------------

fn lock_order_error(
  mod: String,
  member: String,
  location: glance.Span,
) -> rule.RuleError {
  rule.error(
    message: mod
      <> "."
      <> member
      <> " reads settings or takes the settings lock inside a store writer callback",
    details: "The only lock order is settings lock, then store writer (robot-docs/contributing.md). Read settings before entering the writer callback or read published defaults from SQLite instead.",
    location:,
  )
}

fn write_in_reader_error(
  op_name: String,
  mod: String,
  member: String,
  location: glance.Span,
) -> rule.RuleError {
  rule.error(
    message: "write SQL query "
      <> mod
      <> "."
      <> member
      <> " runs inside "
      <> op_name,
    details: "Run mutating SQL statements on the shared writer through writing or query, not inside reading or snapshot (robot-docs/contributing.md).",
    location:,
  )
}

fn unknown_sql_in_reader_error(
  op_name: String,
  mod: String,
  member: String,
  location: glance.Span,
) -> rule.RuleError {
  rule.error(
    message: "unclassified SQL query "
      <> mod
      <> "."
      <> member
      <> " runs inside "
      <> op_name,
    details: "Only verified read-only SQL queries may run inside reading or snapshot; classify this SQL statement or move it onto the shared writer (robot-docs/contributing.md).",
    location:,
  )
}

fn pure_read_on_writer_error(
  op_name: String,
  mod: String,
  member: String,
  location: glance.Span,
) -> rule.RuleError {
  rule.error(
    message: "pure read SQL query "
      <> mod
      <> "."
      <> member
      <> " runs on the shared writer via "
      <> op_name,
    details: "Run reads that write nothing on a reader with reading (or snapshot for multiple reads) instead of queueing behind the shared writer (robot-docs/contributing.md).",
    location:,
  )
}
