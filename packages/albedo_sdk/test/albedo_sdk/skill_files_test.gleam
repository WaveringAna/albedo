//// Agent Skills on disk (`skills/files` through `skills/catalog`): where an
//// installed skill is found, what a session reads from it, and when the
//// session must reload before reading it again.
////
//// Defects: a linked skill reported at its target instead of where it is
//// installed; a linked SKILL.md that loses its installed siblings; a
//// resource link not followed, or a path that escapes the skill read; a
//// shipped skill that is not shadowed by a workspace skill of its name; a
//// selected skill read after its metadata or its files were replaced, or a
//// body edit that wrongly asks for a reload. These were end-to-end cases
//// through a daemon and a kernel, which add nothing to the file rules here.

import albedo_bytes/ids
import albedo_file
import albedo_property
import albedo_sdk/skills/catalog

import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import qcheck

@external(erlang, "file", "make_symlink")
fn make_symlink(target: String, link: String) -> Dynamic

@external(erlang, "file", "delete")
fn delete_link(path: String) -> Dynamic

fn symlink(target: String, link: String) -> Nil {
  albedo_file.ensure_parent(link)
  let _ = make_symlink(target, link)
  Nil
}

fn relink(target: String, link: String) -> Nil {
  let _ = delete_link(link)
  symlink(target, link)
}

fn root() -> String {
  let path = "/tmp/albedo-skill-files-" <> ids.random_hex(8)
  let assert Ok(Nil) = albedo_file.ensure_directory(path)
  // Skills report real paths, and /tmp is a link on macOS.
  let assert Ok(real) = albedo_file.canonicalize(path)
  real
}

fn write(path: String, text: String) -> String {
  albedo_file.ensure_parent(path)
  let assert Ok(Nil) = albedo_file.write(path, <<text:utf8>>)
  path
}

fn skill_text(
  name: Option(String),
  description: String,
  body: String,
) -> String {
  let field = case name {
    Some(name) -> "name: " <> name <> "\n"
    None -> ""
  }
  "---\n"
  <> field
  <> "description: "
  <> description
  <> "\n---\n"
  <> body
  <> "\n"
}

fn scan(workspace: String, builtin: String) -> catalog.Catalog {
  let assert Ok(found) =
    catalog.scan_at(workspace, "", builtin, readable: fn(path) { Ok(path) })
  found
}

fn content(
  found: catalog.Catalog,
  name: String,
  resource: String,
) -> Result(String, String) {
  case catalog.read(found, name, resource, 0, 65_536) {
    Ok(page) -> Ok(page.content)
    Error(error) -> Error(error)
  }
}

/// Directory links, absolute and relative, and a SKILL.md linked from an
/// installed directory: each skill is reported where it is installed, its
/// resources are the installed directory's, links inside it are followed,
/// and a resource path cannot leave it.
pub fn installed_links_are_found_where_installed_and_read_where_they_point_test() -> Nil {
  let base = root()
  let workspace = base <> "/workspace"
  let installed = workspace <> "/.agents/skills"
  let external = base <> "/packages"
  list.each(["absolute", "relative"], fn(name) {
    let directory = external <> "/hash-" <> name
    let _ =
      write(
        directory <> "/SKILL.md",
        skill_text(Some(name), name, "BODY_" <> name),
      )
    let _ = write(directory <> "/reference.txt", "REFERENCE_" <> name)
    let target = case name {
      "relative" -> "../../../packages/hash-" <> name
      _ -> directory
    }
    symlink(target, installed <> "/" <> name)
  })
  let _ =
    write(
      installed <> "/unnamed/SKILL.md",
      skill_text(None, "unnamed", "BODY_unnamed"),
    )

  // A SKILL.md linked from elsewhere keeps the installed directory's files.
  let linked = installed <> "/file-linked"
  let instructions =
    write(
      external <> "/hash-instructions/package-instructions.md",
      skill_text(Some("file-linked"), "file-linked", "INSTRUCTIONS"),
    )
  let _ =
    write(external <> "/hash-instructions/local.txt", "WRONG_TARGET_SIBLING")
  symlink(instructions, linked <> "/SKILL.md")
  let _ = write(linked <> "/local.txt", "INSTALLED_SIBLING")
  let resources = external <> "/hash-resources"
  let _ = write(resources <> "/reference.txt", "LINKED_RESOURCE")
  symlink(resources, resources <> "/cycle")
  symlink(resources, linked <> "/references")
  symlink(resources, linked <> "/other-references")
  symlink(
    "../../../../packages/hash-resources/reference.txt",
    linked <> "/asset.txt",
  )

  let assert Ok(discovery) = catalog.discover_at(workspace, "", "")
  list.each(["absolute", "relative"], fn(name) {
    let assert Ok(candidate) =
      list.find(discovery.candidates, fn(c) { c.name == Some(name) })
    let source = installed <> "/" <> name <> "/SKILL.md"
    assert candidate.source == source
    assert candidate.resolved_source
      == Some(external <> "/hash-" <> name <> "/SKILL.md")
  })

  let found = scan(workspace, "")
  list.each(["absolute", "relative", "unnamed"], fn(name) {
    let assert Ok(activation) = catalog.activate(found, name, "")
    assert string.contains(activation.instructions, "BODY_" <> name)
    assert activation.source == installed <> "/" <> name <> "/SKILL.md"
  })
  list.each(["absolute", "relative"], fn(name) {
    let assert Ok(listed) = catalog.resources(found, name)
    assert list.contains(listed.names, "reference.txt")
    assert content(found, name, "reference.txt") == Ok("REFERENCE_" <> name)
  })

  let assert Ok(activation) = catalog.activate(found, "file-linked", "")
  assert activation.source == linked <> "/SKILL.md"
  let assert Ok(listed) = catalog.resources(found, "file-linked")
  assert list.sort(listed.names, string.compare)
    == [
      "SKILL.md", "asset.txt", "local.txt", "other-references/reference.txt",
      "references/reference.txt",
    ]
  assert content(found, "file-linked", "local.txt") == Ok("INSTALLED_SIBLING")
  assert content(found, "file-linked", "references/reference.txt")
    == Ok("LINKED_RESOURCE")
  assert content(found, "file-linked", "asset.txt") == Ok("LINKED_RESOURCE")
  let assert Error(_) = content(found, "file-linked", "../SKILL.md")
  let assert Error(_) = content(found, "file-linked", "/etc/passwd")

  // A resource link is read where it points now, without a reload.
  let replacement = write(external <> "/replacement.txt", "UPDATED_RESOURCE")
  relink(replacement, linked <> "/asset.txt")
  assert content(found, "file-linked", "asset.txt") == Ok("UPDATED_RESOURCE")
  let assert Ok(Nil) = albedo_file.delete_tree(base)
  Nil
}

/// A workspace skill named like a shipped one is the one a session gets;
/// the shipped one stays valid and names it as what shadows it.
pub fn a_workspace_skill_shadows_a_shipped_skill_of_its_name_test() -> Nil {
  let base = root()
  let workspace = base <> "/workspace"
  let builtin = base <> "/builtin"
  let _ =
    write(
      builtin <> "/customize/SKILL.md",
      skill_text(Some("customize"), "shipped", "SHIPPED"),
    )
  let shipped_only = scan(workspace, builtin)
  let assert Ok(activation) = catalog.activate(shipped_only, "customize", "")
  assert activation.scope == catalog.BuiltIn

  let _ =
    write(
      workspace <> "/.agents/skills/customize/SKILL.md",
      skill_text(Some("customize"), "workspace override", "MINE"),
    )
  let assert Ok(discovery) = catalog.discover_at(workspace, "", builtin)
  let assert [selected, shipped] =
    list.filter(discovery.candidates, fn(c) { c.name == Some("customize") })
    |> list.sort(fn(a, b) { string.compare(a.source, b.source) })
    |> list.reverse
  assert string.starts_with(selected.source, workspace)
  assert selected.eligible
  assert shipped.valid
  assert !shipped.eligible
  assert shipped.shadowed_by == Some(selected.id)
  let assert Ok(activation) =
    catalog.activate(scan(workspace, builtin), "customize", "")
  assert activation.description == "workspace override"
  assert activation.scope == catalog.Workspace
  let assert Ok(Nil) = albedo_file.delete_tree(base)
  Nil
}

// ---------------------------------------------------------------------------
// A selected skill as its files change

type Op {
  /// Rewrite SKILL.md in place with this body.
  EditBody(String)
  /// Rewrite SKILL.md in place with this description.
  EditDescription(String)
  /// Write a new SKILL.md beside the old one and rename it over it. The old
  /// file is kept elsewhere, so the new one cannot get its inode back: a file
  /// system such as tmpfs hands a freed inode number to the next new file, and
  /// an identity made of inodes cannot tell those two apart.
  ReplaceFile
  /// Point the installed link at a fresh copy of the skill's directory.
  Relink
  /// Scan again, as a session reload does.
  Reload
}

/// What the session recorded, what is on disk, and whether the recorded
/// files are still the ones on disk.
type Model {
  Model(recorded: String, description: String, body: String, same_files: Bool)
}

fn op() -> List(#(Int, qcheck.Generator(Op))) {
  let word = fn(a, b) {
    qcheck.from_generators(qcheck.return(a), [qcheck.return(b)])
  }
  [
    #(3, qcheck.map(word("BODY_A", "BODY_B"), EditBody)),
    #(2, qcheck.map(word("one", "two"), EditDescription)),
    #(1, qcheck.return(ReplaceFile)),
    #(1, qcheck.return(Relink)),
    #(2, qcheck.return(Reload)),
  ]
}

/// A body edit is read at once. Changed metadata, or a replaced file or
/// directory, refuses every read until a reload records the skill again.
pub fn a_selected_skill_needs_a_reload_only_when_its_files_change_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use ops <- albedo_property.run(40, albedo_property.sequence(op(), 1, 10))
  let base = root()
  let workspace = base <> "/workspace"
  let link = workspace <> "/.agents/skills/pinned"
  let copy = fn(n) { base <> "/copy-" <> int.to_string(n) }
  let lay = fn(directory, model: Model) {
    let _ =
      write(
        directory <> "/SKILL.md",
        skill_text(Some("pinned"), model.description, model.body),
      )
    let _ = write(directory <> "/resource.txt", "RESOURCE")
    Nil
  }
  let model = Model("one", "one", "BODY_A", True)
  lay(copy(0), model)
  symlink(copy(0), link)
  let _ =
    list.index_fold(ops, #(model, scan(workspace, ""), 0), fn(state, op, index) {
      let #(model, found, copies) = state
      let current = copy(copies)
      let #(model, found, copies) = case op {
        EditBody(body) -> {
          let model = Model(..model, body:)
          lay(current, model)
          #(model, found, copies)
        }
        EditDescription(description) -> {
          let model = Model(..model, description:)
          lay(current, model)
          #(model, found, copies)
        }
        ReplaceFile -> {
          let fresh =
            write(
              current <> "/SKILL.md.new",
              skill_text(Some("pinned"), model.description, model.body),
            )
          let assert Ok(Nil) =
            albedo_file.move(
              current <> "/SKILL.md",
              base <> "/replaced-" <> int.to_string(index),
            )
          let assert Ok(Nil) = albedo_file.move(fresh, current <> "/SKILL.md")
          #(Model(..model, same_files: False), found, copies)
        }
        Relink -> {
          lay(copy(copies + 1), model)
          relink(copy(copies + 1), link)
          #(Model(..model, same_files: False), found, copies + 1)
        }
        Reload -> #(
          Model(..model, recorded: model.description, same_files: True),
          scan(workspace, ""),
          copies,
        )
      }
      assert_skill_readability(model, found, ops)
      #(model, found, copies)
    })
  let assert Ok(Nil) = albedo_file.delete_tree(base)
  Nil
}

fn assert_skill_readability(
  model: Model,
  found: catalog.Catalog,
  ops: List(Op),
) -> Nil {
  let readable = model.same_files && model.recorded == model.description
  case catalog.activate(found, "pinned", ""), readable {
    Ok(activation), True -> {
      assert string.contains(activation.instructions, model.body)
    }
    Error(error), False -> {
      assert string.contains(error, "reload")
    }
    got, _ -> panic as { string.inspect(ops) <> " -> " <> string.inspect(got) }
  }
  let assert True =
    result_is_ok(content(found, "pinned", "resource.txt")) == readable
  let assert True = result_is_ok(catalog.resources(found, "pinned")) == readable
  Nil
}

fn result_is_ok(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> True
    Error(_) -> False
  }
}
