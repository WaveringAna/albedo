//// Rebuildable outputs in agent-created Git checkouts. Never remove a
//// checkout, run a project's clean command, or infer ownership from its name.

import albedo/generated/sql/workspace/worktree_sql as sql
import albedo/workspace/local_run
import albedo/workspace/worktree/cache_files as cache
import albedo_env
import albedo_file
import albedo_file/info
import albedo_sdk/worktree as wt
import gleam/bool
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string

pub type Report {
  Report(id: String, bytes: Int, directories: Int)
}

type Output {
  Output(path: String, root: String, kind: cache.Kind)
}

pub fn collect(
  home: String,
  candidates: fn(String) -> Result(List(sql.CacheRow), String),
  idle: fn(String) -> Bool,
  apply: Bool,
  cutoff: Int,
) -> Result(List(Report), String) {
  use rows <- result.try(candidates(""))
  list.try_map(rows, fn(row) {
    let empty = Report(row.id, 0, 0)
    use <- bool.guard(!idle(row.session) || !owned(home, row), Ok(empty))
    let current = fn() {
      use fresh <- result.map(candidates(row.id))
      list.contains(fresh, row) && idle(row.session)
    }
    list.try_fold(discover(row), empty, fn(report, unit) {
      case inspect(unit, row.device, cutoff) {
        Error(_) -> Ok(report)
        Ok(#(identity, snapshot)) -> {
          use _ <- result.try(case apply {
            False -> Ok(Nil)
            True ->
              reclaim(home, row, unit, identity, snapshot, current, cutoff)
          })
          Ok(Report(
            row.id,
            report.bytes + cache.bytes(snapshot),
            report.directories + 1,
          ))
        }
      }
    })
  })
}

fn inspect(
  unit: Output,
  device: Int,
  cutoff: Int,
) -> Result(#(wt.Identity, cache.Snapshot), Nil) {
  case wt.dir_identity(unit.path) {
    Ok(Some(id)) if id.major == device -> {
      use files <- result.map(cache.inspect(
        unit.path,
        unit.path,
        unit.kind,
        device,
        cutoff,
      ))
      #(id, files)
    }
    _ -> Error(Nil)
  }
}

// The rename is the handoff. A build starting afterwards gets a different
// directory. Recheck the original Git paths, the actual files under the
// private name and the current occupant before authorizing any unlink.
fn reclaim(
  home: String,
  row: sql.CacheRow,
  unit: Output,
  identity: wt.Identity,
  snapshot: cache.Snapshot,
  current: fn() -> Result(Bool, String),
  cutoff: Int,
) -> Result(Nil, String) {
  let changed = Error("worktree or cache changed: " <> unit.path)
  use available <- result.try(current())
  use <- bool.guard(!available || !eligible(row, unit), changed)
  use held <- wt.remove_verified(unit.path, identity)
  use <- bool.guard(
    cache.inspect(held, unit.path, unit.kind, row.device, cutoff)
      != Ok(snapshot),
    changed,
  )
  use <- bool.guard(!owned(home, row), changed)
  use still_idle <- result.try(current())
  use <- bool.guard(
    !still_idle
      || !eligible(row, unit)
      || wt.dir_identity(unit.path) != Ok(None)
      || wt.dir_identity(held) != Ok(Some(identity)),
    changed,
  )
  cache.clear(held, snapshot)
}

fn eligible(row: sql.CacheRow, unit: Output) -> Bool {
  let parent = albedo_file.dirname(unit.path)
  let relative = wt.relative_subdir(row.path, parent)
  let root = unit.root
  let prefix =
    string.drop_end(root, string.code_unit_size(albedo_file.basename(root)))
  let manifest =
    prefix
    <> case unit.kind {
      cache.Gleam -> "gleam.toml"
      _ -> "Cargo.toml"
    }
  directories(row.path, string.split(relative, "/"))
  && regular(row.path <> "/" <> manifest)
  && { unit.kind == cache.Gleam || tagged(row.path <> "/" <> root) }
  && git(row.path, ["check-ignore", "--", root]) == Ok(root <> "\n")
  && git(row.path, [
    "--literal-pathspecs",
    "ls-files",
    "-z",
    "--",
    manifest,
    root,
  ])
  == Ok(manifest <> "\u{0000}")
}

fn git(dir: String, args: List(String)) -> Result(String, String) {
  wt.exec(
    local_run.run,
    "git",
    ["--no-optional-locks", "-c", "core.fsmonitor=false", ..args],
    dir,
    15_000,
  )
}

fn owned(home: String, row: sql.CacheRow) -> Bool {
  let root = albedo_file.join(home, "wt")
  let parts = string.split(row.id, "/")
  use <- bool.guard(
    list.length(parts) != 2 || !safe(parts) || row.path != root <> "/" <> row.id,
    False,
  )
  use <- bool.guard(
    !directories(root, parts) || wt.same_dir(row.path, row.repo),
    False,
  )
  case wt.dir_identity(row.path) {
    Ok(Some(id)) if id.major == row.device && id.inode == row.inode -> {
      let args = ["rev-parse", "--path-format=absolute", "--git-common-dir"]
      case
        git(row.repo, args),
        git(row.path, args),
        git(row.path, ["rev-parse", "--show-toplevel"])
      {
        Ok(repo), Ok(common), Ok(top) ->
          wt.same_dir(string.trim_end(repo), string.trim_end(common))
          && wt.same_dir(string.trim_end(top), row.path)
          && wt.is_file(row.path <> "/.git")
        _, _, _ -> False
      }
    }
    _ -> False
  }
}

fn safe(parts: List(String)) -> Bool {
  list.all(parts, fn(p) {
    p != ""
    && p != ".."
    && p != "."
    && p != ".git"
    && !string.starts_with(p, ":")
    && !string.contains(p, "\n")
  })
}

fn directories(root: String, parts: List(String)) -> Bool {
  case parts {
    [] -> True
    [name, ..rest] -> {
      let path = root <> "/" <> name
      case wt.dir_identity(path) {
        Ok(Some(_)) -> directories(path, rest)
        _ -> False
      }
    }
  }
}

fn discover(row: sql.CacheRow) -> List(Output) {
  let dir = row.path
  let files =
    git(dir, [
      "ls-files",
      "-z",
      "--",
      "gleam.toml",
      "*/gleam.toml",
      "Cargo.toml",
      "*/Cargo.toml",
    ])
  let roots =
    files
    |> result.unwrap("")
    |> string.split("\u{0000}")
    |> list.filter_map(fn(manifest) {
      let parts = string.split(manifest, "/") |> list.reverse
      use <- bool.guard(
        !safe(parts) || !regular(dir <> "/" <> manifest),
        Error(Nil),
      )
      case parts {
        [file, ..parents] -> {
          let prefix = case parents {
            [] -> ""
            _ -> string.join(list.reverse(parents), "/") <> "/"
          }
          let cache = case file {
            "gleam.toml" -> "build"
            _ -> "target"
          }
          let path = prefix <> cache
          use <- bool.guard(
            !directories(dir, string.split(path, "/")),
            Error(Nil),
          )
          Ok(path)
        }
        [] -> Error(Nil)
      }
    })
    |> list.unique
  use <- bool.guard(roots == [], [])
  let ignored =
    git(dir, ["check-ignore", "--", ..roots])
    |> result.unwrap("")
    |> string.split("\n")
  let allowed = list.filter(roots, fn(p) { list.contains(ignored, p) })
  use <- bool.guard(
    allowed == []
      || git(dir, ["--literal-pathspecs", "ls-files", "--", ..allowed])
      != Ok(""),
    [],
  )
  list.flat_map(allowed, fn(relative) {
    let path = dir <> "/" <> relative
    case string.ends_with("/" <> relative, "/target") {
      True -> cargo(path, relative)
      False -> gleam_outputs(path, relative)
    }
  })
}

fn regular(path: String) -> Bool {
  case info.read_link(path) {
    Ok(found) -> found.kind == info.Regular
    _ -> False
  }
}

fn tagged(path: String) -> Bool {
  let tag = path <> "/CACHEDIR.TAG"
  let signature = "Signature: 8a477f597d28d172789f06886806bc55"
  regular(tag)
  && albedo_file.read_prefix(tag, string.code_unit_size(signature))
  == Ok(<<signature:utf8>>)
}

fn cargo(path: String, root: String) -> List(Output) {
  use <- bool.guard(!tagged(path), [])
  list.flat_map(["debug", "release"], fn(profile) {
    use <- bool.guard(!directories(path, [profile]), [])
    let dir = path <> "/" <> profile
    let incremental = dir <> "/incremental"
    let sessions =
      children(incremental)
      |> list.flat_map(fn(crate) {
        children(crate)
        |> list.filter_map(fn(session) {
          let name = albedo_file.basename(session)
          use <- bool.guard(
            !string.starts_with(name, "s-")
              || string.ends_with(name, "-working"),
            Error(Nil),
          )
          Ok(Output(session, root, cache.Incremental))
        })
      })
    [Output(dir <> "/deps", root, cache.Dependencies), ..sessions]
  })
}

fn children(dir: String) -> List(String) {
  case wt.dir_identity(dir) {
    Ok(Some(_)) ->
      info.list_strict(dir)
      |> result.unwrap([])
      |> list.filter_map(fn(name) {
        use <- bool.guard(
          string.starts_with(name, ".") || !directories(dir, [name]),
          Error(Nil),
        )
        Ok(dir <> "/" <> name)
      })
    _ -> []
  }
}

fn gleam_outputs(path: String, root: String) -> List(Output) {
  list.flat_map(["dev", "prod"], fn(mode) {
    use <- bool.guard(!directories(path, [mode]), [])
    children(path <> "/" <> mode <> "/erlang")
    |> list.map(fn(package) {
      Output(package <> "/_gleam_artefacts", root, cache.Gleam)
    })
  })
}

/// Check pressure hourly when there are eligible worktrees. Never bypass
/// the one-hour grace period. Zero disables automatic collection.
pub fn automatic(home: String, daily: Bool) -> Bool {
  let budget = case albedo_env.lookup("ALBEDO_WORKTREE_BUDGET_GIB") {
    Some(raw) -> int.parse(raw) |> result.unwrap(10)
    None -> 10
  }
  budget > 0 && { daily || pressure(home, budget) }
}

fn pressure(home: String, budget: Int) -> Bool {
  let used = case wt.exec(local_run.run, "du", ["-sk", "wt"], home, 30_000) {
    Ok(text) ->
      text
      |> string.split("\t")
      |> list.first
      |> result.try(int.parse)
      |> result.unwrap(0)
    Error(_) -> 0
  }
  use <- bool.guard(used >= budget * 1_048_576, True)
  case wt.exec(local_run.run, "df", ["-Pk", "."], home, 5000) {
    Ok(text) -> {
      let fields =
        string.trim(text)
        |> string.split("\n")
        |> list.last
        |> result.unwrap("")
        |> string.split(" ")
        |> list.filter(fn(word) { word != "" })
      case fields {
        [_, _, _, available, ..] ->
          int.parse(available) |> result.unwrap(5_242_880) < 5_242_880
        _ -> False
      }
    }
    Error(_) -> False
  }
}
