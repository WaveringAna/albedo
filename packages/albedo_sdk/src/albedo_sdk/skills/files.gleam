//// Agent Skills on disk: discovery under the workspace, home, and built-in
//// roots, the inputs that tell whether any of them changed, and the reads a
//// selected skill makes once a session has chosen it. `catalog` owns the
//// policy that turns these into catalogs and prompts.
////
//// Paths are resolved one component at a time, following symbolic links,
//// so a skill is identified by where its files really are.

import albedo_bytes/digest
import albedo_bytes/term_codec
import albedo_file
import albedo_file/info as file_info
import albedo_sdk/file_fingerprint
import albedo_sdk/skills/frontmatter
import albedo_sdk/skills/paths
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/erlang/atom.{type Atom}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const max_skills = 128

const max_diagnostics = 64

const max_skill_bytes = 1_048_576

const max_resource_bytes = 16_777_216

const max_resources = 512

const max_resource_entries = 2048

const max_resource_depth = 16

const max_read_bytes = 65_536

pub type Candidate {
  Candidate(
    id: String,
    name: Option(String),
    description: Option(String),
    source: String,
    resolved_source: Option(String),
    valid: Bool,
    diagnostic: Option(String),
    eligible: Bool,
    shadowed_by: Option(String),
    requirements: List(String),
  )
}

/// Every candidate, the diagnostics, whether the discovery limit cut it
/// short, and a fingerprint of all of it and of the files behind it.
pub type Discovery {
  Discovery(
    candidates: List(Candidate),
    diagnostics: List(String),
    truncated: Bool,
    fingerprint: String,
  )
}

/// A skill eligible for a session: the winner for its name.
pub type Selected {
  Selected(
    name: String,
    description: String,
    source: String,
    resolved_directory: String,
    resolved_source: String,
    selection_identity: String,
    requirements: List(String),
  )
}

/// The skills a session may use, the diagnostics, and how many candidates
/// discovery found.
pub type Selection {
  Selection(skills: List(Selected), diagnostics: List(String), count: Int)
}

/// A selected skill as the session recorded it, checked again before each
/// read.
pub type Recorded {
  Recorded(
    name: String,
    description: String,
    source: String,
    directory: String,
    instruction: String,
    identity: String,
    requirements: List(String),
  )
}

pub type Page {
  Page(
    encoding: String,
    content: String,
    next_offset: Int,
    truncated: Bool,
    size: Int,
    path: String,
  )
}

/// Where the skills shipped with albedo are; `""` disables them.
pub fn builtin_root(priv_skills: Option(String)) -> String {
  option.unwrap(priv_skills, "")
}

// ---------------------------------------------------------------------------
// Discovery

/// Every candidate under the roots. Built-in skills rank below every
/// workspace and user skill, so a same-named skill replaces a built-in one
/// silently instead of reporting a duplicate.
pub fn discover(
  workspace: String,
  home: String,
  builtin: String,
) -> Result(Discovery, String) {
  use <- paths.with_link_memo
  let #(candidates, diagnostics, limited) = scan(workspace, home, builtin)
  let fingerprints =
    list.map(candidates, fn(candidate) { bounded_fingerprint(candidate.source) })
  let fingerprint =
    term_codec.encode(#(candidates, diagnostics, limited, fingerprints))
    |> digest.sha256
    |> bit_array.base16_encode
  Ok(Discovery(candidates, diagnostics, limited, fingerprint))
}

/// The skills a session may use: each name's winner, sorted by name.
pub fn select(
  workspace: String,
  home: String,
  builtin: String,
) -> Result(Selection, String) {
  use <- paths.with_link_memo
  let #(candidates, diagnostics, _) = scan(workspace, home, builtin)
  let collected =
    list.try_fold(candidates, [], fn(acc, candidate) {
      case candidate {
        Candidate(
          name: Some(name),
          description: Some(description),
          resolved_source: Some(resolved),
          valid: True,
          eligible: True,
          ..,
        ) ->
          selected(
            name,
            description,
            candidate.source,
            resolved,
            candidate.requirements,
          )
          |> result.map(fn(skill) { [skill, ..acc] })
        _ -> Ok(acc)
      }
    })
  use skills <- result.try(
    collected
    |> result.replace_error(
      "skill catalog changed during discovery; retry loading skills",
    ),
  )
  let sorted =
    list.sort(skills, fn(left, right) { string.compare(left.name, right.name) })
  Ok(Selection(sorted, diagnostics, list.length(candidates)))
}

/// A skill's resolved directory and selection identity. Either lookup
/// failing means the files moved during discovery.
fn selected(
  name: String,
  description: String,
  source: String,
  resolved: String,
  requirements: List(String),
) -> Result(Selected, Nil) {
  use directory <- result.try(
    paths.realpath(albedo_file.dirname(source)) |> result.replace_error(Nil),
  )
  use identity <- result.map(selection_identity(directory, resolved))
  Selected(
    name,
    description,
    source,
    directory,
    resolved,
    identity,
    requirements,
  )
}

type Scanned =
  #(List(Candidate), List(String), Bool)

/// The winner of each name so far: its candidate id and its `SKILL.md`.
type Winners =
  Dict(String, #(String, String))

type Pass {
  Pass(
    winners: Winners,
    candidates: List(Candidate),
    diagnostics: List(String),
    count: Int,
    limited: Bool,
    /// The resolved roots already scanned. A workspace that is the home
    /// directory names the home roots a second time, and scanning one again
    /// would report every skill in it as a duplicate of itself.
    scanned: List(String),
  )
}

fn scan(workspace: String, home: String, builtin: String) -> Scanned {
  let user =
    scan_roots(roots(workspace, home), Pass(dict.new(), [], [], 0, False, []))
  let shipped =
    scan_roots(
      builtin_roots(builtin),
      Pass(
        dict.new(),
        [],
        user.diagnostics,
        user.count,
        user.limited,
        user.scanned,
      ),
    )
  let winners = dict.merge(shipped.winners, user.winners)
  let candidates =
    list.append(list.reverse(user.candidates), list.reverse(shipped.candidates))
    |> unique
    |> list.map(with_precedence(_, winners))
  let diagnostics = case shipped.limited {
    True -> [
      "skill discovery limit reached; remaining entries ignored",
      ..shipped.diagnostics
    ]
    False -> shipped.diagnostics
  }
  #(candidates, limit_diagnostics(list.reverse(diagnostics)), shipped.limited)
}

/// The first candidate of each id.
fn unique(candidates: List(Candidate)) -> List(Candidate) {
  let #(kept, _) =
    list.fold(candidates, #([], dict.new()), fn(state, candidate) {
      let #(kept, seen) = state
      case dict.has_key(seen, candidate.id) {
        True -> state
        False -> #([candidate, ..kept], dict.insert(seen, candidate.id, Nil))
      }
    })
  list.reverse(kept)
}

fn with_precedence(candidate: Candidate, winners: Winners) -> Candidate {
  case candidate {
    Candidate(name: Some(name), valid: True, ..) ->
      case dict.get(winners, name) {
        Ok(#(winner, _)) -> {
          let shadowed_by = case candidate.id == winner {
            True -> None
            False -> Some(winner)
          }
          Candidate(..candidate, eligible: candidate.id == winner, shadowed_by:)
        }
        Error(Nil) -> candidate
      }
    _ -> candidate
  }
}

/// An empty workspace has no project skills here: it is on another host. An
/// empty home has no user skills.
fn roots(workspace: String, home: String) -> List(String) {
  let under = fn(base) {
    case base {
      "" -> []
      _ -> [
        albedo_file.join_all([base, ".albedo", "skills"]),
        albedo_file.join_all([base, ".agents", "skills"]),
      ]
    }
  }
  list.append(under(workspace), under(home))
}

fn builtin_roots(builtin: String) -> List(String) {
  case builtin {
    "" -> []
    root -> [root]
  }
}

fn scan_roots(roots: List(String), pass: Pass) -> Pass {
  case roots {
    [] -> pass
    [_, ..rest] if pass.count >= max_skills ->
      scan_roots(rest, Pass(..pass, limited: True))
    [root, ..rest] ->
      case root_entries(root) {
        RootEntries(resolved, lexical, entries) ->
          case list.contains(pass.scanned, resolved) {
            True -> scan_roots(rest, pass)
            False ->
              scan_roots(
                rest,
                scan_entries(
                  entries,
                  lexical,
                  Pass(..pass, scanned: [resolved, ..pass.scanned]),
                ),
              )
          }
        RootFailed(message) ->
          scan_roots(
            rest,
            Pass(..pass, diagnostics: [
              diagnostic(root, message),
              ..pass.diagnostics
            ]),
          )
        RootMissing -> scan_roots(rest, pass)
      }
  }
}

type RootListing {
  /// The root with its links resolved, the root as given made absolute, and
  /// its sorted entries.
  RootEntries(resolved: String, lexical: String, entries: List(String))
  /// A root that exists but cannot be listed, and why.
  RootFailed(message: String)
  /// No root at all, which is not worth a diagnostic.
  RootMissing
}

fn root_entries(root: String) -> RootListing {
  case paths.realpath(root) {
    Ok(resolved) ->
      case file_info.list(resolved) {
        Ok(entries) ->
          RootEntries(
            resolved,
            albedo_file.absolute(root),
            list.sort(entries, string.compare),
          )
        Error(file_info.Missing) -> RootMissing
        Error(file_info.Unreadable(reason)) ->
          case atom.to_string(reason) {
            "enotdir" -> RootFailed("is not a directory")
            _ -> RootFailed("cannot be listed")
          }
      }
    Error(reason) ->
      case reason == atom.create("enoent") {
        True -> RootMissing
        False -> RootFailed("cannot be resolved")
      }
  }
}

fn scan_entries(entries: List(String), root: String, pass: Pass) -> Pass {
  case entries {
    [] -> pass
    _ if pass.count >= max_skills -> Pass(..pass, limited: True)
    [entry, ..rest] -> scan_entries(rest, root, scan_entry(root, entry, pass))
  }
}

fn scan_entry(root: String, entry: String, pass: Pass) -> Pass {
  let path = albedo_file.join_all([root, entry])
  let source = albedo_file.join_all([path, "SKILL.md"])
  let id = "skills:" <> source
  case candidate(path, entry) {
    Skip -> pass
    Invalid(message) ->
      Pass(
        ..pass,
        candidates: [
          Candidate(
            id,
            None,
            None,
            source,
            None,
            False,
            Some(message),
            False,
            None,
            [],
          ),
          ..pass.candidates
        ],
        diagnostics: [diagnostic(path, message), ..pass.diagnostics],
        count: pass.count + 1,
      )
    Found(name, description, skill_file, requirements) ->
      record_found_skill(
        pass,
        id,
        source,
        name,
        description,
        skill_file,
        requirements,
      )
  }
}

fn record_found_skill(
  pass: Pass,
  id: String,
  source: String,
  name: String,
  description: String,
  skill_file: String,
  requirements: List(String),
) -> Pass {
  let found =
    Candidate(
      id,
      Some(name),
      Some(description),
      source,
      Some(skill_file),
      True,
      None,
      False,
      None,
      requirements,
    )
  let #(winners, diagnostics) = case dict.get(pass.winners, name) {
    Error(Nil) -> #(
      dict.insert(pass.winners, name, #(id, skill_file)),
      pass.diagnostics,
    )
    Ok(#(_, winner)) -> #(pass.winners, [
      diagnostic(
        skill_file,
        "duplicate skill " <> name <> " ignored; using " <> winner,
      ),
      ..pass.diagnostics
    ])
  }
  Pass(
    ..pass,
    winners:,
    candidates: [found, ..pass.candidates],
    diagnostics:,
    count: pass.count + 1,
  )
}

type Entry {
  /// Not a skill directory at all.
  Skip
  /// A skill directory whose `SKILL.md` is unusable, and why.
  Invalid(message: String)
  /// A skill: its frontmatter name and description, and its resolved
  /// `SKILL.md`.
  Found(
    name: String,
    description: String,
    skill_file: String,
    requirements: List(String),
  )
}

fn candidate(path: String, entry: String) -> Entry {
  case paths.link_info(path) {
    Ok(file_info.Info(kind: file_info.Directory, ..))
    | Ok(file_info.Info(kind: file_info.Symlink, ..)) ->
      case paths.realpath(path) {
        Ok(directory) ->
          case file_info.read(directory) {
            Ok(file_info.Info(kind: file_info.Directory, ..)) ->
              parse_skill(albedo_file.join_all([directory, "SKILL.md"]), entry)
            _ -> Skip
          }
        Error(_) -> Invalid("skill directory cannot be resolved")
      }
    Ok(_) -> Skip
    Error(_) -> Invalid("cannot be inspected")
  }
}

fn parse_skill(path: String, entry: String) -> Entry {
  case paths.realpath(path) {
    Ok(skill_file) ->
      case file_info.read(skill_file) {
        Ok(file_info.Info(kind: file_info.Regular, size:, ..))
          if size > max_skill_bytes
        -> Invalid("SKILL.md exceeds 1048576 bytes")
        Ok(file_info.Info(kind: file_info.Regular, ..)) ->
          case frontmatter.read(skill_file, entry) {
            Ok(#(name, description, requirements)) if name == entry ->
              Found(name, description, skill_file, requirements)
            Ok(_) -> Invalid("frontmatter name must match directory name")
            Error(message) -> Invalid(message)
          }
        Ok(_) -> Invalid("SKILL.md is not a regular file")
        Error(_) -> Invalid("SKILL.md cannot be inspected")
      }
    Error(reason) ->
      case reason == atom.create("enoent") {
        True -> Invalid("missing SKILL.md")
        False -> Invalid("SKILL.md cannot be resolved")
      }
  }
}

// ---------------------------------------------------------------------------
// Change detection

/// What the runtime compares to tell whether any skill changed, without
/// parsing YAML or building candidates. Contents are hashed as well as
/// identities, so a same-length edit in place still shows.
pub opaque type Inputs {
  Inputs(sources: List(Source))
}

type Source {
  /// A root or directory past the discovery limit.
  Limited(path: String)
  /// A root that could not be listed or is missing.
  UnlistedRoot(path: String, listing: RootListing)
  /// A skill directory and what its `SKILL.md` looked like.
  SkillDirectory(path: String, fingerprint: Fingerprint)
  /// An entry that could not be inspected.
  Uninspected(path: String, reason: Atom)
}

pub fn inputs(workspace: String, home: String, builtin: String) -> Inputs {
  use <- paths.with_link_memo
  let #(sources, _) =
    input_roots(
      list.append(roots(workspace, home), builtin_roots(builtin)),
      [],
      [],
      0,
    )
  Inputs(sources)
}

/// Walks the roots as `scan_roots` does, skipping a root that resolves to
/// one already walked.
fn input_roots(
  roots: List(String),
  scanned: List(String),
  sources: List(Source),
  count: Int,
) -> #(List(Source), Int) {
  case roots {
    [] -> #(list.reverse(sources), count)
    [root, ..rest] if count >= max_skills ->
      input_roots(rest, scanned, [Limited(root), ..sources], count)
    [root, ..rest] ->
      case root_entries(root) {
        RootEntries(resolved, lexical, entries) ->
          case list.contains(scanned, resolved) {
            True -> input_roots(rest, scanned, sources, count)
            False -> {
              let #(sources, count) =
                input_entries(entries, lexical, sources, count)
              input_roots(rest, [resolved, ..scanned], sources, count)
            }
          }
        listing ->
          input_roots(
            rest,
            scanned,
            [UnlistedRoot(root, listing), ..sources],
            count,
          )
      }
  }
}

fn input_entries(
  entries: List(String),
  root: String,
  sources: List(Source),
  count: Int,
) -> #(List(Source), Int) {
  case entries {
    [] -> #(sources, count)
    _ if count >= max_skills -> #([Limited(root), ..sources], count)
    [entry, ..rest] -> {
      let #(sources, count) =
        input_entry(albedo_file.join_all([root, entry]), sources, count)
      input_entries(rest, root, sources, count)
    }
  }
}

fn input_entry(
  path: String,
  sources: List(Source),
  count: Int,
) -> #(List(Source), Int) {
  case paths.link_info(path) {
    Ok(file_info.Info(kind: file_info.Directory, ..))
    | Ok(file_info.Info(kind: file_info.Symlink, ..)) ->
      case file_info.read(path) {
        Ok(file_info.Info(kind: file_info.Directory, ..)) -> {
          let fingerprint =
            bounded_fingerprint(albedo_file.join_all([path, "SKILL.md"]))
          #([SkillDirectory(path, fingerprint), ..sources], count + 1)
        }
        Ok(_) -> #(sources, count)
        Error(reason) -> #(
          [Uninspected(path, file_info.reason(reason)), ..sources],
          count + 1,
        )
      }
    Ok(_) -> #(sources, count)
    Error(reason) -> #(
      [Uninspected(path, file_info.reason(reason)), ..sources],
      count + 1,
    )
  }
}

/// Where a `SKILL.md` and its directory really are, their selection
/// identity, and the file's bounded contents hash.
type Fingerprint {
  Resolved(
    directory: Result(String, Atom),
    file: String,
    identity: Result(String, Nil),
    contents: file_fingerprint.Fingerprint,
  )
  Unresolved(directory: Result(String, Atom), reason: Atom)
}

fn bounded_fingerprint(path: String) -> Fingerprint {
  let directory = paths.realpath(albedo_file.dirname(path))
  case paths.realpath(path) {
    Ok(actual) -> {
      let identity = case directory {
        Ok(actual_directory) -> selection_identity(actual_directory, actual)
        Error(_) -> Error(Nil)
      }
      Resolved(
        directory,
        actual,
        identity,
        file_fingerprint.fingerprint(actual, max_skill_bytes),
      )
    }
    Error(reason) -> Unresolved(directory, reason)
  }
}

/// Which file system objects a selected skill's directory and `SKILL.md`
/// are: their inodes and devices. Content edits keep it, and replacing
/// either object changes it. Sessions keep it, so it hashes the same
/// external term as before.
fn selection_identity(
  directory: String,
  instruction: String,
) -> Result(String, Nil) {
  case file_info.read(directory), file_info.read(instruction) {
    Ok(directory), Ok(instruction) ->
      #(object(directory), object(instruction))
      |> term_codec.encode
      |> digest.sha256
      |> bit_array.base16_encode
      |> Ok
    _, _ -> Error(Nil)
  }
}

fn object(info: file_info.Info) -> #(Int, Int, Int) {
  #(info.inode, info.major_device, info.minor_device)
}

// ---------------------------------------------------------------------------
// A selected skill

/// The name, description, source, and instructions of a recorded skill.
pub fn activate(
  skill: Recorded,
) -> Result(#(String, String, String, String), String) {
  use #(canonical, _) <- result.try(check_selected(skill))
  case albedo_file.read_prefix(canonical, max_skill_bytes + 1) {
    Ok(instructions) ->
      case bit_array.byte_size(instructions) > max_skill_bytes {
        True -> Error("SKILL.md exceeds 1048576 bytes")
        False ->
          case bit_array.to_string(instructions) {
            Ok(text) -> Ok(#(skill.name, skill.description, skill.source, text))
            Error(Nil) -> Error("SKILL.md must be UTF-8 text")
          }
      }
    Error(_) -> Error("SKILL.md cannot be read")
  }
}

/// The files bundled with a recorded skill, sorted, whether the listing was
/// cut short, and its diagnostics.
pub fn list_resources(
  skill: Recorded,
) -> Result(#(List(String), Bool, List(String)), String) {
  use #(_, directory) <- result.try(check_selected(skill))
  let walk =
    walk_resources(directory, "", 0, Walk([], 0, [], 0, False), dict.new())
  Ok(#(
    list.sort(walk.files, string.compare),
    walk.truncated,
    limit_diagnostics(list.reverse(walk.diagnostics)),
  ))
}

/// One page of a recorded skill's bundled file.
pub fn read_resource(
  skill: Recorded,
  relative: String,
  offset: Int,
  limit: Int,
) -> Result(Page, String) {
  use <- bool.guard(
    when: offset < 0 || limit < 1 || limit > max_read_bytes,
    return: Error("offset must be nonnegative and limit must be 1..65536"),
  )
  use #(_, directory) <- result.try(check_selected(skill))
  read_selected_resource(directory, relative, offset, limit)
}

/// The resolved `SKILL.md` and directory of a recorded skill, once its
/// files are still the ones the session selected and its frontmatter still
/// says the same.
fn check_selected(skill: Recorded) -> Result(#(String, String), String) {
  case
    paths.realpath(albedo_file.dirname(skill.source)),
    paths.realpath(skill.source)
  {
    Ok(directory), Ok(canonical) -> {
      let same =
        directory == skill.directory
        && canonical == skill.instruction
        && selection_identity(directory, canonical) == Ok(skill.identity)
      use <- bool.guard(
        when: !same,
        return: Error(
          "selected skill identity changed; reload the skills extension",
        ),
      )
      check_selected_frontmatter(skill, directory, canonical)
    }
    _, _ -> Error("selected skill is unavailable; reload the skills extension")
  }
}

fn check_selected_frontmatter(
  skill: Recorded,
  directory: String,
  canonical: String,
) -> Result(#(String, String), String) {
  case file_info.read(canonical) {
    Ok(file_info.Info(kind: file_info.Regular, size:, ..))
      if size > max_skill_bytes
    -> Error("SKILL.md exceeds 1048576 bytes")
    Ok(file_info.Info(kind: file_info.Regular, ..)) ->
      case frontmatter.read(canonical, skill.name) {
        Ok(#(name, description, requirements))
          if name == skill.name
          && description == skill.description
          && requirements == skill.requirements
        -> Ok(#(canonical, directory))
        Ok(_) ->
          Error(
            "SKILL.md metadata changed since this session opened; reload the skills extension",
          )
        Error(message) -> Error(message)
      }
    _ -> Error("selected SKILL.md is unavailable")
  }
}

type Walk {
  Walk(
    files: List(String),
    file_count: Int,
    diagnostics: List(String),
    entries: Int,
    truncated: Bool,
  )
}

fn full(walk: Walk) -> Bool {
  walk.file_count >= max_resources || walk.entries >= max_resource_entries
}

/// `seen` holds the directories above this one, so a link back up is
/// skipped while the same directory reached twice by other paths is not.
fn walk_resources(
  directory: String,
  relative: String,
  depth: Int,
  walk: Walk,
  seen: Dict(String, Nil),
) -> Walk {
  case full(walk), depth > max_resource_depth, dict.has_key(seen, directory) {
    True, _, _ -> Walk(..walk, truncated: True)
    False, True, _ ->
      Walk(
        ..walk,
        diagnostics: ["resource depth limit reached", ..walk.diagnostics],
        truncated: True,
      )
    False, False, True ->
      Walk(..walk, diagnostics: [
        diagnostic(relative, "resource directory cycle skipped"),
        ..walk.diagnostics
      ])
    False, False, False ->
      case file_info.list(directory) {
        Ok(names) ->
          walk_entries(
            list.sort(names, string.compare),
            directory,
            relative,
            depth,
            walk,
            dict.insert(seen, directory, Nil),
          )
        Error(_) ->
          Walk(
            ..walk,
            diagnostics: [
              diagnostic(relative, "resource directory cannot be listed"),
              ..walk.diagnostics
            ],
            entries: walk.entries + 1,
          )
      }
  }
}

fn walk_entries(
  names: List(String),
  directory: String,
  relative: String,
  depth: Int,
  walk: Walk,
  seen: Dict(String, Nil),
) -> Walk {
  case names {
    [] -> walk
    [name, ..rest] -> {
      use <- bool.lazy_guard(when: full(walk), return: fn() {
        Walk(..walk, truncated: True)
      })
      let next_walk = walk_entry(directory, relative, name, depth, walk, seen)
      walk_entries(rest, directory, relative, depth, next_walk, seen)
    }
  }
}

fn walk_entry(
  directory: String,
  relative: String,
  name: String,
  depth: Int,
  walk: Walk,
  seen: Dict(String, Nil),
) -> Walk {
  let lexical = albedo_file.join_all([directory, name])
  let path = case relative {
    "" -> name
    _ -> albedo_file.join_all([relative, name])
  }
  let counted = Walk(..walk, entries: walk.entries + 1)
  case paths.realpath(lexical) {
    Ok(actual) ->
      case file_info.read(actual) {
        Ok(file_info.Info(kind: file_info.Directory, ..)) ->
          walk_resources(actual, path, depth + 1, counted, seen)
        Ok(file_info.Info(kind: file_info.Regular, size:, ..))
          if size <= max_resource_bytes
        ->
          Walk(
            ..counted,
            files: [path, ..walk.files],
            file_count: walk.file_count + 1,
          )
        Ok(file_info.Info(kind: file_info.Regular, ..)) ->
          Walk(..counted, diagnostics: [
            diagnostic(path, "resource exceeds 16777216 bytes"),
            ..walk.diagnostics
          ])
        _ -> counted
      }
    Error(_) ->
      Walk(..counted, diagnostics: [
        diagnostic(path, "resource cannot be resolved"),
        ..walk.diagnostics
      ])
  }
}

fn read_selected_resource(
  root: String,
  relative: String,
  offset: Int,
  limit: Int,
) -> Result(Page, String) {
  use <- bool.guard(
    when: !paths.valid_relative(relative),
    return: Error("resource must be a relative path without parent traversal"),
  )
  case paths.realpath(albedo_file.join_all([root, relative])) {
    Ok(actual) -> read_page(actual, offset, limit)
    Error(reason) ->
      case reason == atom.create("enoent") {
        True -> Error("resource does not exist")
        False -> Error("resource cannot be resolved")
      }
  }
}

fn read_page(path: String, offset: Int, limit: Int) -> Result(Page, String) {
  case file_info.read(path) {
    Ok(file_info.Info(kind: file_info.Regular, size:, ..))
      if size > max_resource_bytes
    -> Error("resource exceeds 16777216 bytes")
    Ok(file_info.Info(kind: file_info.Regular, size:, ..)) if offset > size ->
      Error("offset exceeds resource size")
    Ok(file_info.Info(kind: file_info.Regular, size:, ..)) ->
      case albedo_file.read_range(path, offset, limit) {
        Ok(chunk) -> {
          let next = offset + bit_array.byte_size(chunk)
          let #(encoding, content) = case bit_array.to_string(chunk) {
            Ok(text) -> #("utf-8", text)
            Error(Nil) -> #("base64", bit_array.base64_encode(chunk, True))
          }
          Ok(Page(encoding, content, next, next < size, size, path))
        }
        Error(_) -> Error("resource cannot be read")
      }
    Ok(_) -> Error("resource is not a regular file")
    Error(_) -> Error("resource cannot be inspected")
  }
}

// ---------------------------------------------------------------------------
// Text

fn diagnostic(path: String, message: String) -> String {
  path <> ": " <> message
}

fn limit_diagnostics(diagnostics: List(String)) -> List(String) {
  let count = list.length(diagnostics)
  case count <= max_diagnostics {
    True -> diagnostics
    False ->
      list.append(list.take(diagnostics, max_diagnostics - 1), [
        int.to_string(count - max_diagnostics + 1)
        <> " additional skill diagnostics omitted",
      ])
  }
}
