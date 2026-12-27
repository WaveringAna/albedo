//// An extension reads a host capability from its contexts only when its
//// constructor declares it in `uses`, as `[]` or a reference to a constant
//// of capabilities in the extension's directory (robot-docs/extensions.md,
//// "Extension capabilities"). The host denies an undeclared capability at
//// run time; this rule finds the read before it fails. A call of an SDK
//// function that grants a capability to a caller holding only a store
//// counts as a read too. A call of a function that reads a session's
//// history counts as a read of its capability for the declared-but-unread
//// check, and is flagged as undeclared only when its handle is the
//// `storage` of a context that carries no session.
////
//// A read in code only one constructor reaches must be in that extension's
//// declaration; every other read may run under any extension of the
//// directory, so each of them must declare it (`albedo_lint/extension_uses`).
//// The rule also flags a declared capability the extension never reads, a
//// name that is not a capability, a capability constant no extension
//// passes, a `uses:` argument it cannot read, a record update that sets
//// `uses`, a read in code another extension directory reaches, and a
//// plugin move in the extension registry.

import albedo_lint/capabilities
import albedo_lint/extension_uses.{
  type Constructor, type Owner, Constant, Only, Outside, Shared,
}
import albedo_lint/index.{type Index}
import albedo_lint/layout
import glance
import gleam/list
import gleam/result
import gleam/string
import glinter/rule

const name = "albedo_extension_capability"

pub fn rule(index: Index) -> rule.Rule {
  rule.module_rule_from_fn(
    name:,
    default_severity: rule.Warning,
    run: fn(module, source) {
      index.paths_of(index, source)
      |> list.filter(layout.is_source)
      |> list.flat_map(fn(path) {
        case layout.extension_of(path), layout.is_registry(path) {
          Ok(directory), _ ->
            check(
              index,
              directory,
              layout.module_of(path) |> result.unwrap(path),
              module,
            )
          Error(Nil), True ->
            list.map(extension_uses.plugin_moves(module), fn(location) {
              rule.error(
                message: "the extension registry moves plugins between extension values",
                details: "Install each extension as its constructor builds it; plugins moved to another Extension value run under that value's uses, which the capability lint cannot follow.",
                location:,
              )
            })
          Error(Nil), False ->
            case layout.library_of(path) {
              Ok(library) -> library_reads(index, library, module)
              Error(Nil) -> []
            }
        }
      })
      |> list.unique
    },
  )
}

/// A shared library runs under whichever extension calls it, so a read in
/// it would be checked against no `uses`. An optional history read may read
/// the session its handle is bound to, as in an extension.
fn library_reads(
  index: Index,
  library: String,
  module: glance.Module,
) -> List(rule.RuleError) {
  capabilities.reads(module, index.capabilities(index))
  |> list.filter(fn(read) { !read.optional })
  |> list.map(fn(read) {
    rule.error(
      message: read.context
        <> "."
        <> read.field
        <> " is the "
        <> read.capability
        <> " capability, read in the shared library "
        <> library,
      details: "A shared library runs under its caller's uses. Take what it needs as a parameter instead of reading a host capability in it.",
      location: read.location,
    )
  })
}

fn check(
  index: Index,
  directory: String,
  path: String,
  module: glance.Module,
) -> List(rule.RuleError) {
  let extensions = index.extensions_in(index, directory)
  let own = extension_uses.constructors(module, path)
  list.flatten([
    reads(index, directory, path, module, own, extensions),
    passed(own, extensions),
    list.map(extension_uses.updated_uses(module), fn(location) {
      rule.error(
        message: "a record update sets an extension's uses",
        details: "Set `uses` in the `extension.Extension` constructor; an update keeps its record's declaration.",
        location:,
      )
    }),
    constants(index, directory, path, module, extensions),
  ])
}

/// Reads whose capability an extension that runs them does not declare.
fn reads(
  index: Index,
  directory: String,
  path: String,
  module: glance.Module,
  own: List(Constructor),
  extensions: List(#(Constructor, Result(List(String), Nil))),
) -> List(rule.RuleError) {
  extension_uses.attributed(
    module,
    index.capabilities(index),
    own,
    index.external_of(index, path),
    index.outside_of(index, path),
    index.moved_in(index, directory),
  )
  // An optional history read may read the session its handle is bound
  // to, so only the declaration it uses is checked (`constants`).
  |> list.filter(fn(entry) { !{ entry.1 }.optional })
  |> list.filter_map(fn(entry) {
    let #(owner, read) = entry
    let runs = case owner {
      Only(id) -> list.filter(extensions, fn(found) { { found.0 }.id == id })
      Shared | Outside -> extensions
    }
    let missing =
      list.filter(runs, fn(found) {
        !list.contains(result.unwrap(found.1, []), read.capability)
      })
      |> list.map(fn(found) { { found.0 }.name })
    let field = read.context <> "." <> read.field
    let add =
      "Add capability."
      <> read.capability
      <> " to the `uses` constant those extensions pass; the host denies a capability an extension does not declare."
    case owner, runs, missing {
      Outside, _, _ ->
        Ok(rule.error(
          message: field
            <> " is the "
            <> read.capability
            <> " capability, in code another extension directory reaches from the "
            <> directory
            <> " directory",
          details: "Code another extension reaches runs under that extension's uses, not this directory's. Pass what that code needs as a parameter instead of reading a host capability in it.",
          location: read.location,
        ))
      _, _, [] if runs != [] -> Error(Nil)
      Only(_), _, _ ->
        Ok(rule.error(
          message: field
            <> " is the "
            <> read.capability
            <> " capability, which the "
            <> string.join(missing, ", ")
            <> " extension does not declare",
          details: add,
          location: read.location,
        ))
      Shared, [], _ ->
        Ok(rule.error(
          message: field
            <> " is the "
            <> read.capability
            <> " capability, and no extension in the "
            <> directory
            <> " directory declares it",
          details: "Declare it in the `uses` of the directory's `extension.Extension` constructor.",
          location: read.location,
        ))
      Shared, _, _ ->
        Ok(rule.error(
          message: field
            <> " is the "
            <> read.capability
            <> " capability, which may run under any extension in the "
            <> directory
            <> " directory, and "
            <> string.join(missing, ", ")
            <> " does not declare it",
          details: add
            <> " A read outside the functions only one constructor reaches is shared, so every extension in the directory must declare it, or move the read into such a function.",
          location: read.location,
        ))
    }
  })
}

/// `uses:` arguments the lint cannot read: anything but `[]` or a
/// reference to a capability constant in the extension's directory. The
/// lint reads only such a constant, so anything else could hand the host
/// a list the lint never checked.
fn passed(
  own: List(Constructor),
  extensions: List(#(Constructor, Result(List(String), Nil))),
) -> List(rule.RuleError) {
  list.filter_map(own, fn(constructor) {
    case list.find(extensions, fn(found) { { found.0 }.id == constructor.id }) {
      Ok(#(_, Ok(_))) -> Error(Nil)
      _ ->
        Ok(rule.error(
          message: "the "
            <> constructor.name
            <> " extension's uses is not [] or a capability constant in its directory",
          details: "Pass [] or a reference to a constant of capability constructors in the extension's directory, such as `uses:` or `uses: module.editor_uses`.",
          location: constructor.location,
        ))
    }
  })
}

/// Findings on the capability constants `module` defines: a name that is
/// not a capability, a constant no extension passes, and a capability an
/// extension that passes it never reads.
fn constants(
  index: Index,
  directory: String,
  path: String,
  module: glance.Module,
  extensions: List(#(Constructor, Result(List(String), Nil))),
) -> List(rule.RuleError) {
  let used = index.used_in(index, directory)
  extension_uses.capability_constants(module)
  |> list.flat_map(fn(constant) {
    let #(constant_name, elements) = constant
    let passing =
      list.filter_map(extensions, fn(found) {
        case { found.0 }.uses == Constant(path, constant_name) {
          True -> Ok(found.0)
          False -> Error(Nil)
        }
      })
    let unpassed = case passing, elements {
      [], [#(_, location), ..] -> [
        rule.error(
          message: "no extension passes " <> constant_name <> " as its uses",
          details: "Pass it as an `extension.Extension`'s `uses`, or remove it.",
          location:,
        ),
      ]
      _, _ -> []
    }
    list.append(
      unpassed,
      list.flat_map(elements, fn(element) {
        let #(capability, location) = element
        case list.contains(index.capabilities(index).names, capability) {
          False -> [
            rule.error(
              message: capability <> " is not a host capability",
              details: "Name a constructor of albedo_sdk/capability.Capability.",
              location:,
            ),
          ]
          True -> unused_declaration_errors(passing, used, capability, location)
        }
      }),
    )
  })
}

fn unused_declaration_errors(
  passing: List(Constructor),
  used: List(#(Owner, String)),
  capability: String,
  location: glance.Span,
) -> List(rule.RuleError) {
  list.filter_map(passing, fn(constructor) {
    let read =
      list.any(used, fn(entry) {
        entry.1 == capability
        && { entry.0 == Shared || entry.0 == Only(constructor.id) }
      })
    case read {
      True -> Error(Nil)
      False ->
        Ok(rule.error(
          message: "the "
            <> constructor.name
            <> " extension declares "
            <> capability
            <> " but never reads it",
          details: "Remove it from the constant the extension passes as `uses`, or give the extension its own constant, so the host denies what the extension does not need.",
          location:,
        ))
    }
  })
}
