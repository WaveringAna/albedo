import albedo_bytes/scalars
import albedo_sdk/extension
import albedo_sdk/local_command.{type Runner}
import albedo_sdk/location
import albedo_sdk/worktree
import gleam/bool
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const git_suffix = "/.git"

pub fn extension() -> extension.Extension {
  extension.Extension(
    "git",
    "Git worktrees for isolated parallel work.",
    [],
    [extension.WorktreePlugin(provider())],
    extension.no_initialise,
    tables: [],
    uses: [],
  )
}

pub fn provider() -> worktree.Provider {
  worktree.Provider(
    kind: "git",
    detect: detect,
    create: create,
    list: list_worktrees,
    remove: remove,
    adopt: Some(adopt),
  )
}

/// The `.git` this made is removed again when a step fails, so a folder is
/// either a repository with a commit or as it was.
fn adopt(run: Runner, dir: String) -> Result(Nil, String) {
  let dot_git = worktree.join_path(dir, ".git")
  use <- bool.guard(
    worktree.is_dir(dot_git) || worktree.is_file(dot_git),
    Error(dir <> " already has a .git"),
  )
  let step = fn(args) { worktree.exec(run, "git", args, dir, 120_000) }
  let made = {
    use _ <- result.try(step(["init", "-q"]))
    use _ <- result.try(step(["add", "-A"]))
    // Git records a repository inside the folder as a bare link, so a
    // worktree would lack its files. It has no entry in .gitmodules, which
    // makes this fail.
    use _ <- result.try(case step(["submodule", "status"]) {
      Ok("") -> Ok(Nil)
      _ -> Error("it holds other repositories, so choose one of them")
    })
    // A person without a git identity still gets the commit.
    let identity = case step(["config", "user.email"]) {
      Ok(_) -> []
      Error(_) -> [
        "-c",
        "user.name=albedo",
        "-c",
        "user.email=albedo@localhost",
      ]
    }
    step(
      list.append(identity, [
        "commit",
        "-q",
        "--allow-empty",
        "--no-verify",
        "--no-gpg-sign",
        "-m",
        "Start tracking this folder",
      ]),
    )
  }
  case made {
    Ok(_) -> Ok(Nil)
    Error(error) -> {
      let _removed = worktree.delete_tree(dot_git)
      Error("could not make a git repository of " <> dir <> ": " <> error)
    }
  }
}

fn detect(run: Runner, dir: String) -> Option(worktree.Repo) {
  let start = location.normalise_absolute_path(dir)
  use checkout <- option.map(
    worktree.find_checkout(start, fn(dir) {
      let dot_git = worktree.join_path(dir, ".git")
      worktree.is_dir(dot_git) || worktree.is_file(dot_git)
    }),
  )
  worktree.Repo(
    kind: "git",
    root: main_root(run, checkout),
    checkout: checkout,
    subdir: worktree.relative_subdir(checkout, start),
  )
}

fn main_root(run: Runner, checkout: String) -> String {
  git(
    run,
    ["rev-parse", "--path-format=absolute", "--git-common-dir"],
    checkout,
  )
  |> result.map(string.trim)
  |> result.try(fn(common) {
    worktree.strip_suffix(common, git_suffix) |> option.to_result("")
  })
  |> result.unwrap(checkout)
}

fn git(run: Runner, args: List(String), cwd: String) -> Result(String, String) {
  worktree.exec(run, "git", ["--no-optional-locks", ..args], cwd, 10_000)
}

fn safe_ref(value: String) -> Result(String, String) {
  case value {
    "-" <> _ -> Error("git ref or revision cannot start with '-': " <> value)
    _ -> Ok(value)
  }
}

fn create(
  run: Runner,
  repo: worktree.Repo,
  spec: worktree.CreateSpec,
) -> Result(#(Option(String), Option(String)), String) {
  use branch <- result.try(case worktree.present(spec.branch) {
    Some(name) -> safe_ref(name) |> result.map(Some)
    None -> Ok(None)
  })
  use revision <- result.try(case worktree.present(spec.revision) {
    Some(rev) -> safe_ref(rev) |> result.map(fn(clean) { [clean] })
    None -> Ok([])
  })
  let args = case branch, revision {
    Some(name), [] ->
      case
        git(
          run,
          ["show-ref", "--verify", "--quiet", "--", "refs/heads/" <> name],
          repo.checkout,
        )
      {
        Ok(_) -> ["worktree", "add", "--", spec.path, name]
        Error(_) -> ["worktree", "add", "-b", name, "--", spec.path]
      }
    Some(name), _ -> [
      "worktree",
      "add",
      "-b",
      name,
      "--",
      spec.path,
      ..revision
    ]
    None, _ -> ["worktree", "add", "--detach", "--", spec.path, ..revision]
  }
  use _ <- result.try(worktree.exec(run, "git", args, repo.checkout, 30_000))
  let head =
    git(run, ["rev-parse", "--short", "HEAD", "--"], spec.path)
    |> option.from_result
  Ok(#(worktree.present(head), branch))
}

fn list_worktrees(
  run: Runner,
  repo: worktree.Repo,
) -> Result(List(worktree.VcsEntry), String) {
  git(run, ["worktree", "list", "--porcelain", "-z"], repo.root)
  |> result.map(fn(output) {
    string.split(output, "\u{0}")
    |> split_blocks([], [])
    |> list.index_map(fn(block, index) { entry(repo, block, index) })
    |> option.values
  })
}

fn split_blocks(
  fields: List(String),
  current: List(String),
  blocks: List(List(String)),
) -> List(List(String)) {
  case fields {
    [] ->
      case current {
        [] -> list.reverse(blocks)
        _ -> list.reverse([list.reverse(current), ..blocks])
      }
    ["", ..rest] -> split_blocks(rest, current, blocks)
    [field, ..rest] ->
      case string.starts_with(field, "worktree "), current {
        True, [_, ..] ->
          split_blocks(rest, [field], [list.reverse(current), ..blocks])
        _, _ -> split_blocks(rest, [field, ..current], blocks)
      }
  }
}

fn field(block: List(String), key: String) -> Option(String) {
  list.find_map(block, fn(line) {
    case string.split_once(line, " ") {
      Ok(#(name, value)) if name == key -> Ok(value)
      _ -> Error(Nil)
    }
  })
  |> option.from_result
}

/// git lists the main worktree first.
fn entry(
  repo: worktree.Repo,
  block: List(String),
  index: Int,
) -> Option(worktree.VcsEntry) {
  use path <- option.map(field(block, "worktree"))
  let name = case index == 0 || path == repo.root {
    True -> "default"
    False -> string.split(path, "/") |> list.last |> result.unwrap(path)
  }
  worktree.VcsEntry(
    name: name,
    path: Some(path),
    revision: field(block, "HEAD") |> option.map(scalars.take(_, 8)),
    branch: field(block, "branch")
      |> option.map(fn(ref) {
        case ref {
          "refs/heads/" <> name -> name
          _ -> ref
        }
      }),
  )
}

fn remove(
  run: Runner,
  repo: worktree.Repo,
  _name: String,
  path: String,
  force: Bool,
) -> Result(Nil, worktree.RemoveError) {
  // git removes by path, so the path is always the checkout it names.
  {
    use <- bool.guard(
      !worktree.is_dir(path),
      git(run, ["worktree", "prune"], repo.root) |> result.replace(Nil),
    )
    use _ <- result.try(case force {
      True -> Ok(Nil)
      False -> guard_detached_commits(run, path)
    })
    let args = case force {
      True -> ["worktree", "remove", "--force", "--", path]
      False -> ["worktree", "remove", "--", path]
    }
    worktree.exec(run, "git", args, repo.root, 15_000) |> result.replace(Nil)
  }
  |> result.map_error(worktree.Unclean)
}

/// git worktree remove silently drops commits that only a detached HEAD points at.
fn guard_detached_commits(run: Runner, path: String) -> Result(Nil, String) {
  let contained =
    git(
      run,
      [
        "for-each-ref",
        "--contains",
        "HEAD",
        "--format=%(refname)",
        "--",
        "refs/heads",
        "refs/tags",
      ],
      path,
    )
  case contained {
    Ok(refs) ->
      case string.trim(refs) {
        "" ->
          Error(
            "worktree has unmerged detached commits at HEAD; create a branch or merge them, or pass force=True",
          )
        _ -> Ok(Nil)
      }
    Error(reason) ->
      Error("could not verify branch containment for worktree HEAD: " <> reason)
  }
}
