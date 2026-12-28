//// What the rules need to know about the checkout and glinter does not tell
//// a module rule: which file a module came from, which extension created
//// each table and owns each Erlang module, and which tables each extension
//// declares.
////
//// glinter lints each module in a process of its own and copies every
//// rule's closure into it, one copy per rule, since a copy between
//// processes shares nothing. An index a closure held would be copied for
//// each rule and module: 14 rules over 737 modules made about 2.8 GB of
//// copies. So `Index` is a handle to facts kept in `persistent_term`,
//// which a process reads in place.

import albedo_lint/capabilities
import albedo_lint/capability_table
import albedo_lint/export_refs
import albedo_lint/extension_uses.{type Constructor, type Owner}
import albedo_lint/layout
import albedo_lint/sql_kind.{type SqlKind}
import glance
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/result
import gleam/set.{type Set}
import gleam/string
import simplifile
import tom

/// A handle to an index `build` made. Copying it copies no facts.
pub opaque type Index {
  Index(key: #(String, Int))
}

type Facts {
  Facts(
    /// The project root prefix (ending with `/`) that this index scanned.
    root: String,
    /// A module's source text to its path under the project, such as
    /// `apps/albedo/src/albedo/runtime/shared.gleam` or
    /// `packages/albedo_clock/src/albedo_clock.gleam`. glinter hands a module
    /// rule the source and not the path.
    paths: Dict(String, List(String)),
    /// Package that defines each module under packages/*/src.
    module_packages: Dict(String, String),
    /// First-party Gleam source files whose contents could not be read.
    source_read_errors: List(#(String, simplifile.FileError)),
    /// Workspace or package directories that could not be inspected while
    /// discovering first-party sources.
    discovery_errors: List(#(String, simplifile.FileError)),
    /// Each table created inside one extension to that extension's name.
    table_owners: Dict(String, String),
    sql_sources: List(#(String, String)),
    /// Generated Marmot SQL module + function name to Read, Write, or Unknown.
    sql_kinds: Dict(#(String, String), SqlKind),
    /// The tables core creates: those a first-party source outside the SDK
    /// and every extension creates.
    core_tables: Set(String),
    /// Erlang module names to their owning extension.
    native_owners: Dict(String, String),
    /// Each extension directory's declared tables: the string elements of
    /// every `pub const tables` list in a Gleam module under it.
    declared: Dict(String, List(String)),
    /// Each extension directory's `extension.Extension` constructors, with
    /// the capabilities each declares in `uses`, or `Error(Nil)` when its
    /// `uses` is neither `[]` nor a capability constant in the directory.
    extensions: Dict(String, List(#(Constructor, Result(List(String), Nil)))),
    /// Each extension module's definitions that another module of its
    /// directory references, by module path.
    external: Dict(String, List(String)),
    /// Each extension module's definitions that code outside its directory
    /// reaches, other than the extension registry, by module path.
    outside: Dict(String, List(String)),
    /// The extension directories with a module that moves plugins between
    /// `Extension` values (`extension_uses.moves_plugins`).
    moved: List(String),
    /// The capability table the SDK's source declares.
    capabilities: capability_table.Table,
    /// Each workspace package's directory, such as `packages/albedo_http`,
    /// to what `albedo_package_external` needs to know about it.
    packages: Dict(String, Package),
    /// The modules of every OTP application the lint's VM has.
    otp: Set(String),
    /// The capabilities each extension directory's modules read from the
    /// contexts the host passes (`albedo_lint/capabilities`), with the
    /// extensions each read runs under (`albedo_lint/extension_uses`).
    used: Dict(String, List(#(Owner, String))),
    /// Cross-module `#(module_path, name)` export references across all Gleam
    /// and Erlang sources in the project (and enclosing workspace when
    /// running against a workspace member), for `albedo_unused_exports`.
    referenced_exports: Set(#(String, String)),
    /// Public functions and constants declared by each indexed file under
    /// `root`, keyed by project-relative path, for `albedo_unused_exports`.
    source_exports: List(#(String, List(export_refs.Export))),
  )
}

/// What a workspace package may bind with `@external`, besides OTP.
pub type Package {
  Package(
    /// The Erlang modules its `src/` defines.
    natives: List(String),
    /// The Erlang modules its `test/` defines, which its tests may bind too.
    test_natives: List(String),
    /// The packages its `gleam.toml` names under `[dependencies]`, and under
    /// `[dev-dependencies]`, which its tests may use too.
    dependencies: List(String),
    dev_dependencies: List(String),
  )
}

/// Builds the index of the project at `root`, runs `body` with it, and
/// releases the index's shared data once `body` returns, so repeated builds
/// in one VM (fixture tests) do not accumulate. The handle must not outlive
/// `body`.
pub fn scoped(root: String, body: fn(Index) -> a) -> a {
  scoped_with(root, True, body)
}

/// Like `scoped`, but skips building the cross-module export reference table
/// (used by `--check-allowlists`, which does not run `albedo_unused_exports`).
pub fn scoped_for_allowlists(root: String, body: fn(Index) -> a) -> a {
  scoped_with(root, False, body)
}

fn scoped_with(root: String, collect_exports: Bool, body: fn(Index) -> a) -> a {
  let index = build(root, collect_exports)
  finally(fn() { body(index) }, fn() {
    let _erased = persistent_term_erase(index.key)
    Nil
  })
}

fn build(root: String, collect_exports: Bool) -> Index {
  let prefix = ensure_trailing_slash(root)
  let #(src_files, src_errors) =
    gleam_files_with_errors(prefix <> "src", prefix)
  let #(test_files, test_errors) =
    gleam_files_with_errors(prefix <> "test", prefix)
  let #(pkg_files, pkg_errors) = package_files_with_errors(prefix)
  let discovery_errors = list.flatten([src_errors, test_errors, pkg_errors])
  let #(files, source_read_errors) =
    list.flatten([src_files, test_files, pkg_files, tool_files(prefix)])
    |> read_sources_with_errors(prefix)
  let #(sql_raw, _) =
    [
      prefix <> "src",
      ..list.map(workspace_packages(prefix), fn(package) {
        prefix <> package <> "/src"
      })
    ]
    |> list.flat_map(fn(directory) {
      simplifile.get_files(directory)
      |> result.unwrap([])
      |> list.filter(fn(path) {
        string.ends_with(path, ".sql") || string.ends_with(path, ".sql.inc")
      })
    })
    |> read_sources_with_errors(prefix)
  let sql_sources = expand_sql_includes(sql_raw)
  let schemas =
    list.append(
      list.filter(files, fn(file) {
        !string.contains(file.0, "/generated/sql/")
      }),
      sql_sources,
    )
  let parsed = extension_modules(files)
  let table = capability_table_of(files, parsed)
  let references =
    list.map(parsed, fn(file) {
      #(file.path, extension_uses.definition_references(file.module))
    })
    |> dict.from_list
  let external = external_references(parsed, references)
  let outside = outside_reached(files, parsed, references)
  let moved =
    list.filter_map(parsed, fn(file) {
      case extension_uses.moves_plugins(file.module) {
        True -> Ok(file.directory)
        False -> Error(Nil)
      }
    })
    |> list.unique
  let #(referenced_exports, source_exports) = case collect_exports {
    True -> collect_referenced_exports(prefix, files, parsed)
    False -> #(set.new(), [])
  }
  let key = #("albedo_lint/index", unique_integer())
  let _stored =
    persistent_term_put(
      key,
      Facts(
        root: prefix,
        paths: list.fold(files, dict.new(), fn(paths, file) {
          dict.insert(paths, file.1, [
            file.0,
            ..result.unwrap(dict.get(paths, file.1), [])
          ])
        }),
        module_packages: list.filter_map(files, fn(file) {
          let path = file.0
          use <- bool.guard(!string.starts_with(path, "packages/"), Error(Nil))
          use module <- result.try(layout.module_of(path))
          use pair <- result.map(layout.package_of(path))
          #(module, pair.1)
        })
          |> dict.from_list,
        source_read_errors:,
        discovery_errors:,
        table_owners: owned_tables(schemas),
        sql_sources:,
        sql_kinds: sql_kind.classify_sources(sql_sources),
        core_tables: core_tables(schemas),
        native_owners: owned_natives(prefix),
        declared: table_declarations(files),
        extensions: constructors(parsed),
        external:,
        outside:,
        moved:,
        capabilities: table,
        packages: packages(prefix),
        otp: otp_modules(),
        used: capability_reads(parsed, external, outside, moved, table),
        referenced_exports:,
        source_exports:,
      ),
    )
  Index(key)
}

fn ensure_trailing_slash(path: String) -> String {
  use <- bool.guard(string.ends_with(path, "/"), path)
  path <> "/"
}

fn facts(index: Index) -> Facts {
  persistent_term_get(index.key)
}

/// The capability table, which must come from the SDK's source whenever an
/// extension declares what it uses: without it the capability rule would
/// check every extension against an empty table and pass. A project with no
/// extension constructor, such as a fixture for another rule, gets an empty
/// table.
fn capability_table_of(
  files: List(#(String, String)),
  parsed: List(Parsed),
) -> capability_table.Table {
  case capability_table.load(files) {
    Ok(table) -> table
    Error(reason) ->
      case
        list.any(parsed, fn(file) {
          extension_uses.constructors(file.module, file.path) != []
        })
      {
        True ->
          // nolint: avoid_panic -- startup invariant: capability table must load when extensions exist
          panic as {
            "albedo-lint: extensions declare capabilities, but "
            <> reason
            <> ". Point capability_table at the SDK's capability module where it now lives."
          }
        False -> capability_table.empty()
      }
  }
}

@external(erlang, "erlang", "unique_integer")
fn unique_integer() -> Int

/// `persistent_term:put/2` returns `ok`, which no caller reads.
@external(erlang, "persistent_term", "put")
fn persistent_term_put(key: #(String, Int), facts: Facts) -> Stored

type Stored

/// `persistent_term:erase/1` returns whether the key existed, which no caller
/// reads.
@external(erlang, "persistent_term", "erase")
fn persistent_term_erase(key: #(String, Int)) -> Bool

@external(erlang, "persistent_term", "get")
fn persistent_term_get(key: #(String, Int)) -> Facts

@external(erlang, "albedo_lint_ffi", "finally")
fn finally(body: fn() -> a, cleanup: fn() -> Nil) -> a

/// The project root prefix (ending with `/`) this index was built for.
pub fn root(index: Index) -> String {
  facts(index).root
}

/// First-party Gleam source files that could not be read while building `index`.
pub fn source_read_errors(
  index: Index,
) -> List(#(String, simplifile.FileError)) {
  facts(index).source_read_errors
}

/// Workspace or package directories that could not be inspected while building
/// `index`.
pub fn discovery_errors(index: Index) -> List(#(String, simplifile.FileError)) {
  facts(index).discovery_errors
}

/// The capability table the SDK's source declares.
pub fn capabilities(index: Index) -> capability_table.Table {
  facts(index).capabilities
}

/// The extension that owns the Erlang module `native`.
pub fn native_owner(index: Index, native: String) -> Result(String, Nil) {
  dict.get(facts(index).native_owners, native)
}

/// Each table created inside one extension to that extension's name.
pub fn table_owners(index: Index) -> Dict(String, String) {
  facts(index).table_owners
}

/// The tables core creates, which SDK code reaches only through core's
/// operations (`sdk/core_tables`).
pub fn core_tables_of(index: Index) -> Set(String) {
  facts(index).core_tables
}

/// A parsed module in an extension directory: its directory, its module
/// path, its source text, and its syntax.
type Parsed {
  Parsed(directory: String, path: String, source: String, module: glance.Module)
}

fn extension_modules(files: List(#(String, String))) -> List(Parsed) {
  list.filter_map(files, fn(file) {
    use directory <- result.try(layout.extension_of(file.0))
    use module <- result.try(glance.module(file.1) |> result.replace_error(Nil))
    use path <- result.map(layout.module_of(file.0))
    Parsed(directory, path, file.1, module)
  })
}

/// The constructors in the extension directory `directory`, with what each
/// declares.
pub fn extensions_in(
  index: Index,
  directory: String,
) -> List(#(Constructor, Result(List(String), Nil))) {
  dict.get(facts(index).extensions, directory) |> result.unwrap([])
}

/// The definitions of the module at module path `path` that another module
/// of its extension directory references.
pub fn external_of(index: Index, path: String) -> List(String) {
  dict.get(facts(index).external, path) |> result.unwrap([])
}

/// The capabilities the modules of the extension directory `directory`
/// read, with the extensions each read runs under.
pub fn used_in(index: Index, directory: String) -> List(#(Owner, String)) {
  dict.get(facts(index).used, directory) |> result.unwrap([])
}

/// The definitions of the module at module path `path` that code outside
/// its extension directory reaches.
pub fn outside_of(index: Index, path: String) -> List(String) {
  dict.get(facts(index).outside, path) |> result.unwrap([])
}

/// Whether a module of the extension directory `directory` moves plugins
/// between `Extension` values.
pub fn moved_in(index: Index, directory: String) -> Bool {
  list.contains(facts(index).moved, directory)
}

/// The definitions of each module that another module of its directory
/// references. The directory's top module only hands its constructors to
/// the registry, so, like the registry's, its references do not make a
/// constructor run under another extension.
fn external_references(
  parsed: List(Parsed),
  references: Dict(String, List(#(String, List(#(String, String))))),
) -> Dict(String, List(String)) {
  list.map(parsed, fn(target) {
    #(
      target.path,
      list.flat_map(parsed, fn(other) {
        case
          other.directory == target.directory
          && other.path != target.path
          && !layout.is_extension_top(other.path)
        {
          True ->
            target_references_from(
              dict.get(references, other.path) |> result.unwrap([]),
              target.path,
            )
          False -> []
        }
      })
        |> list.unique,
    )
  })
  |> dict.from_list
}

/// The extension definitions code outside their directory reaches: each one
/// another extension directory or a core module other than the registry
/// references, and everything those reach, within their module or through
/// references to other extension modules.
fn outside_reached(
  files: List(#(String, String)),
  parsed: List(Parsed),
  references: Dict(String, List(#(String, List(#(String, String))))),
) -> Dict(String, List(String)) {
  let directories =
    list.map(parsed, fn(file) { #(file.path, file.directory) })
    |> dict.from_list
  let from_extensions =
    list.flat_map(parsed, fn(file) {
      dict.get(references, file.path)
      |> result.unwrap([])
      |> list.flat_map(fn(definition) { definition.1 })
      |> list.filter(fn(reference) {
        case dict.get(directories, reference.0) {
          Ok(directory) -> directory != file.directory
          Error(Nil) -> False
        }
      })
    })
  let from_core =
    list.flat_map(files, core_extension_references(_, directories))
  let graphs =
    list.map(parsed, fn(file) {
      #(file.path, extension_uses.call_graph(file.module))
    })
    |> dict.from_list
  let edges = fn(reference: #(String, String)) {
    let #(path, name) = reference
    let local =
      dict.get(graphs, path)
      |> result.try(dict.get(_, name))
      |> result.unwrap([])
      |> list.map(fn(name) { #(path, name) })
    let across =
      dict.get(references, path)
      |> result.unwrap([])
      |> list.key_find(name)
      |> result.unwrap([])
      |> list.filter(fn(reference) { dict.has_key(directories, reference.0) })
    list.append(local, across)
  }
  reach_all(list.append(from_extensions, from_core), edges, set.new())
  |> set.to_list
  |> list.fold(dict.new(), fn(found, reference) {
    dict.insert(found, reference.0, [
      reference.1,
      ..dict.get(found, reference.0)
      |> result.unwrap([])
    ])
  })
}

fn core_extension_references(
  file: #(String, String),
  directories: Dict(String, String),
) -> List(#(String, String)) {
  // The registry only calls constructors, so its references are not
  // code another extension runs.
  case
    layout.is_source(file.0)
    && !layout.is_registry(file.0)
    && layout.extension_of(file.0) == Error(Nil)
    && string.contains(file.1, layout.extension_package)
  {
    True ->
      case glance.module(file.1) {
        Ok(module) ->
          extension_uses.definition_references(module)
          |> list.flat_map(fn(definition) { definition.1 })
          |> list.filter(fn(reference) {
            dict.has_key(directories, reference.0)
          })
        Error(_) -> []
      }
    False -> []
  }
}

fn reach_all(
  pending: List(#(String, String)),
  edges: fn(#(String, String)) -> List(#(String, String)),
  seen: Set(#(String, String)),
) -> Set(#(String, String)) {
  case pending {
    [] -> seen
    [next, ..rest] ->
      case set.contains(seen, next) {
        True -> reach_all(rest, edges, seen)
        False ->
          reach_all(
            list.append(edges(next), rest),
            edges,
            set.insert(seen, next),
          )
      }
  }
}

fn constructors(
  parsed: List(Parsed),
) -> Dict(String, List(#(Constructor, Result(List(String), Nil)))) {
  let constants =
    list.flat_map(parsed, fn(file) {
      extension_uses.capability_constants(file.module)
      |> list.map(fn(constant) {
        #(#(file.path, constant.0), list.map(constant.1, fn(entry) { entry.0 }))
      })
    })
    |> dict.from_list
  list.fold(parsed, dict.new(), fn(found, file) {
    let declared =
      extension_uses.constructors(file.module, file.path)
      |> list.map(fn(constructor) {
        let capabilities = case constructor.uses {
          extension_uses.NoUses -> Ok([])
          extension_uses.Constant(module:, name:) ->
            case layout.extension_of_module(module) {
              Ok(directory) if directory == file.directory ->
                dict.get(constants, #(module, name))
              _ -> Error(Nil)
            }
          extension_uses.Unchecked -> Error(Nil)
        }
        #(constructor, capabilities)
      })
    dict.insert(
      found,
      file.directory,
      list.append(
        dict.get(found, file.directory) |> result.unwrap([]),
        declared,
      ),
    )
  })
}

fn capability_reads(
  parsed: List(Parsed),
  external: Dict(String, List(String)),
  outside: Dict(String, List(String)),
  moved: List(String),
  table: capability_table.Table,
) -> Dict(String, List(#(Owner, String))) {
  list.fold(parsed, dict.new(), fn(used, file) {
    let reads =
      extension_uses.attributed(
        file.module,
        table,
        extension_uses.constructors(file.module, file.path),
        dict.get(external, file.path) |> result.unwrap([]),
        dict.get(outside, file.path) |> result.unwrap([]),
        list.contains(moved, file.directory),
      )
      |> list.map(fn(entry: #(Owner, capabilities.Read)) {
        #(entry.0, { entry.1 }.capability)
      })
    dict.insert(
      used,
      file.directory,
      list.append(dict.get(used, file.directory) |> result.unwrap([]), reads)
        |> list.unique,
    )
  })
}

/// The tables the extension named `extension` declares.
pub fn declared_by(index: Index, extension: String) -> List(String) {
  dict.get(facts(index).declared, extension) |> result.unwrap([])
}

/// The string elements of each extension module's `pub const tables` list,
/// collected per extension directory, a shared library's under the directory
/// that owns its tables (`layout.table_owner_of`). A value that is not a list
/// of string literals declares nothing, and the table ownership rule then
/// reports the tables the extension uses.
fn table_declarations(
  files: List(#(String, String)),
) -> Dict(String, List(String)) {
  let constant = "tables"
  list.fold(files, dict.new(), fn(declared, file) {
    case
      layout.table_owner_of(file.0),
      string.contains(file.1, "const " <> constant)
    {
      Ok(extension), True -> {
        let tables = parse_declared_tables(file.1, constant)
        dict.insert(
          declared,
          extension,
          list.append(declared_by_dict(declared, extension), tables),
        )
      }
      _, _ -> declared
    }
  })
}

/// The string elements of `module`'s `pub const <constant>` list, with
/// where each is written.
pub fn declared_list(
  module: glance.Module,
  constant: String,
) -> List(#(String, glance.Span)) {
  list.flat_map(module.constants, fn(definition) {
    case definition.definition {
      glance.Constant(
        name:,
        publicity: glance.Public,
        value: glance.List(_, elements, _),
        ..,
      )
        if name == constant
      ->
        list.filter_map(elements, fn(element) {
          case element {
            glance.String(location, table) -> Ok(#(table, location))
            _ -> Error(Nil)
          }
        })
      _ -> []
    }
  })
}

fn declared_by_dict(
  declared: Dict(String, List(String)),
  extension: String,
) -> List(String) {
  dict.get(declared, extension) |> result.unwrap([])
}

/// Every path whose file has this source text.
pub fn paths_of(index: Index, source: String) -> List(String) {
  dict.get(facts(index).paths, source) |> result.unwrap([])
}

/// Workspace package defining an imported module, including a top-level
/// module whose name differs from the package's.
pub fn defining_package(index: Index, module: String) -> Result(String, Nil) {
  dict.get(facts(index).module_packages, module)
}

/// Every indexed Gleam file, as `#(path, source)` pairs.
pub fn sources(index: Index) -> List(#(String, String)) {
  facts(index).paths
  |> dict.to_list
  |> list.flat_map(fn(entry) {
    let #(source, paths) = entry
    list.map(paths, fn(path) { #(path, source) })
  })
}

pub fn sql_sources(index: Index) -> List(#(String, String)) {
  facts(index).sql_sources
}

/// Whether the generated Marmot SQL function `function` in `module` is a
/// read-only query or a write/mutating statement. Fragments and unknown
/// functions return `Error(Nil)`.
pub fn sql_kind(
  index: Index,
  module: String,
  function: String,
) -> Result(SqlKind, Nil) {
  dict.get(facts(index).sql_kinds, #(module, function))
}

fn expand_sql_includes(
  sources: List(#(String, String)),
) -> List(#(String, String)) {
  let by_path = dict.from_list(sources)
  list.map(sources, fn(file) {
    let #(path, source) = file
    let directory =
      string.split(path, "/")
      |> list.reverse
      |> list.drop(1)
      |> list.reverse
      |> string.join("/")
    let expanded =
      string.split(source, "\n")
      |> list.map(expand_sql_line(_, directory, by_path))
      |> string.join("\n")
    #(path, expanded)
  })
}

fn expand_sql_line(
  line: String,
  directory: String,
  by_path: Dict(String, String),
) -> String {
  let directive = string.trim(line)
  case string.split_once(directive, "-- albedo: include ") {
    Ok(#("", name)) ->
      case string.ends_with(name, ".sql.inc") && !string.contains(name, "/") {
        True ->
          dict.get(by_path, directory <> "/" <> name) |> result.unwrap(line)
        False -> line
      }
    _ -> line
  }
}

fn target_references_from(
  definitions: List(#(String, List(#(String, String)))),
  target_path: String,
) -> List(String) {
  definitions
  |> list.flat_map(fn(definition) { definition.1 })
  |> list.filter_map(fn(reference) {
    case reference.0 == target_path {
      True -> Ok(reference.1)
      False -> Error(Nil)
    }
  })
}

fn parse_declared_tables(source: String, constant: String) -> List(String) {
  case glance.module(source) {
    Ok(module) ->
      declared_list(module, constant)
      |> list.map(fn(element) { element.0 })
    Error(_) -> []
  }
}

fn read_sources_with_errors(
  files: List(String),
  prefix: String,
) -> #(List(#(String, String)), List(#(String, simplifile.FileError))) {
  let #(ok_rev, err_rev) =
    list.fold(files, #([], []), fn(acc, file) {
      let #(ok_list, err_list) = acc
      let relative = string.drop_start(file, string.length(prefix))
      case simplifile.read(file) {
        Ok(source) -> #([#(relative, source), ..ok_list], err_list)
        Error(reason) -> #(ok_list, [#(relative, reason), ..err_list])
      }
    })
  #(list.reverse(ok_rev), list.reverse(err_rev))
}

fn gleam_files(directory: String) -> List(String) {
  case simplifile.get_files(directory) {
    Ok(files) -> list.filter(files, string.ends_with(_, ".gleam"))
    Error(_) -> []
  }
}

fn gleam_files_with_errors(
  directory: String,
  prefix: String,
) -> #(List(String), List(#(String, simplifile.FileError))) {
  case simplifile.get_files(directory) {
    Ok(files) -> #(list.filter(files, string.ends_with(_, ".gleam")), [])
    Error(simplifile.Enoent) | Error(simplifile.Enotdir) -> #([], [])
    Error(reason) -> #([], [
      #(string.drop_start(directory, string.length(prefix)), reason),
    ])
  }
}

/// The Gleam sources and tests of each workspace package under `packages/`,
/// leaving out the dependencies each package's `build/` holds.
fn package_files(prefix: String) -> List(String) {
  package_files_with_errors(prefix).0
}

fn package_files_with_errors(
  prefix: String,
) -> #(List(String), List(#(String, simplifile.FileError))) {
  let #(packages, workspace_errors) = workspace_packages_with_errors(prefix)
  let #(file_lists, dir_errors) =
    list.fold(packages, #([], []), fn(acc, package) {
      let #(files_acc, errors_acc) = acc
      let #(src_files, src_errors) =
        gleam_files_with_errors(prefix <> package <> "/src", prefix)
      let #(test_files, test_errors) =
        gleam_files_with_errors(prefix <> package <> "/test", prefix)
      #(
        list.flatten([src_files, test_files, files_acc]),
        list.flatten([src_errors, test_errors, errors_acc]),
      )
    })
  #(file_lists, list.append(workspace_errors, dir_errors))
}

/// Each workspace package directory under the project, such as
/// `packages/albedo_clock`.
pub fn workspace_packages(prefix: String) -> List(String) {
  workspace_packages_with_errors(prefix).0
}

fn workspace_packages_with_errors(
  prefix: String,
) -> #(List(String), List(#(String, simplifile.FileError))) {
  let #(packages_rev, errors_rev) =
    list.fold(layout.workspaces, #([], []), fn(acc, workspace) {
      let #(pkgs, errs) = acc
      case simplifile.read_directory(prefix <> workspace) {
        Ok(names) ->
          names
          |> list.sort(string.compare)
          |> list.fold(#(pkgs, errs), fn(inner, name) {
            let #(inner_pkgs, inner_errs) = inner
            let package = workspace <> "/" <> name
            case simplifile.is_file(prefix <> package <> "/gleam.toml") {
              Ok(True) -> #([package, ..inner_pkgs], inner_errs)
              Ok(False)
              | Error(simplifile.Enoent)
              | Error(simplifile.Enotdir) -> inner
              Error(reason) -> #(inner_pkgs, [
                #(package <> "/gleam.toml", reason),
                ..inner_errs
              ])
            }
          })
        Error(simplifile.Enoent) | Error(simplifile.Enotdir) -> acc
        Error(reason) -> #(pkgs, [#(workspace, reason), ..errs])
      }
    })
  #(list.reverse(packages_rev), list.reverse(errors_rev))
}

fn owned_tables(files: List(#(String, String))) -> Dict(String, String) {
  list.flat_map(files, fn(file) {
    case layout.table_owner_of(file.0) {
      Ok(extension) ->
        created_tables(file.1)
        |> list.map(fn(table) { #(table, extension) })
      Error(_) -> []
    }
  })
  |> dict.from_list
}

fn core_tables(files: List(#(String, String))) -> Set(String) {
  list.flat_map(files, fn(file) {
    case
      layout.is_source(file.0)
      && !layout.is_sdk(file.0)
      && result.is_error(layout.extension_of(file.0))
      && result.is_error(layout.library_of(file.0))
    {
      True -> created_tables(file.1)
      False -> []
    }
  })
  |> set.from_list
}

/// The tables a source's `CREATE TABLE` statements name, whatever their
/// spelling: any case and whitespace (escaped newlines included), `TEMP`,
/// `TEMPORARY` or `VIRTUAL`, `IF NOT EXISTS`, a schema prefix, and a name
/// quoted with `"`, `` ` `` or `[]`.
fn created_tables(source: String) -> List(String) {
  let words =
    string.lowercase(source)
    // Escapes first; then every quote, bracket and separator becomes a
    // space, so a quoted name, or one followed at once by `(`, is a word.
    |> string.replace("\\n", " ")
    |> string.replace("\\t", " ")
    |> string.replace("\\r", " ")
    |> spaced(["\n", "\t", "\r", "\\", "\"", "`", "[", "]", "(", ";", ","])
    |> string.split(" ")
    |> list.filter(fn(word) { word != "" })
  created(words, [])
}

fn spaced(text: String, characters: List(String)) -> String {
  list.fold(characters, text, fn(text, character) {
    string.replace(text, character, " ")
  })
}

fn created(words: List(String), found: List(String)) -> List(String) {
  case words {
    [] -> list.reverse(found)
    ["create", ..rest] ->
      case table_name(skip(rest, ["temp", "temporary", "virtual"])) {
        Ok(#(name, rest)) -> created(rest, [name, ..found])
        Error(Nil) -> created(rest, found)
      }
    [_, ..rest] -> created(rest, found)
  }
}

fn skip(words: List(String), optional: List(String)) -> List(String) {
  case words {
    [word, ..rest] ->
      case list.contains(optional, word) {
        True -> skip(rest, optional)
        False -> words
      }
    [] -> []
  }
}

/// After `create`: the name of the table, when the words go on `table`.
fn table_name(words: List(String)) -> Result(#(String, List(String)), Nil) {
  case words {
    ["table", "if", "not", "exists", name, ..rest] | ["table", name, ..rest] ->
      case unquoted(name) {
        "" -> Error(Nil)
        name -> Ok(#(name, rest))
      }
    _ -> Error(Nil)
  }
}

/// A table name without its schema prefix.
fn unquoted(word: String) -> String {
  case string.split(identifier_text(word), ".") {
    [] -> ""
    parts -> result.unwrap(list.last(parts), "")
  }
}

/// The identifier characters, and the dots of a schema prefix, a word starts
/// with.
fn identifier_text(text: String) -> String {
  string.to_graphemes(text)
  |> list.take_while(fn(character) {
    string.contains("abcdefghijklmnopqrstuvwxyz0123456789_.", character)
  })
  |> string.concat
}

/// Every Erlang source under albedo's `src/` and each workspace package's
/// `src/`, by its path under the project.
fn erlang_sources(prefix: String) -> List(String) {
  ["src", ..list.map(workspace_packages(prefix), fn(p) { p <> "/src" })]
  |> list.flat_map(fn(directory) {
    case simplifile.get_files(prefix <> directory) {
      Ok(files) -> list.filter(files, string.ends_with(_, ".erl"))
      Error(_) -> []
    }
  })
  |> list.map(string.drop_start(_, string.length(prefix)))
}

/// Each Erlang module an extension owns, wherever the extension lives.
fn owned_natives(prefix: String) -> Dict(String, String) {
  erlang_sources(prefix)
  |> list.filter_map(fn(path) {
    use extension <- result.try(layout.extension_of(path))
    Ok(#(erlang_name(path), extension))
  })
  |> dict.from_list
}

/// The native module name from its source filename, independent of subsystem.
fn erlang_name(path: String) -> String {
  string.split(path, "/")
  |> list.last
  |> result.unwrap("")
  |> string.drop_end(4)
}

/// What each workspace package may bind.
fn packages(prefix: String) -> Dict(String, Package) {
  workspace_packages(prefix)
  |> list.map(fn(package) {
    let natives = fn(directory) {
      case simplifile.get_files(prefix <> package <> "/" <> directory) {
        Ok(files) ->
          list.filter(files, string.ends_with(_, ".erl"))
          |> list.map(erlang_name)
        Error(_) -> []
      }
    }
    let config =
      simplifile.read(prefix <> package <> "/gleam.toml") |> result.unwrap("")
    #(
      package,
      Package(
        natives: natives("src"),
        test_natives: natives("test"),
        dependencies: table_keys(config, ["dependencies"]),
        dev_dependencies: table_keys(config, [
          "dev-dependencies", "dev_dependencies",
        ]),
      ),
    )
  })
  |> dict.from_list
}

/// The sorted keys of a `gleam.toml`'s `[<table>]` sections.
fn table_keys(config: String, tables: List(String)) -> List(String) {
  case tom.parse(config) {
    Ok(document) ->
      list.flat_map(tables, fn(table) {
        case dict.get(document, table) {
          Ok(value) ->
            case tom.as_table(value) {
              Ok(entries) -> dict.keys(entries) |> list.sort(string.compare)
              Error(_) -> []
            }
          Error(Nil) -> []
        }
      })
    Error(_) -> []
  }
}

/// The modules of every application in OTP's library directory.
fn otp_modules() -> Set(String) {
  let root = characters_to_binary(code_lib_dir())
  case simplifile.read_directory(root) {
    Ok(applications) ->
      list.flat_map(applications, fn(application) {
        case simplifile.read_directory(root <> "/" <> application <> "/ebin") {
          Ok(files) ->
            list.filter(files, string.ends_with(_, ".beam"))
            |> list.map(string.drop_end(_, 5))
          Error(_) -> []
        }
      })
    Error(_) -> []
  }
  |> set.from_list
}

type Charlist

@external(erlang, "code", "lib_dir")
fn code_lib_dir() -> Charlist

@external(erlang, "unicode", "characters_to_binary")
fn characters_to_binary(characters: Charlist) -> String

/// What the workspace package at `directory`, such as
/// `packages/albedo_http`, may bind.
pub fn package(index: Index, directory: String) -> Result(Package, Nil) {
  dict.get(facts(index).packages, directory)
}

/// Whether `module` is a module of an OTP application.
pub fn is_otp(index: Index, module: String) -> Bool {
  set.contains(facts(index).otp, module)
}

/// Every extension owner of this source, including identical files.
pub fn extensions_of(index: Index, source: String) -> List(String) {
  paths_of(index, source)
  |> list.filter_map(layout.extension_of)
  |> list.unique
}

/// Whether another module or Erlang file references `name` from `module`.
pub fn is_export_referenced(
  index: Index,
  module: String,
  name: String,
) -> Bool {
  set.contains(facts(index).referenced_exports, #(module, name))
}

/// Public functions and constants declared by each indexed file under `root`.
pub fn source_exports(
  index: Index,
) -> List(#(String, List(export_refs.Export))) {
  facts(index).source_exports
}

fn tool_packages(prefix: String) -> List(String) {
  case simplifile.read_directory(prefix <> "tools") {
    Ok(names) ->
      names
      |> list.sort(string.compare)
      |> list.map(fn(name) { "tools/" <> name })
      |> list.filter(fn(package) {
        simplifile.is_file(prefix <> package <> "/gleam.toml") == Ok(True)
      })
    Error(_) -> []
  }
}

fn tool_files(prefix: String) -> List(String) {
  tool_packages(prefix)
  |> list.flat_map(fn(package) {
    list.append(
      gleam_files(prefix <> package <> "/src"),
      gleam_files(prefix <> package <> "/test"),
    )
  })
}

fn all_erlang_sources(prefix: String) -> List(String) {
  let package_dirs =
    list.append(workspace_packages(prefix), tool_packages(prefix))
    |> list.flat_map(fn(package) { [package <> "/src", package <> "/test"] })
  ["src", "test", ..package_dirs]
  |> list.flat_map(fn(directory) {
    case simplifile.get_files(prefix <> directory) {
      Ok(files) -> list.filter(files, is_erlang_source_file)
      Error(_) -> []
    }
  })
  |> list.filter_map(simplifile.read)
}

fn is_erlang_source_file(path: String) -> Bool {
  string.ends_with(path, ".erl") || string.ends_with(path, ".hrl")
}

fn detect_workspace_prefix(prefix: String) -> String {
  use <- bool.guard(has_workspace_members(prefix), prefix)
  let absolute = to_absolute_path(string.drop_end(prefix, 1))
  let segments =
    string.split(absolute, "/")
    |> list.filter(fn(segment) { segment != "" })
  case list.reverse(segments) {
    [_member, workspace, ..rest_reversed]
      if workspace == "apps"
      || workspace == "packages"
      || workspace == "extensions"
      || workspace == "tools"
    -> {
      let parent_root = "/" <> string.join(list.reverse(rest_reversed), "/")
      let parent_prefix = ensure_trailing_slash(parent_root)
      case has_workspace_members(parent_prefix) {
        True -> parent_prefix
        False -> prefix
      }
    }
    _ -> prefix
  }
}

fn has_workspace_members(prefix: String) -> Bool {
  simplifile.is_file(prefix <> "apps/albedo/gleam.toml") == Ok(True)
  || workspace_packages(prefix) != []
}

fn to_absolute_path(path: String) -> String {
  let combined = case string.starts_with(path, "/") {
    True -> path
    False ->
      case simplifile.current_directory() {
        Ok(cwd) -> cwd <> "/" <> path
        Error(_) -> path
      }
  }
  normalize_segments(string.split(combined, "/"), [])
}

fn normalize_segments(segments: List(String), acc: List(String)) -> String {
  case segments {
    [] -> "/" <> string.join(list.reverse(acc), "/")
    ["", ..rest] | [".", ..rest] -> normalize_segments(rest, acc)
    ["..", ..rest] -> normalize_segments(rest, list.drop(acc, 1))
    [segment, ..rest] -> normalize_segments(rest, [segment, ..acc])
  }
}

fn collect_referenced_exports(
  prefix: String,
  files: List(#(String, String)),
  parsed_extensions: List(Parsed),
) -> #(Set(#(String, String)), List(#(String, List(export_refs.Export)))) {
  let workspace_prefix = detect_workspace_prefix(prefix)
  let extra_workspace_files = case workspace_prefix == prefix {
    True -> []
    False -> {
      let #(ws_files, _) =
        list.flatten([
          package_files(workspace_prefix),
          tool_files(workspace_prefix),
        ])
        |> read_sources_with_errors(workspace_prefix)
      ws_files
    }
  }
  let #(from_extensions, ext_exports) =
    list.fold(parsed_extensions, #(set.new(), dict.new()), fn(acc, file) {
      let #(refs, exports_map) = acc
      #(
        export_refs.collect_gleam_module(file.module, refs),
        dict.insert(
          exports_map,
          file.source,
          export_refs.module_exports(file.module),
        ),
      )
    })
  let remaining_sources =
    list.append(files, extra_workspace_files)
    |> list.filter_map(fn(file) {
      let #(_, source) = file
      case dict.has_key(ext_exports, source) {
        True -> Error(Nil)
        False -> Ok(source)
      }
    })
    |> set.from_list
    |> set.to_list
  let #(parallel_refs, parallel_exports) =
    analyze_gleam_parallel(remaining_sources)
  let all_exports = dict.merge(ext_exports, parallel_exports)
  let source_exports =
    list.map(files, fn(file) {
      let #(path, source) = file
      #(path, dict.get(all_exports, source) |> result.unwrap([]))
    })
  let from_gleam = set.union(from_extensions, parallel_refs)
  let scan_prefixes = case workspace_prefix == prefix {
    True -> [prefix]
    False -> [prefix, workspace_prefix]
  }
  let from_erlang =
    list.flat_map(scan_prefixes, all_erlang_sources)
    |> list.fold(from_gleam, fn(acc, source) {
      export_refs.collect_erlang_source(source, acc)
    })
  let referenced =
    list.flat_map(scan_prefixes, shipment_scripts)
    |> list.fold(from_erlang, fn(acc, source) {
      export_refs.collect_erl_eval_refs(source, acc)
    })
  #(referenced, source_exports)
}

fn shipment_scripts(prefix: String) -> List(String) {
  let direct = case simplifile.read(prefix <> "shipment.nix") {
    Ok(text) -> [text]
    Error(_) -> []
  }
  let in_apps = case simplifile.read_directory(prefix <> "apps") {
    Ok(names) ->
      list.filter_map(names, fn(name) {
        simplifile.read(prefix <> "apps/" <> name <> "/shipment.nix")
      })
    Error(_) -> []
  }
  list.append(direct, in_apps)
}

fn analyze_gleam_parallel(
  sources: List(String),
) -> #(Set(#(String, String)), Dict(String, List(export_refs.Export))) {
  case list.sized_chunk(sources, 12) {
    [] -> #(set.new(), dict.new())
    [single] -> {
      let #(refs, exports_list) = export_refs.analyze_gleam_sources(single)
      #(refs, zip_exports(single, exports_list, dict.new()))
    }
    chunks -> {
      let results = pmap(export_refs.analyze_gleam_sources, chunks)
      list.zip(chunks, results)
      |> list.fold(#(set.new(), dict.new()), fn(acc, pair) {
        let #(acc_refs, acc_exports) = acc
        let #(chunk, #(chunk_refs, chunk_exports)) = pair
        #(
          set.union(acc_refs, chunk_refs),
          zip_exports(chunk, chunk_exports, acc_exports),
        )
      })
    }
  }
}

fn zip_exports(
  sources: List(String),
  exports_list: List(List(export_refs.Export)),
  acc: Dict(String, List(export_refs.Export)),
) -> Dict(String, List(export_refs.Export)) {
  list.zip(sources, exports_list)
  |> list.fold(acc, fn(found, pair) { dict.insert(found, pair.0, pair.1) })
}

@external(erlang, "albedo_lint_ffi", "pmap")
fn pmap(fun: fn(a) -> b, items: List(a)) -> List(b)
