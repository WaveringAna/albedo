//// The host's worktree service (`sdk/worktree` is the contract): the
//// `worktrees` table, where checkouts go under albedo's home, how they are
//// named, which enabled provider claims a directory, which session occupies
//// a worktree, and removal with every extension following it. Providers
//// run their commands through `local_run`, which this module hands them.
////
//// Extensions reach it through the `worktrees` capability `capability`
//// builds per composition, and linked workspace groups read worktree
//// origins through `origins`. Session discovery stays here, with the
//// `observation/bus` edge that says which sessions are running.

import albedo/generated/sql/workspace/worktree_sql
import albedo/platform/bus/bus
import albedo/workspace/local_run
import albedo_bytes/digest
import albedo_bytes/scalars
import albedo_clock
import albedo_env
import albedo_file
import albedo_sdk/follow
import albedo_sdk/location
import albedo_sdk/settings
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/worktree.{
  type Provider, type Repo, type VcsEntry, type Worktree, CreateSpec, Repo,
  Worktree,
} as contract
import albedo_sqlite
import albedo_wire_router as router
import gleam/bit_array
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import sqlight

/// The `worktrees` capability over `providers`, the session's enabled
/// worktree providers in registry order. `remove` runs `followers`, every
/// declared extension's, quarantined ones included.
pub fn capability(
  providers: List(Provider),
  followers: List(follow.Follower),
) -> contract.Worktrees {
  contract.Worktrees(
    create: fn(ledger, request: contract.Request) {
      use chosen <- result.try(select_providers(providers, request.kind))
      create(
        ledger,
        chosen,
        followers,
        request.origin,
        request.name,
        request.revision,
        request.branch,
        request.created_by,
        None,
      )
    },
    create_for_agent: fn(ledger, origin, agent, created_by) {
      create_for_agent(ledger, providers, followers, origin, agent, created_by)
    },
    attach_session:,
    get: fn(ledger, cwd, target) { get(ledger, providers, cwd, target) },
    for_session:,
    list: fn(ledger, cwd, repo, all) { list(ledger, providers, cwd, repo, all) },
    remove: fn(ledger, cwd, target, force) {
      remove(ledger, providers, followers, cwd, target, force)
    },
    running_occupant:,
    for_sessions:,
  )
}

/// The providers of `kind`, matched without case, or every one when no
/// kind is given.
fn select_providers(
  providers: List(Provider),
  kind: Option(String),
) -> Result(List(Provider), String) {
  case kind |> option.map(string.trim) {
    Some(wanted) if wanted != "" ->
      case
        list.filter(providers, fn(provider) {
          string.lowercase(provider.kind) == string.lowercase(wanted)
        })
      {
        [] -> Error("no enabled worktree provider for kind: " <> wanted)
        chosen -> Ok(chosen)
      }
    _ -> Ok(providers)
  }
}

/// The worktree origin reads linked workspace groups take (`sdk/links`). A
/// read that fails, as before the table exists, answers as if no worktree
/// contained the workspace.
pub fn origins() -> contract.Origins {
  contract.Origins(origin: origin_in, made_from: made_from_in)
}

fn origin_in(db: sqlight.Connection, workspace: String) -> String {
  worktree_sql.origin_in(db: db, workspace: workspace)
  |> result.unwrap([])
  |> list.first
  |> result.unwrap(workspace)
}

fn made_from_in(db: sqlight.Connection, origin: String) -> List(String) {
  worktree_sql.made_from_in(db: db, origin: origin)
  |> result.unwrap([])
}

pub fn initialise(ledger: storage.Storage) -> Result(Nil, String) {
  storage.query(ledger, worktree_sql.create_worktrees)
}

const allowed_chars =
  "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"

fn valid_name(name: String) -> Result(String, String) {
  let trimmed = string.trim(name)
  let allowed = string.to_graphemes(allowed_chars)
  let length = scalars.length(trimmed)
  case
    trimmed != ""
    && length <= 48
    && !string.starts_with(trimmed, "-")
    && !string.starts_with(trimmed, ".")
    && list.all(string.to_graphemes(trimmed), list.contains(allowed, _))
  {
    True -> Ok(trimmed)
    False ->
      Error(
        "worktree name must be 1-48 characters of a-z, A-Z, 0-9, '-' or '_'",
      )
  }
}

fn repo_slug(repo_root: String) -> String {
  let normalized = location.normalise_absolute_path(repo_root)
  let base =
    string.split(normalized, "/")
    |> list.filter(fn(part) { part != "" })
    |> list.last
    |> result.unwrap("repo")
    |> sanitize_slug
  let hash = scalars.take(sha256_hex(normalized), 8)
  base <> "-" <> hash
}

pub fn sanitize_slug(text: String) -> String {
  let allowed = string.to_graphemes(allowed_chars)
  let cleaned =
    string.to_graphemes(text)
    |> list.map(fn(ch) {
      case list.contains(allowed, ch) {
        True -> ch
        False -> "-"
      }
    })
    |> string.concat
    |> trim_dashes
    |> scalars.take(24)
    |> trim_dashes
  case cleaned {
    "" -> "repo"
    _ -> cleaned
  }
}

fn trim_dashes(text: String) -> String {
  let is_dash = fn(ch) { ch == "-" }
  string.to_graphemes(text)
  |> list.drop_while(is_dash)
  |> list.reverse
  |> list.drop_while(is_dash)
  |> list.reverse
  |> string.concat
}

pub fn base_dir() -> String {
  contract.join_path(settings.home(), "wt")
}

pub fn worktree_path(repo_root: String, name: String) -> String {
  contract.join_path(contract.join_path(base_dir(), repo_slug(repo_root)), name)
}

fn worktree_id(repo_root: String, name: String) -> String {
  repo_slug(repo_root) <> "/" <> name
}

fn detect(
  providers: List(Provider),
  dir: String,
) -> Result(#(Provider, Repo), String) {
  let normalized = location.normalise_absolute_path(dir)
  list.find_map(providers, fn(provider) {
    case provider.detect(local_run.run, normalized) {
      Some(repo) -> Ok(#(provider, repo))
      None -> Error(Nil)
    }
  })
  |> result.replace_error(
    "no enabled worktree provider (jj, git, ...) matched " <> dir,
  )
}

/// The repository around `dir`, made there first when there is none.
fn detect_or_adopt(
  providers: List(Provider),
  dir: String,
) -> Result(#(Provider, Repo), String) {
  use none <- result.try_recover(detect(providers, dir))
  use adopt <- result.try(
    list.find_map(providers, fn(provider) {
      option.to_result(provider.adopt, Nil)
    })
    |> result.replace_error(none),
  )
  use <- bool.guard(
    !contract.is_dir(dir),
    Error("workspace must be an existing absolute directory"),
  )
  use <- bool.guard(
    holds_home(dir),
    Error(
      dir
      <> " is not a repository, and albedo does not make one of a home folder or a folder that holds one. Choose a project folder.",
    ),
  )
  use _ <- result.try(adopt(local_run.run, dir))
  detect(providers, dir)
}

/// Whether `dir` is the person's home folder or a parent of it, where a first
/// commit would take in everything they have.
fn holds_home(dir: String) -> Bool {
  use <- bool.guard(dir == "/", True)
  case albedo_env.lookup("HOME") {
    Some(home) -> {
      let home = location.normalise_absolute_path(home)
      home == dir || string.starts_with(home, dir <> "/")
    }
    None -> False
  }
}

pub fn create(
  ledger: storage.Storage,
  providers: List(Provider),
  followers: List(follow.Follower),
  origin_cwd: String,
  name: Option(String),
  revision: Option(String),
  branch: Option(String),
  created_by: Option(String),
  session: Option(String),
) -> Result(Worktree, String) {
  create_checkout(
    ledger,
    providers,
    followers,
    origin_cwd,
    name,
    revision,
    branch,
    created_by,
    session,
    False,
  )
}

fn create_checkout(
  ledger: storage.Storage,
  providers: List(Provider),
  followers: List(follow.Follower),
  origin_cwd: String,
  name: Option(String),
  revision: Option(String),
  branch: Option(String),
  created_by: Option(String),
  session: Option(String),
  automatic: Bool,
) -> Result(Worktree, String) {
  use _ <- result.try(initialise(ledger))
  use _ <- result.try(case location.parse(origin_cwd) {
    Ok(location.Local(_)) -> Ok(Nil)
    Ok(location.Remote(..)) ->
      Error("worktrees on remote ssh locations are not supported yet")
    Error(reason) -> Error(reason)
  })
  let origin_dir = location.normalise_absolute_path(origin_cwd)
  use #(provider, repo) <- result.try(detect(providers, origin_dir))
  let canonical_origin = resolve_origin(ledger, origin_dir)
  use chosen_name <- result.try(choose_name(ledger, repo.root, name))
  let path = worktree_path(repo.root, chosen_name)
  let id = worktree_id(repo.root, chosen_name)
  let workspace = case repo.subdir {
    "" -> path
    sub -> contract.join_path(path, sub)
  }
  use _ <- result.try(
    contract.ensure_dir(contract.join_path(base_dir(), repo_slug(repo.root))),
  )
  let spec =
    CreateSpec(
      path: path,
      name: chosen_name,
      revision: revision,
      branch: branch,
    )
  use #(resolved_rev, resolved_branch) <- result.try(provider.create(
    local_run.run,
    repo,
    spec,
  ))
  let made = contract.dir_identity(path)
  let wt =
    Worktree(
      id: id,
      name: chosen_name,
      path: path,
      workspace: workspace,
      repo: repo.root,
      origin: canonical_origin,
      kind: provider.kind,
      revision: option.or(resolved_rev, revision),
      branch: option.or(resolved_branch, branch),
      session: session,
      exists: contract.is_dir(path),
    )
  case
    record(ledger, followers, wt, created_by, case automatic, made {
      True, Ok(identity) -> identity
      _, _ -> None
    })
  {
    Ok(Nil) -> Ok(wt)
    // The checkout is undone as `remove` would undo it, bound to the
    // directory this creation made: a workspace renamed in the meantime is
    // no longer this one, and a directory put in its place is not it.
    Error(err) -> {
      contract.discard_created(
        provider.remove(local_run.run, repo, chosen_name, path, True),
        path,
        made,
      )
      Error(err)
    }
  }
}

pub fn create_for_agent(
  ledger: storage.Storage,
  providers: List(Provider),
  followers: List(follow.Follower),
  origin_cwd: String,
  agent_name: String,
  created_by: String,
) -> Result(Worktree, String) {
  use _ <- result.try(initialise(ledger))
  let origin_dir = location.normalise_absolute_path(origin_cwd)
  use #(_, repo) <- result.try(detect_or_adopt(providers, origin_dir))
  let base_name = sanitize_slug(string.lowercase(string.trim(agent_name)))
  let chosen = case choose_name(ledger, repo.root, Some(base_name)) {
    Ok(free) -> free
    Error(_) ->
      base_name
      <> "-"
      <> scalars.take(
        sha256_hex(base_name <> ":" <> int.to_string(albedo_clock.system_ms())),
        6,
      )
  }
  create_checkout(
    ledger,
    providers,
    followers,
    origin_cwd,
    Some(chosen),
    None,
    None,
    Some(created_by),
    None,
    True,
  )
}

fn attach_session(
  ledger: storage.Storage,
  id: String,
  session: String,
) -> Result(Nil, String) {
  storage.writing(ledger, worktree_sql.attach_session(
    db: _,
    session: Some(session),
    id: id,
  ))
}

/// This module's path, as `capability.functions` names it. A `Worktree`
/// names the session that works in it, so every function that answers one
/// the caller did not create, or a session found in one, is gated under
/// `Sessions`.
const module = "albedo/workspace/worktree"

pub fn get(
  ledger: storage.Storage,
  providers: List(Provider),
  cwd: String,
  target: String,
) -> Result(Worktree, String) {
  use _ <- result.try(storage.permit(ledger, module, "get"))
  find(ledger, providers, cwd, target)
}

fn find(
  ledger: storage.Storage,
  providers: List(Provider),
  cwd: String,
  target: String,
) -> Result(Worktree, String) {
  use _ <- result.try(initialise(ledger))
  let key = string.trim(target)
  use <- bool.guard(key == "", Error("worktree identifier is empty"))
  let repo_root = case detect(providers, cwd) {
    Ok(#(_, repo)) -> Some(repo.root)
    Error(_) -> None
  }
  case find_recorded(ledger, key, repo_root) {
    Ok(Some(wt)) -> Ok(refresh_one(providers, wt))
    Ok(None) -> {
      use <- bool.guard(
        option.is_none(repo_root),
        Error("worktree not found: " <> key),
      )
      use all <- result.try(list_for_repo(ledger, providers, cwd))
      list.find(all, fn(wt) {
        wt.id == key || wt.name == key || wt.path == key || wt.workspace == key
      })
      |> result.replace_error("worktree not found: " <> key)
    }
    Error(err) -> Error(err)
  }
}

pub fn for_session(
  ledger: storage.Storage,
  session: String,
  cwd: String,
) -> Option(Worktree) {
  use <- denied_none(ledger, "for_session")
  let at = normalise(cwd)
  first_row(ledger, worktree_sql.for_session(db: _, session:, path: at))
  |> result.unwrap(None)
}

pub fn for_sessions(
  ledger: storage.Storage,
  pairs: List(#(String, String)),
) -> Dict(String, Worktree) {
  case storage.permit(ledger, module, "for_sessions"), pairs {
    Error(_), _ | Ok(Nil), [] -> dict.new()
    Ok(Nil), _ -> {
      let normalized =
        list.map(pairs, fn(pair) { #(pair.0, normalise(pair.1)) })
      let sessions =
        list.map(normalized, fn(pair) { pair.0 })
        |> list.unique
        |> json.array(json.string)
        |> json.to_string
      let paths =
        list.map(normalized, fn(pair) { pair.1 })
        |> list.unique
        |> json.array(json.string)
        |> json.to_string
      case
        query_rows(ledger, worktree_sql.for_sessions(db: _, sessions:, paths:))
      {
        Error(_) -> dict.new()
        Ok(rows) -> index_session_worktrees(normalized, rows)
      }
    }
  }
}

fn index_session_worktrees(
  normalized: List(#(String, String)),
  rows: List(Worktree),
) -> Dict(String, Worktree) {
  list.filter_map(normalized, fn(pair) {
    let #(session, at) = pair
    resolve_for_session(rows, session, at)
    |> option.map(fn(wt) { #(session, wt) })
    |> option.to_result(Nil)
  })
  |> dict.from_list
}

fn resolve_for_session(
  rows: List(Worktree),
  session: String,
  at: String,
) -> Option(Worktree) {
  list.find(rows, fn(wt) { wt.session == Some(session) })
  |> result.lazy_or(fn() { list.find(rows, fn(wt) { wt.workspace == at }) })
  |> result.lazy_or(fn() {
    list.find(rows, fn(wt) {
      wt.path == at
      || { wt.path != "" && string.starts_with(at, wt.path <> "/") }
    })
  })
  |> option.from_result
}

pub fn for_workspace(
  ledger: storage.Storage,
  workspace: String,
) -> Option(Worktree) {
  use <- denied_none(ledger, "for_workspace")
  in_workspace(ledger, workspace)
}

/// `for_workspace` without the capability check, for `create`, which reads
/// only the recorded origin.
fn in_workspace(
  ledger: storage.Storage,
  workspace: String,
) -> Option(Worktree) {
  let at = normalise(workspace)
  first_row(ledger, worktree_sql.for_workspace(db: _, path: at))
  |> result.unwrap(None)
}

pub fn list(
  ledger: storage.Storage,
  providers: List(Provider),
  cwd: String,
  repo_filter: Option(String),
  all_repos: Bool,
) -> Result(List(Worktree), String) {
  use _ <- result.try(storage.permit(ledger, module, "list"))
  use _ <- result.try(initialise(ledger))
  case all_repos, repo_filter {
    True, _ -> list_all_recorded(ledger, providers)
    False, Some(given) if given != "" -> list_for_repo(ledger, providers, given)
    False, _ ->
      case detect(providers, cwd) {
        Ok(_) -> list_for_repo(ledger, providers, cwd)
        Error(_) -> list_all_recorded(ledger, providers)
      }
  }
}

/// Every declared extension's `follow.WorktreeRemoved` runs in the transaction
/// that deletes the worktree's record, after its checkout is gone.
pub fn remove(
  ledger: storage.Storage,
  providers: List(Provider),
  followers: List(follow.Follower),
  cwd: String,
  target: String,
  force: Bool,
) -> Result(Bool, String) {
  use _ <- result.try(storage.permit(ledger, module, "remove"))
  use wt <- result.try(find(ledger, providers, cwd, target))
  use <- bool.guard(
    !is_inside(base_dir(), wt.path),
    Error(
      "cannot remove external worktree outside "
      <> base_dir()
      <> ": "
      <> wt.path,
    ),
  )
  use current <- result.try(occupant(ledger, wt))
  use _ <- result.try(case force, current {
    False, Some(active_session) ->
      Error(
        "worktree "
        <> wt.id
        <> " has a running session ("
        <> active_session
        <> "); stop or close the session first, or pass force=True",
      )
    _, _ -> Ok(Nil)
  })
  use <- bool.guard(
    wt.path == wt.repo,
    Error("cannot remove the main repository checkout: " <> wt.repo),
  )
  // What is at the path before the provider looks: the checkout it checks,
  // and the only directory this removal deletes. A path absent now is
  // never deleted, whatever appears there later.
  use found <- result.try(contract.dir_identity(wt.path))
  use _ <- result.try(
    case list.find(providers, fn(p) { p.kind == wt.kind }), found {
      Ok(p), _ ->
        case
          p.remove(
            local_run.run,
            Repo(wt.kind, wt.repo, wt.repo, ""),
            wt.name,
            wt.path,
            force,
          )
        {
          Error(contract.Elsewhere(err)) -> Error(err)
          Error(contract.Unclean(err)) if !force && found != None -> Error(err)
          _ -> Ok(Nil)
        }
      // Without its provider nothing can say whose checkout this is or what
      // it holds, so it stays, force or not; only a record whose checkout is
      // gone is dropped.
      Error(_), Some(_) ->
        Error(
          "the "
          <> wt.kind
          <> " worktree provider is not enabled, so "
          <> wt.path
          <> " cannot be checked before it is deleted; enable it and remove again",
        )
      Error(_), None -> Ok(Nil)
    },
  )
  // jj forget leaves the directory on disk.
  use _ <- result.try(case found {
    Some(checked) -> contract.delete_verified(wt.path, checked)
    None -> Ok(Nil)
  })
  // The record goes only with the files: what an earlier removal set aside
  // and could neither delete nor put back keeps it.
  use left <- result.try(contract.set_aside(wt.path))
  use <- bool.guard(
    left != [],
    Error(
      "an earlier removal of "
      <> wt.path
      <> " left its files at "
      <> string.join(left, ", ")
      <> "; delete them, then remove again",
    ),
  )
  use _ <- result.try(
    storage.query(ledger, fn(db) {
      store.transaction(db, fn() {
        use _ <- result.try(worktree_sql.remove(db: db, id: wt.id))
        follow.apply(
          followers,
          follow.Context(db, origins()),
          follow.WorktreeRemoved(wt.workspace, wt.path, wt.origin),
        )
      })
    }),
  )
  bus.invalidate([router.path(router.ListSessions)], [], True)
  Ok(True)
}

/// The session running in `wt`, if any. `None` too when the caller does not
/// declare `Sessions`.
pub fn running_occupant(
  ledger: storage.Storage,
  wt: Worktree,
) -> Option(String) {
  use <- denied_none(ledger, "running_occupant")
  occupant(ledger, wt) |> result.unwrap(None)
}

/// `None` when `ledger` may not call `function`, whose answer is an
/// `Option` with no error to carry the refusal, and otherwise `answer()`.
/// `storage.permit` logs the refusal.
fn denied_none(
  ledger: storage.Storage,
  function: String,
  answer: fn() -> Option(a),
) -> Option(a) {
  case storage.permit(ledger, module, function) {
    Ok(Nil) -> answer()
    Error(_) -> None
  }
}

fn occupant(
  ledger: storage.Storage,
  wt: Worktree,
) -> Result(Option(String), String) {
  use ids <- result.map(sessions_in(ledger, wt))
  ids
  |> list.find(bus.is_running)
  |> option.from_result
}

fn sessions_in(
  ledger: storage.Storage,
  wt: Worktree,
) -> Result(List(String), String) {
  use ids <- result.map(
    storage.reading(ledger, fn(connection) {
      worktree_sql.sessions_in(
        db: connection,
        cwd: wt.workspace,
        cwd_2: wt.path,
        param: wt.path <> "/",
        desired_workspace: Some(wt.workspace),
        desired_workspace_2: Some(wt.path),
        param_2: wt.path <> "/",
      )
    }),
  )
  case wt.session {
    Some(id) -> [id, ..ids]
    None -> ids
  }
}

/// Whether `path` is below `directory`. jj and git report real paths, so a
/// directory reached through a symbolic link also matches by its real path.
pub fn is_inside(directory: String, path: String) -> Bool {
  string.starts_with(path, directory <> "/")
  || case albedo_file.canonicalize(directory) {
    Ok(real) -> string.starts_with(path, real <> "/")
    Error(_) -> False
  }
}

fn normalise(path: String) -> String {
  case path {
    "/" <> _ -> location.normalise_absolute_path(path)
    _ -> path
  }
}

fn query_rows(
  ledger: storage.Storage,
  query: fn(sqlight.Connection) ->
    Result(List(worktree_sql.WorktreeRow), String),
) -> Result(List(Worktree), String) {
  storage.reading(ledger, fn(db) {
    query(db)
    |> result.map(list.map(_, from_row))
  })
}

fn first_row(
  ledger: storage.Storage,
  query: fn(sqlight.Connection) ->
    Result(List(worktree_sql.WorktreeRow), String),
) -> Result(Option(Worktree), String) {
  query_rows(ledger, query)
  |> albedo_sqlite.optional_first
}

fn from_row(row: worktree_sql.WorktreeRow) -> Worktree {
  Worktree(
    id: row.id,
    name: row.name,
    path: row.path,
    workspace: row.workspace,
    repo: row.repo,
    origin: row.origin,
    kind: row.kind,
    revision: row.revision,
    branch: row.branch,
    session: row.session,
    exists: contract.is_dir(row.path),
  )
}

fn record(
  ledger: storage.Storage,
  followers: List(follow.Follower),
  wt: Worktree,
  created_by: Option(String),
  automatic: Option(contract.Identity),
) -> Result(Nil, String) {
  storage.query(ledger, fn(db) {
    store.transaction(db, fn() {
      use _ <- result.try(worktree_sql.record(
        db: db,
        id: wt.id,
        name: wt.name,
        path: wt.path,
        workspace: wt.workspace,
        repo: wt.repo,
        origin: wt.origin,
        kind: wt.kind,
        revision: wt.revision,
        branch: wt.branch,
        session: wt.session,
        created_by: created_by,
        created_at: albedo_clock.system_seconds(),
      ))
      use _ <- result.try(worktree_sql.clear_agent(db:, worktree: wt.id))
      use _ <- result.try(case automatic {
        None -> Ok(Nil)
        Some(identity) ->
          worktree_sql.mark_agent(
            db:,
            worktree: wt.id,
            device: identity.major,
            inode: identity.inode,
          )
      })
      follow.apply(
        followers,
        follow.Context(db, origins()),
        follow.WorktreeCreated,
      )
    })
  })
  |> result.map(fn(nil) {
    bus.invalidate([router.path(router.ListSessions)], [], True)
    nil
  })
}

fn resolve_origin(ledger: storage.Storage, origin_dir: String) -> String {
  case in_workspace(ledger, origin_dir) {
    Some(existing) -> existing.origin
    None -> origin_dir
  }
}

fn choose_name(
  ledger: storage.Storage,
  repo_root: String,
  given: Option(String),
) -> Result(String, String) {
  case given {
    Some(raw) if raw != "" -> {
      use validated <- result.try(valid_name(raw))
      let exists =
        Error("worktree '" <> validated <> "' already exists in " <> repo_root)
      use <- bool.guard(
        contract.is_dir(worktree_path(repo_root, validated)),
        exists,
      )
      case
        first_row(ledger, worktree_sql.by_repo_and_name(
          db: _,
          repo: repo_root,
          name: validated,
        ))
      {
        Ok(None) -> Ok(validated)
        _ -> exists
      }
    }
    _ -> {
      Ok(
        "wt-"
        <> scalars.take(
          sha256_hex(
            repo_root <> ":" <> int.to_string(albedo_clock.system_ms()),
          ),
          8,
        ),
      )
    }
  }
}

fn find_recorded(
  ledger: storage.Storage,
  key: String,
  repo_root: Option(String),
) -> Result(Option(Worktree), String) {
  let at = normalise(key)
  case repo_root {
    Some(repo) ->
      first_row(ledger, worktree_sql.find_with_repo(
        db: _,
        key:,
        path: at,
        repo:,
      ))
    None ->
      first_row(ledger, worktree_sql.find_without_repo(db: _, key:, path: at))
  }
}

fn list_for_repo(
  ledger: storage.Storage,
  providers: List(Provider),
  cwd: String,
) -> Result(List(Worktree), String) {
  use #(provider, repo) <- result.try(detect(providers, cwd))
  use recorded <- result.try(
    query_rows(ledger, worktree_sql.for_repo(db: _, repo: repo.root)),
  )
  let entries = provider.list(local_run.run, repo) |> result.unwrap([])
  let merged = list.map(recorded, merge_vcs(_, entries))
  let known = list.map(merged, fn(wt) { wt.name })
  let extra =
    list.filter_map(entries, fn(entry) {
      let path = option.unwrap(entry.path, worktree_path(repo.root, entry.name))
      use <- bool.guard(
        entry.name == "default"
          || entry.path == Some(repo.root)
          || list.contains(known, entry.name)
          || !contract.is_dir(path),
        Error(Nil),
      )
      Ok(Worktree(
        id: worktree_id(repo.root, entry.name),
        name: entry.name,
        path: path,
        workspace: path,
        repo: repo.root,
        origin: repo.root,
        kind: provider.kind,
        revision: entry.revision,
        branch: entry.branch,
        session: None,
        exists: True,
      ))
    })
  Ok(list.append(merged, extra))
}

fn list_all_recorded(
  ledger: storage.Storage,
  providers: List(Provider),
) -> Result(List(Worktree), String) {
  use rows <- result.map(query_rows(ledger, worktree_sql.all_recorded))
  list.map(rows, refresh_one(providers, _))
}

fn merge_vcs(wt: Worktree, entries: List(VcsEntry)) -> Worktree {
  case list.find(entries, fn(e) { e.name == wt.name }) {
    Ok(entry) ->
      Worktree(
        ..wt,
        revision: option.or(entry.revision, wt.revision),
        branch: option.or(entry.branch, wt.branch),
      )
    Error(_) -> wt
  }
}

fn refresh_one(providers: List(Provider), wt: Worktree) -> Worktree {
  case wt.exists, list.find(providers, fn(p) { p.kind == wt.kind }) {
    True, Ok(provider) ->
      provider.list(local_run.run, Repo(wt.kind, wt.repo, wt.repo, ""))
      |> result.unwrap([])
      |> merge_vcs(wt, _)
    _, _ -> wt
  }
}

/// Lowercase hex SHA-256 of `text`.
fn sha256_hex(text: String) -> String {
  digest.hex(digest.sha256(bit_array.from_string(text)))
}
