//// runs worktree detection against real jj and git repos. a stub provider
//// can't catch a mismatch with what they really write (.jj/repo, --git-common-dir, porcelain).

import albedo/generated/sql/workspace/worktree_sql
import albedo/platform/settings/family_limits
import albedo/records/history/conversation
import albedo/records/storage/sessions/family
import albedo/runtime/services/core_store
import albedo/support/store_fixture
import albedo/workspace/local_run
import albedo/workspace/worktree
import albedo/workspace/worktree/artifacts
import albedo_clock
import albedo_env
import albedo_ext_git/extension as git
import albedo_ext_jj/extension as jj
import albedo_ext_work/extension as work_extension
import albedo_ext_work/generated/sql/ledger_sql
import albedo_ext_work/ledger as work
import albedo_file
import albedo_model
import albedo_sdk/extension
import albedo_sdk/follow
import albedo_sdk/renderer
import albedo_sdk/session_info
import albedo_sdk/settings
import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/worktree as contract
import gleam/bit_array
import gleam/dynamic
import gleam/erlang/charlist
import gleam/list
import gleam/option.{None, Some}
import gleam/string

/// The work ledger's follower, as an installed work extension supplies it.
fn followers() -> List(follow.Follower) {
  extension.followers([work_extension.extension()])
}

fn new_ledger() -> store.Store {
  let assert Ok(ledger) = store_fixture.start(":memory:", core_store.tables())
  let assert Ok(_) = conversation.initialise(ledger)
  let assert Ok(Nil) =
    storage.query(
      storage.new(ledger, "work", work.tables),
      ledger_sql.initialise_schema,
    )
  ledger
}

fn run(program: String, args: List(String), cwd: String) -> String {
  let assert Ok(output) =
    contract.exec(local_run.run, program, args, cwd, 30_000)
  output
}

fn scratch(name: String) -> String {
  let dir = contract.join_path(settings.home(), "vcs-" <> name)
  let _ = contract.delete_tree(dir)
  let assert Ok(Nil) = contract.ensure_dir(dir)
  dir
}

fn populate(repo: String) -> Nil {
  let nested = contract.join_path(repo, "sub")
  run("mkdir", ["-p", nested], repo)
  run("touch", [contract.join_path(nested, "keep")], repo)
  Nil
}

fn git_repo(name: String) -> String {
  let repo = scratch(name)
  populate(repo)
  run("git", ["init", "-q", "-b", "main"], repo)
  run("git", ["add", "."], repo)
  run(
    "git",
    ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "x"],
    repo,
  )
  repo
}

fn jj_repo(name: String) -> String {
  let repo = scratch(name)
  populate(repo)
  run("jj", ["git", "init", "--no-pager", "--color=never"], repo)
  run("jj", ["commit", "-m", "x", "--no-pager", "--color=never"], repo)
  repo
}

fn lifecycle(provider: contract.Provider, repo: String, branch: String) -> Nil {
  let providers = [provider]
  let ledger = new_ledger()
  let sub = contract.join_path(repo, "sub")

  let assert Ok(first) =
    worktree.create(
      storage.host(ledger),
      providers,
      [],
      sub,
      Some("one"),
      None,
      Some(branch),
      None,
      None,
    )
  assert first.kind == provider.kind
  let root = first.repo
  assert first.path == worktree.worktree_path(root, "one")
  assert first.workspace == contract.join_path(first.path, "sub")
  assert first.exists
  assert contract.is_dir(first.workspace)
  assert first.branch == Some(branch)

  let assert Some(found) = provider.detect(local_run.run, first.workspace)
  assert found.root == first.repo
  assert found.checkout == first.path
  assert found.subdir == "sub"

  let assert Ok(second) =
    worktree.create(
      storage.host(ledger),
      providers,
      [],
      first.workspace,
      Some("two"),
      None,
      None,
      None,
      None,
    )
  assert second.repo == root
  assert second.path == worktree.worktree_path(root, "two")
  assert second.origin == first.origin
  assert second.origin == contract.join_path(repo, "sub")
  assert !string.starts_with(second.path, first.path <> "/")

  let assert Ok(listed) =
    worktree.list(storage.host(ledger), providers, repo, None, False)
  let names = list.map(listed, fn(wt) { wt.name })
  assert list.contains(names, "one")
  assert list.contains(names, "two")

  let assert Ok(got) =
    worktree.get(storage.host(ledger), providers, repo, "one")
  assert got.id == first.id

  run("touch", [contract.join_path(first.workspace, "dirty")], first.path)
  let assert Error(_) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "one",
      False,
    )
  assert contract.is_dir(first.path)
  let assert Ok(True) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "one",
      True,
    )
  assert !contract.is_dir(first.path)
  let assert Ok(after) =
    worktree.list(storage.host(ledger), providers, repo, None, False)
  let remaining = list.map(after, fn(wt) { wt.name })
  assert !list.contains(remaining, "one")
  assert list.contains(remaining, "two")
  let assert Ok(True) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "two",
      True,
    )
  assert !contract.is_dir(second.path)
  Nil
}

pub fn git_worktrees_are_siblings_with_a_canonical_root_test() -> Nil {
  lifecycle(git.provider(), git_repo("git-lifecycle"), "feat-one")
}

fn with_jj(f: fn() -> Nil) -> Nil {
  case contract.exec(local_run.run, "jj", ["--version"], ".", 5000) {
    Ok(_) -> f()
    Error(_) -> Nil
  }
}

pub fn jj_workspaces_are_siblings_with_a_canonical_root_test() -> Nil {
  with_jj(fn() { lifecycle(jj.provider(), jj_repo("jj-lifecycle"), "feat-one") })
}

pub fn a_colocated_repo_is_seen_by_both_providers_test() -> Nil {
  with_jj(fn() {
    let repo = scratch("colocated")
    populate(repo)
    run("git", ["init", "-q", "-b", "main"], repo)
    run(
      "jj",
      ["git", "init", "--colocate", "--no-pager", "--color=never"],
      repo,
    )
    let nested = contract.join_path(repo, "sub")
    let assert Some(from_jj) = jj.provider().detect(local_run.run, nested)
    let assert Some(from_git) = git.provider().detect(local_run.run, nested)
    assert from_jj.root == from_git.root
    assert from_jj.subdir == "sub"
    assert from_git.subdir == "sub"
  })
}

pub fn a_plain_directory_is_not_a_repository_test() -> Nil {
  let dir = scratch("plain")
  assert jj.provider().detect(local_run.run, dir) == None
  assert git.provider().detect(local_run.run, dir) == None
}

fn home_link(name: String) -> String {
  let link = contract.join_path(settings.home(), "link-" <> name)
  run("rm", ["-rf", link], settings.home())
  link
}

pub fn origin_keeps_the_symlinked_spelling_test() -> Nil {
  let repo = git_repo("symlink-real")
  let link = home_link("symlink")
  run("ln", ["-s", repo, link], settings.home())
  let ledger = new_ledger()
  let assert Ok(wt) =
    worktree.create(
      storage.host(ledger),
      [git.provider()],
      [],
      link,
      Some("linked"),
      None,
      None,
      None,
      None,
    )
  assert wt.origin == link
  let assert Ok(True) =
    worktree.remove(
      storage.host(ledger),
      [git.provider()],
      followers(),
      repo,
      "linked",
      True,
    )
  Nil
}

pub fn git_remove_protects_detached_commits_test() -> Nil {
  let repo = git_repo("detached")
  let providers = [git.provider()]
  let ledger = new_ledger()
  let assert Ok(wt) =
    worktree.create(
      storage.host(ledger),
      providers,
      [],
      repo,
      Some("det"),
      None,
      None,
      None,
      None,
    )
  run(
    "git",
    [
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@t",
      "commit",
      "-q",
      "--allow-empty",
      "-m",
      "lonely",
    ],
    wt.path,
  )
  let assert Error(_) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "det",
      False,
    )
  assert contract.is_dir(wt.path)
  let assert Ok(True) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "det",
      True,
    )
  assert !contract.is_dir(wt.path)
  Nil
}

/// A session that needs its own worktree must not fail because its folder was
/// never a repository, and must see the folder's files.
pub fn an_agent_worktree_makes_a_plain_folder_a_repository_test() -> Nil {
  let folder = scratch("plain-folder")
  populate(folder)
  let sub = contract.join_path(folder, "sub")
  let providers = [jj.provider(), git.provider()]
  let ledger = storage.host(new_ledger())
  let make = fn(origin, name) {
    worktree.create_for_agent(ledger, providers, [], origin, name, "tester")
  }
  let assert Ok(made) = make(folder, "first")
  assert contract.is_file(contract.join_path(made.path, "sub/keep"))
  assert run("git", ["status", "--porcelain"], folder) == ""
  // The second one, from inside it, uses the same repository.
  let assert Ok(second) = make(sub, "second")
  assert second.repo == made.repo
  assert run("git", ["rev-list", "--count", "HEAD"], folder)
    |> string.trim
    == "1"

  // A folder of projects stays as it was.
  let projects = scratch("projects")
  run("git", ["clone", "-q", folder, "one"], projects)
  let assert Error(refused) = make(projects, "third")
  assert string.contains(refused, "other repositories")
  assert !contract.is_dir(contract.join_path(projects, ".git"))

  // Nothing makes a repository of the home folder or of what holds it.
  let assert Some(home) = albedo_env.lookup("HOME")
  let assert Error(_) = make(home, "home")
  assert !contract.is_dir(contract.join_path(home, ".git"))
  let missing = contract.join_path(scratch("no-folder"), "missing")
  let assert Error(_) = make(missing, "gone")
  assert !contract.is_dir(missing)

  let local =
    contract.Provider(..git.provider(), detect: fn(_, _) {
      panic as "probed a remote workspace on the daemon"
    })
  let assert Error(_) =
    worktree.create_for_agent(
      ledger,
      [local],
      [],
      "box:/work",
      "remote",
      "tester",
    )
  Nil
}

pub fn an_agent_worktree_accepts_a_free_form_peer_name_test() -> Nil {
  let repo = git_repo("peer-name")
  let providers = [git.provider()]
  let ledger = new_ledger()
  let assert Ok(wt) =
    worktree.create_for_agent(
      storage.host(ledger),
      providers,
      [],
      repo,
      "My Peer.1",
      "tester",
    )
  assert wt.name == "my-peer-1"
  let assert Ok(True) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "my-peer-1",
      True,
    )
  let assert Ok(dotted) =
    worktree.create_for_agent(
      storage.host(ledger),
      providers,
      [],
      repo,
      ".My Peer.1",
      "tester",
    )
  assert dotted.name == "my-peer-1"
  assert worktree.sanitize_slug("...") == "repo"
  let assert Ok(True) =
    worktree.remove(
      storage.host(ledger),
      providers,
      followers(),
      repo,
      "my-peer-1",
      True,
    )
  Nil
}

fn jj(args: List(String), cwd: String) -> String {
  run("jj", ["--no-pager", "--color=never", ..args], cwd)
}

/// Regression: a jj name moves off its directory when the workspace is
/// renamed and the name reused. Removing the name, even with force, must
/// neither delete the renamed workspace's checkout nor forget it, whether
/// the old name was listed unrecorded or recorded at creation.
pub fn jj_remove_leaves_a_renamed_workspace_alone_test() -> Nil {
  with_jj(fn() {
    let repo = jj_repo("jj-renamed")
    let providers = [jj.provider()]
    let ledger = new_ledger()
    let assert Some(found) = jj.provider().detect(local_run.run, repo)
    let root = found.root

    // Unrecorded: listed once, then renamed and its name reused.
    let old = worktree.worktree_path(root, "old")
    let assert Some(parent) = contract.parent_dir(old)
    let assert Ok(Nil) = contract.ensure_dir(parent)
    jj(["workspace", "add", "--name=old", "--", old], repo)
    let assert Ok(_) =
      worktree.list(storage.host(ledger), providers, repo, None, False)
    jj(["workspace", "rename", "kept"], old)
    let reused = worktree.worktree_path(root, "old-again")
    jj(["workspace", "add", "--name=old", "--", reused], repo)
    let assert Ok(True) =
      worktree.remove(
        storage.host(ledger),
        providers,
        followers(),
        repo,
        "old",
        True,
      )
    assert contract.is_dir(old)
    assert !contract.is_dir(reused)

    // Recorded: the record still points at the renamed checkout.
    let assert Ok(made) =
      worktree.create(
        storage.host(ledger),
        providers,
        [],
        repo,
        Some("made"),
        None,
        None,
        None,
        None,
      )
    jj(["workspace", "rename", "moved"], made.path)
    let elsewhere = worktree.worktree_path(root, "made-again")
    jj(["workspace", "add", "--name=made", "--", elsewhere], repo)
    let assert Error(_) =
      worktree.remove(
        storage.host(ledger),
        providers,
        followers(),
        repo,
        "made",
        True,
      )
    assert contract.is_dir(made.path)
    assert contract.is_dir(elsewhere)
    let names = jj(["workspace", "list", "-T", "name ++ \"\\n\""], repo)
    assert string.split(names, "\n") |> list.contains("moved")
    assert string.split(names, "\n") |> list.contains("made")
  })
}

/// Regression: jj reports real paths, so a home behind a symbolic link refused
/// to remove its own worktrees as external ones.
pub fn a_linked_directory_holds_its_real_paths_test() -> Nil {
  let base = scratch("linked-home")
  let real = contract.join_path(base, "real")
  let assert Ok(Nil) = contract.ensure_dir(real)
  let link = contract.join_path(base, "link")
  let _ = run("ln", ["-s", real, link], base)
  let assert Ok(resolved) = albedo_file.canonicalize(real)
  assert worktree.is_inside(link, link <> "/wt")
  assert worktree.is_inside(link, resolved <> "/wt")
  assert !worktree.is_inside(link, resolved <> "-other/wt")
  assert !worktree.is_inside(link, base <> "/wt")
}

/// Regression: a clean checkout holding a tracked symbolic link removes
/// without force, and a new execute bit on a tracked file is a change.
pub fn jj_remove_compares_execute_bits_and_link_targets_test() -> Nil {
  with_jj(fn() {
    let repo = jj_repo("jj-modes")
    let providers = [jj.provider()]
    let ledger = new_ledger()
    let assert Ok(wt) =
      worktree.create(
        storage.host(ledger),
        providers,
        [],
        repo,
        Some("modes"),
        None,
        None,
        None,
        None,
      )
    run("sh", ["-c", "printf 'echo hi\\n' > run.sh"], wt.path)
    run("ln", ["-s", "run.sh", "link"], wt.path)
    jj(["commit", "-m", "files"], wt.path)
    let remove = fn() {
      worktree.remove(
        storage.host(ledger),
        providers,
        followers(),
        repo,
        "modes",
        False,
      )
    }

    run("chmod", ["+x", "run.sh"], wt.path)
    let assert Error(_) = remove()
    assert contract.is_dir(wt.path)
    run("chmod", ["-x", "run.sh"], wt.path)
    run("ln", ["-sfn", "sub", "link"], wt.path)
    let assert Error(_) = remove()
    assert contract.is_dir(wt.path)
    run("ln", ["-sfn", "run.sh", "link"], wt.path)
    let assert Ok(True) = remove()
    assert !contract.is_dir(wt.path)
  })
}

fn create_named(
  ledger: store.Store,
  repo: String,
  name: String,
) -> contract.Worktree {
  let assert Ok(made) =
    worktree.create(
      storage.host(ledger),
      [jj.provider()],
      [],
      repo,
      Some(name),
      None,
      None,
      None,
      None,
    )
  made
}

fn remove_named(
  ledger: store.Store,
  repo: String,
  name: String,
  force: Bool,
) -> Result(Bool, String) {
  worktree.remove(
    storage.host(ledger),
    [jj.provider()],
    followers(),
    repo,
    name,
    force,
  )
}

/// Regression: a managed checkout renamed to `default` after the main
/// workspace was renamed away is not the main checkout, and a directory
/// replaced by a clean, independent jj repository is not the workspace. No
/// removal by the old name touches either, force included.
pub fn jj_remove_confirms_the_workspace_on_disk_test() -> Nil {
  with_jj(fn() {
    let repo = jj_repo("jj-identity")
    let ledger = new_ledger()
    let made = create_named(ledger, repo, "made")
    jj(["workspace", "rename", "primary"], repo)
    jj(["workspace", "rename", "default"], made.path)
    let assert Error(_) = remove_named(ledger, repo, "made", True)
    assert contract.is_dir(made.path)
    assert contract.is_file(contract.join_path(made.path, "sub/keep"))

    let replaced = create_named(ledger, repo, "replaced")
    let assert Ok(Nil) = contract.delete_tree(replaced.path)
    let assert Ok(Nil) = contract.ensure_dir(replaced.path)
    jj(["git", "init"], replaced.path)
    list.each([False, True], fn(force) {
      let assert Error(_) = remove_named(ledger, repo, "replaced", force)
      assert contract.is_dir(contract.join_path(replaced.path, ".jj"))
    })
  })
}

/// Regression: without force, a removal refuses what a checkout holds
/// beyond what `@` tracks, a `.git` directory or a FIFO included; the `.git`
/// file jj writes into a colocated repository's workspace is not a change.
pub fn jj_remove_accounts_for_every_entry_test() -> Nil {
  with_jj(fn() {
    let repo = jj_repo("jj-entries")
    let ledger = new_ledger()
    let gitted = create_named(ledger, repo, "gitted")
    // jj colocates by default, so the workspace has a `.git` pointer file:
    // a `.git` directory in its place holds what no commit tracks.
    run("rm", ["-f", ".git"], gitted.path)
    run("git", ["init", "-q"], gitted.path)
    run("sh", ["-c", "echo kept > .git/notes"], gitted.path)
    let assert Error(_) = remove_named(ledger, repo, "gitted", False)
    assert contract.is_file(contract.join_path(gitted.path, ".git/notes"))
    let piped = create_named(ledger, repo, "piped")
    run("mkfifo", ["pipe"], piped.path)
    let assert Error(_) = remove_named(ledger, repo, "piped", False)
    assert contract.is_dir(piped.path)
    let assert Ok(True) = remove_named(ledger, repo, "piped", True)

    let colocated = scratch("jj-colocated")
    populate(colocated)
    jj(["git", "init", "--colocate"], colocated)
    jj(["commit", "-m", "x"], colocated)
    let linked = create_named(ledger, colocated, "linked")
    assert contract.is_file(contract.join_path(linked.path, ".git"))
    let assert Ok(True) = remove_named(ledger, colocated, "linked", False)
    assert !contract.is_dir(linked.path)
  })
}

/// Regression: a creation whose record fails undoes its checkout as a
/// removal would, so a workspace renamed in the meantime stays.
pub fn jj_create_rollback_leaves_a_renamed_workspace_test() -> Nil {
  with_jj(fn() {
    let repo = jj_repo("jj-rollback")
    let ledger = new_ledger()
    let assert Some(found) = jj.provider().detect(local_run.run, repo)
    let path = worktree.worktree_path(found.root, "rolled")
    let rename = fn(_, change) {
      case change {
        follow.WorktreeCreated -> {
          jj(["workspace", "rename", "renamed"], path)
          Error("record refused")
        }
        _ -> Ok(Nil)
      }
    }
    let assert Error(_) =
      worktree.create(
        storage.host(ledger),
        [jj.provider()],
        [rename],
        repo,
        Some("rolled"),
        None,
        None,
        None,
        None,
      )
    assert contract.is_dir(path)
  })
}

/// Regression: with its provider disabled, a worktree whose checkout is on
/// disk is not deleted, force or not, since nothing can check whose it is or
/// what it holds; once the checkout is gone, its record is dropped.
pub fn a_missing_provider_never_deletes_a_checkout_test() -> Nil {
  with_jj(fn() {
    let repo = jj_repo("jj-orphan")
    let ledger = new_ledger()
    let made = create_named(ledger, repo, "orphan")
    list.each([False, True], fn(force) {
      let assert Error(_) =
        worktree.remove(
          storage.host(ledger),
          [],
          followers(),
          repo,
          made.id,
          force,
        )
      assert contract.is_file(contract.join_path(made.path, "sub/keep"))
    })
    let assert Ok(Nil) = contract.delete_tree(made.path)
    let assert Ok(True) =
      worktree.remove(
        storage.host(ledger),
        [],
        followers(),
        repo,
        made.id,
        False,
      )
    Nil
  })
}

@external(erlang, "file", "rename")
fn rename(from: String, to: String) -> dynamic.Dynamic

/// A provider for `root` whose checkouts are plain directories, and whose
/// removal puts another directory in place of the checkout, as a rename and
/// a new checkout at the old path would.
fn swapping(root: String) -> contract.Provider {
  contract.Provider(
    kind: "swap",
    detect: fn(_, dir) {
      case dir == root {
        True -> Some(contract.Repo("swap", root, root, ""))
        False -> None
      }
    },
    create: fn(_, _, spec: contract.CreateSpec) {
      let assert Ok(Nil) = contract.ensure_dir(spec.path)
      Ok(#(None, None))
    },
    list: fn(_, _) { Ok([]) },
    remove: fn(_, _, _, path, _) {
      let _ = rename(path, path <> "-moved")
      let assert Ok(Nil) =
        contract.ensure_dir(contract.join_path(path, "replacement"))
      Ok(Nil)
    },
    adopt: None,
  )
}

/// Regression: core deletes only the directory it found before the
/// provider checked it. One put in its place since, during a removal or the
/// undoing of a creation whose record failed, stays.
pub fn core_deletes_only_the_checkout_it_found_test() -> Nil {
  let root = scratch("swap")
  let provider = swapping(root)
  let ledger = new_ledger()
  let assert Ok(made) =
    worktree.create(
      storage.host(ledger),
      [provider],
      [],
      root,
      Some("swapped"),
      None,
      None,
      None,
      None,
    )
  list.each([False, True], fn(force) {
    let assert Error(_) =
      worktree.remove(
        storage.host(ledger),
        [provider],
        followers(),
        root,
        made.id,
        force,
      )
    assert contract.is_dir(contract.join_path(made.path, "replacement"))
    let assert Ok(Nil) = contract.delete_tree(made.path <> "-moved")
  })

  let refuse = fn(_, change) {
    case change {
      follow.WorktreeCreated -> Error("record refused")
      _ -> Ok(Nil)
    }
  }
  let path = worktree.worktree_path(root, "rolled")
  let assert Error(_) =
    worktree.create(
      storage.host(ledger),
      [provider],
      [refuse],
      root,
      Some("rolled"),
      None,
      None,
      None,
      None,
    )
  assert contract.is_dir(contract.join_path(path, "replacement"))
  assert contract.is_dir(path <> "-moved")
  Nil
}

/// A provider whose checkouts are plain directories it always lets go.
fn plain(root: String) -> contract.Provider {
  contract.Provider(
    ..swapping(root),
    kind: "plain",
    detect: fn(_, dir) {
      case dir == root {
        True -> Some(contract.Repo("plain", root, root, ""))
        False -> None
      }
    },
    remove: fn(_, _, _, _, _) { Ok(Nil) },
  )
}

fn recorded(ledger: store.Store, root: String, id: String) -> Bool {
  let assert Ok(all) =
    worktree.list(storage.host(ledger), [plain(root)], root, None, True)
  list.any(all, fn(wt) { wt.id == id })
}

/// Regression: a deletion that fails part way, here on a read-only
/// subdirectory, leaves what remains at the checkout's path and keeps its
/// record, so a retry deletes it. Files an earlier removal left under a
/// private name keep the record too.
pub fn a_failed_deletion_keeps_the_checkout_and_its_record_test() -> Nil {
  let root = scratch("stuck")
  let ledger = new_ledger()
  let remove = fn(id) {
    worktree.remove(storage.host(ledger), [plain(root)], [], root, id, True)
  }
  let assert Ok(made) =
    worktree.create(
      storage.host(ledger),
      [plain(root)],
      [],
      root,
      Some("stuck"),
      None,
      None,
      None,
      None,
    )
  let locked = contract.join_path(made.path, "locked")
  let assert Ok(Nil) = contract.ensure_dir(contract.join_path(locked, "inner"))
  let _ = change_mode(locked, 0o555)
  let assert Error(_) = remove(made.id)
  assert contract.is_dir(contract.join_path(locked, "inner"))
  assert recorded(ledger, root, made.id)
  let _ = change_mode(locked, 0o755)
  let assert Ok(True) = remove(made.id)
  assert !contract.is_dir(made.path)
  assert !recorded(ledger, root, made.id)

  let assert Ok(kept) =
    worktree.create(
      storage.host(ledger),
      [plain(root)],
      [],
      root,
      Some("kept"),
      None,
      None,
      None,
      None,
    )
  let assert Some(parent) = contract.parent_dir(kept.path)
  let aside = contract.join_path(parent, ".kept.removing-0123456789abcdef")
  let _ = rename(kept.path, aside)
  let assert Error(_) = remove(kept.id)
  assert recorded(ledger, root, kept.id)
  let assert Ok(Nil) = contract.delete_tree(aside)
  let assert Ok(True) = remove(kept.id)
  Nil
}

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> dynamic.Dynamic

/// A colocated workspace and its git worktree, made through the service.
fn colocated(name: String) -> #(store.Store, String, contract.Worktree) {
  let repo = scratch(name)
  populate(repo)
  jj(["git", "init", "--colocate"], repo)
  jj(["commit", "-m", "x"], repo)
  let ledger = new_ledger()
  #(ledger, repo, create_named(ledger, repo, "linked"))
}

/// Regression: `jj workspace forget` deletes a colocated workspace's git
/// worktree, index included, so an edit staged there is a change even when
/// the file on disk is back to what `@` records.
pub fn jj_remove_counts_a_staged_edit_test() -> Nil {
  with_jj(fn() {
    let #(ledger, repo, linked) = colocated("jj-staged")
    run("sh", ["-c", "echo staged > sub/keep"], linked.path)
    run("git", ["add", "sub/keep"], linked.path)
    run("sh", ["-c", ": > sub/keep"], linked.path)
    let assert Error(_) = remove_named(ledger, repo, "linked", False)
    assert contract.is_dir(linked.path)
    run("git", ["reset", "-q"], linked.path)
    let assert Ok(True) = remove_named(ledger, repo, "linked", False)
    Nil
  })
}

/// Regression: a staged gitlink with no checkout on disk is a staged change
/// even where git's config ignores submodules in diffs.
pub fn jj_remove_counts_a_staged_gitlink_despite_config_test() -> Nil {
  with_jj(fn() {
    let #(ledger, repo, linked) = colocated("jj-gitlink-staged")
    run("git", ["config", "diff.ignoreSubmodules", "all"], linked.path)
    let commit = string.trim(run("git", ["rev-parse", "HEAD"], linked.path))
    run(
      "git",
      [
        "update-index",
        "--add",
        "--cacheinfo",
        "160000," <> commit <> ",vendored",
      ],
      linked.path,
    )
    let assert Error(_) = remove_named(ledger, repo, "linked", False)
    assert contract.is_dir(linked.path)
    run("git", ["reset", "-q"], linked.path)
    let assert Ok(True) = remove_named(ledger, repo, "linked", False)
    Nil
  })
}

@external(erlang, "os", "cmd")
fn os_cmd(command: charlist.Charlist) -> charlist.Charlist

/// Regression: the `.git` entry of a colocated workspace is exempt only as
/// the regular file linking this workspace's own git worktree. An empty
/// `.git` directory, a FIFO, which is never read, a pointer elsewhere, and
/// a pointer followed by other text each refuse without force.
pub fn jj_remove_exempts_only_its_own_git_link_test() -> Nil {
  with_jj(fn() {
    let #(ledger, repo, linked) = colocated("jj-gitlink")
    let dot_git = contract.join_path(linked.path, ".git")
    let assert Ok(original) = contract.read_file(dot_git)
    let refused = fn() {
      let assert Error(_) = remove_named(ledger, repo, "linked", False)
      assert contract.is_dir(linked.path)
    }
    run("rm", ["-f", dot_git], linked.path)
    run("mkdir", [dot_git], linked.path)
    refused()
    run("rmdir", [dot_git], linked.path)
    let _ = os_cmd(charlist.from_string("mkfifo '" <> dot_git <> "'"))
    refused()
    run("rm", ["-f", dot_git], linked.path)
    run("sh", ["-c", "printf 'gitdir: bogus\\ndraft\\n' > .git"], linked.path)
    refused()
    assert renderer.write_input(dot_git, original <> "notes\n") == Ok(Nil)
    refused()
    assert renderer.write_input(dot_git, original) == Ok(Nil)
    let assert Ok(True) = remove_named(ledger, repo, "linked", False)
    Nil
  })
}

pub fn collect_only_known_build_outputs_of_a_closed_agent_test() -> Nil {
  let repo = git_repo("cache-owner")
  let ledger = new_ledger()
  let assert Ok(_) = family.initialise(ledger)
  let host = storage.host(ledger)
  let service = worktree.capability([git.provider()], [])
  let assert Ok(wt) =
    service.create_for_agent(host, repo, "generated", "parent")
  let parent =
    session_info.Info(
      "parent",
      "parent",
      repo,
      "provider",
      "model",
      albedo_model.Responses,
      session_info.Idle,
      None,
      None,
      None,
      False,
      None,
      None,
      None,
    )
  let assert Ok(_) = conversation.create(ledger, parent)
  let assert Ok(_) =
    conversation.create(
      ledger,
      session_info.Info(..parent, id: "child", cwd: wt.path),
    )
  let assert Ok(_) =
    store.query(ledger, fn(db) {
      family.link_in(
        db,
        "child",
        "parent",
        "child",
        family_limits.Limits(settings.Limited(12), settings.Limited(3)),
      )
    })
  let assert Ok(_) = service.attach_session(host, wt.id, "child")
  let cutoff = albedo_clock.system_seconds() + 3600
  let rows = fn(target) {
    store.reading(ledger, worktree_sql.cache_candidates(
      db: _,
      target: target,
      cutoff: cutoff * 1000,
    ))
  }
  assert rows("") == Ok([])
  let assert Ok(_) = family.close(ledger, "child")
  let assert Ok([row]) = rows("")
  assert store.reading(ledger, worktree_sql.cache_candidates(
      db: _,
      target: wt.id,
      cutoff: 1,
    ))
    == Ok([])
  let write = fn(file, text) {
    let assert Ok(_) = albedo_file.write(wt.path <> "/" <> file, <<text:utf8>>)
    Nil
  }
  write("gleam.toml", "name = \"sample\"")
  write(".gitignore", "/build/\n/target/\n")
  run("git", ["add", "gleam.toml", ".gitignore"], wt.path)
  let base = "build/dev/erlang/"
  let cache = base <> "sample/_gleam_artefacts"
  let keep = base <> "secret/_gleam_artefacts"
  run("mkdir", ["-p", cache, keep], wt.path)
  let path = wt.path <> "/" <> cache
  let assert Ok(_) =
    albedo_file.write(path <> "/one.cache", <<3, "one":utf8, 0, 1>>)
  let assert Ok(_) = albedo_file.write(path <> "/one.cache_meta", <<2, 0>>)
  write(base <> "sample/handwritten.erl", "-module(handwritten).")
  write(base <> "sample/local.mjs", "export const x = 1")
  write(cache <> "/handwritten.erl", "-module(handwritten).")
  write(keep <> "/two.cache", "def")
  write(keep <> "/.env", "keep")
  run("ln", ["-s", "sample", base <> "alias"], wt.path)
  let run_gc = fn(apply, idle) {
    artifacts.collect(settings.home(), rows, fn(_) { idle }, apply, cutoff)
  }
  let none = Ok([artifacts.Report(wt.id, 0, 0)])
  assert run_gc(True, True) == none
  let assert Ok(_) = albedo_file.remove(path <> "/handwritten.erl")
  let expected = Ok([artifacts.Report(wt.id, 8, 1)])
  assert run_gc(False, True) == expected
  assert run_gc(True, False) == Ok([artifacts.Report(wt.id, 0, 0)])
  let swapped = worktree_sql.CacheRow(..row, inode: row.inode + 1)
  assert artifacts.collect(
      settings.home(),
      fn(_) { Ok([swapped]) },
      fn(_) { True },
      True,
      cutoff,
    )
    == Ok([artifacts.Report(wt.id, 0, 0)])
  run("git", ["add", "-f", cache <> "/one.cache"], wt.path)
  assert run_gc(True, True) == Ok([artifacts.Report(wt.id, 0, 0)])
  run("git", ["rm", "--cached", cache <> "/one.cache"], wt.path)
  // Race the real rename, without sleeping. The candidate lookup observes
  // the missing original only while the private directory is held.
  let race = fn(change) {
    let changed = fn(target) {
      case contract.is_dir(path) {
        False -> change()
        True -> Nil
      }
      rows(target)
    }
    let assert Error(_) =
      artifacts.collect(settings.home(), changed, fn(_) { True }, True, cutoff)
    assert albedo_file.read(path <> "/one.cache") == Ok(<<3, "one":utf8, 0, 1>>)
    assert contract.set_aside(path) == Ok([])
  }
  race(fn() {
    let assert Ok(_) = service.attach_session(host, wt.id, "parent")
    Nil
  })
  let assert Ok(_) = service.attach_session(host, wt.id, "child")
  let blob = run("git", ["rev-parse", "HEAD:sub/keep"], wt.path) |> string.trim
  race(fn() {
    run(
      "git",
      [
        "update-index",
        "--add",
        "--cacheinfo",
        "100644," <> blob <> "," <> cache <> "/one.cache",
      ],
      wt.path,
    )
    Nil
  })
  run(
    "git",
    ["update-index", "--force-remove", "--", cache <> "/one.cache"],
    wt.path,
  )
  let rebuild = fn(target) {
    case contract.is_dir(path) {
      True -> Nil
      False -> {
        run("mkdir", [cache], wt.path)
        Nil
      }
    }
    rows(target)
  }
  let assert Error(_) =
    artifacts.collect(settings.home(), rebuild, fn(_) { True }, True, cutoff)
  let assert Ok([held]) = contract.set_aside(path)
  assert contract.is_file(held <> "/one.cache")
  let assert Ok(_) = albedo_file.delete_directory(path)
  let assert Ok(_) = albedo_file.move(held, path)
  assert run_gc(True, True) == expected
  assert contract.is_file(wt.path <> "/" <> base <> "sample/handwritten.erl")
  assert contract.is_file(wt.path <> "/" <> base <> "sample/local.mjs")
  assert !contract.is_dir(wt.path <> "/" <> cache)
  assert contract.is_file(wt.path <> "/" <> keep <> "/.env")
  assert contract.is_file(wt.path <> "/gleam.toml")
  assert run_gc(True, True) == Ok([artifacts.Report(wt.id, 0, 0)])
  write("Cargo.toml", "[package]")
  run("git", ["add", "Cargo.toml"], wt.path)
  run("mkdir", ["-p", "target/debug/deps"], wt.path)
  let binary = "target/debug/deps/sample-1234567890abcdef"
  write(binary, "executable")
  write(binary <> ".d", "deps")
  assert run_gc(True, True) == Ok([artifacts.Report(wt.id, 0, 0)])
  write("target/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55")
  // A tag and a plausible pair of file names alone are insufficient.
  assert run_gc(True, True) == none
  let target = wt.path <> "/" <> binary
  let dep_info = target <> ".d: src/main.rs\n\n" <> target <> ": src/main.rs\n"
  write(binary <> ".d", dep_info)
  assert run_gc(True, True) == none
  let assert Ok(_) = albedo_file.write(target, <<127, "ELF":utf8, 1, 2>>)
  write("target/debug/deps/custom.bin", "private")
  assert run_gc(True, True) == none
  let assert Ok(_) =
    albedo_file.remove(wt.path <> "/target/debug/deps/custom.bin")
  let size = 6 + bit_array.byte_size(<<dep_info:utf8>>)
  assert run_gc(True, True) == Ok([artifacts.Report(wt.id, size, 1)])
  assert !contract.is_dir(wt.path <> "/target/debug/deps")
  let assert Ok(True) = service.remove(host, repo, wt.id, True)
  Nil
}
