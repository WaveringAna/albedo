"""Explicit Git checkpoints for a handoff between two existing repositories."""

import asyncio
import contextlib
import hashlib
import json
import os
import re
import secrets
import signal
import stat
import tempfile
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit

from mesh.membership import Peer
from mesh.wire import LIMIT, Message

type Lookup = Callable[[str], Peer]
type Notify = Callable[[str, Message], Awaitable[Message]]

_MAX_BYTES = 256 * 1024 * 1024
# A first clone downloads the whole repository.
CLONE_SECONDS = 570
_PRIVATE = re.compile(
    r"(?i)(?:^|/)(?:\.git|\.git-credentials|\.ssh|\.aws|\.gnupg|\.netrc|\.npmrc|"
    r"\.pypirc|\.env(?:\..*)?|id_(?:rsa|ed25519|ecdsa|dsa)|credentials(?:\..*)?|"
    r"secrets?(?:\..*)?|[^/]*\.(?:pem|key|p12|pfx))(?:/|$)"
)


class Refused(Exception):
    pass


def _text(request: Message, key: str) -> str:
    value = request.get(key)
    if not isinstance(value, str) or not value or "\0" in value:
        raise Refused(f"invalid {key}")
    return value


def _absolute(request: Message, key: str) -> Path:
    path = Path(_text(request, key))
    if not path.is_absolute() or ".." in path.parts:
        raise Refused(f"{key} must be an absolute path without ..")
    return path


async def _git(
    repo: Path,
    command: str,
    *args: str,
    index: Path | None = None,
    seconds: float = 60,
) -> str:
    # The controller may have inherited another checkout's index or object store.
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env["GIT_TERMINAL_PROMPT"] = "0"
    if index is not None:
        env["GIT_INDEX_FILE"] = str(index)
    child = await asyncio.create_subprocess_exec(
        "git",
        "--no-optional-locks",
        "--no-replace-objects",
        "--literal-pathspecs",
        command,
        *args,
        cwd=repo,
        env=env,
        start_new_session=True,
        stdin=asyncio.subprocess.DEVNULL,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )
    assert child.stdout is not None
    try:
        async with asyncio.timeout(seconds):
            try:
                await child.stdout.readexactly(LIMIT)
            except asyncio.IncompleteReadError as end:
                data = end.partial
            else:
                raise Refused(f"git {command} output too large")
            if await child.wait():
                # A remote's diagnostic can include its credential-bearing URL.
                raise Refused(f"git {command} failed")
    finally:
        if child.returncode is None:
            with contextlib.suppress(ProcessLookupError, PermissionError):
                os.killpg(child.pid, signal.SIGKILL)
            await child.communicate()
    return data.decode().removesuffix("\n")


def _digest(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()


def _url(repo: Path, url: str) -> str:
    if not url or any(c in url for c in "\n\r?#"):
        raise Refused("expected one configured Git destination")
    if url.startswith(("/", "./", "../")):
        return str((repo / url).resolve(strict=True))
    if re.fullmatch(r"(?:[\w.-]+@)?[\w.-]+:[^:/].*", url):
        return url  # SSH scp syntax.
    parsed = urlsplit(url)
    if parsed.scheme == "file" and url.startswith("file:///"):
        return url
    if parsed.scheme not in ("ssh", "https") or not parsed.hostname:
        raise Refused("expected a local, SSH or HTTPS Git remote")
    if parsed.password is not None or (
        parsed.scheme == "https" and "@" in parsed.netloc
    ):
        raise Refused("credential URLs cannot be used for handoff")
    return url


@dataclass(frozen=True)
class Repository:
    root: Path
    remote: str
    url: str


async def _repository(request: Message, *, destination: bool) -> Repository:
    authorized = request.get("op") == "git-handoff" or "source_cwd" in request
    key = "source_cwd" if authorized else "cwd"
    repo = _absolute(request, "repo" if destination else key)
    remote = _text(request, "remote") if "remote" in request else "origin"
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,127}", remote):
        raise Refused("expected a configured remote name")
    root = await _git(repo, "rev-parse", "--show-toplevel")
    if not repo.samefile(root):
        raise Refused("expected the root of a git worktree")
    direction = [] if destination else ["--push"]
    raw = await _git(repo, "remote", "get-url", *direction, "--all", "--", remote)
    url = _url(repo, raw)
    if await _git(repo, "ls-remote", "--get-url", "--", url) != url:
        raise Refused("ambiguous Git URL rewrite")
    return Repository(repo, remote, url)


def _blob(path: Path, algorithm: str) -> tuple[str, int] | None:
    # Do not follow a symlink introduced between status and the file read.
    with contextlib.ExitStack() as stack:
        parent = None
        for part in path.parts[:-1]:
            flags = os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY
            parent = os.open(part, flags, dir_fd=parent)
            stack.callback(os.close, parent)
        flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
        fd = os.open(path.name, flags, dir_fd=parent)
        stack.callback(os.close, fd)
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            return None
        if info.st_size > _MAX_BYTES:
            return None
        digest = hashlib.new(algorithm, f"blob {info.st_size}\0".encode())
        remaining = info.st_size
        while remaining:
            chunk = os.read(fd, min(remaining, 256 * 1024))
            if not chunk:
                raise Refused("source changed while reviewing Git files")
            digest.update(chunk)
            remaining -= len(chunk)
        mode = "100755" if info.st_mode & stat.S_IXUSR else "100644"
        return f"{mode} {digest.hexdigest()} 0", info.st_size


def _files(root: Path, names: list[str], head: str) -> dict[str, str]:
    blobs: dict[str, str] = {}
    algorithm = "sha1" if len(head) == 40 else "sha256"
    budget = 1024**3
    for name in names:
        path = Path(name)
        if path.is_absolute() or ".." in path.parts or _PRIVATE.search(name):
            continue
        try:
            if blob := _blob(root / path, algorithm):
                blobs[name], size = blob
                budget -= size
                if budget < 0:
                    raise Refused("Git review exceeds 1 GiB of changed files")
        except FileNotFoundError:
            blobs[name] = ""  # deletion
        except OSError:
            continue  # unreadable paths, links and special files cannot be selected
    return blobs


@dataclass(frozen=True)
class Review:
    head: str
    blobs: dict[str, str]
    report: Message


async def _status(repo: Repository, session: str) -> Review:
    head = await _git(repo.root, "rev-parse", "--verify", "HEAD^{commit}")
    status = await _git(
        repo.root, "status", "--porcelain=v1", "--no-renames", "-z", "-uall"
    )
    dirty: list[str] = []
    untracked: list[str] = []
    for entry in status.split("\0"):
        if entry.startswith("?? "):
            untracked.append(entry[3:])
        elif entry:
            dirty.append(entry[3:])
    count = await _git(
        repo.root,
        "rev-list",
        "--count",
        head,
        "--not",
        f"--remotes={repo.remote}",
        "--",
    )
    blobs = await asyncio.to_thread(
        _files, repo.root.resolve(), dirty + untracked, head
    )
    result: Message = {
        "ok": True,
        "head": head,
        "dirty": dirty,
        "untracked": untracked,
        "kept": [name for name in dirty + untracked if name not in blobs],
        "unpushed": int(count),
        "cwd": str(repo.root),
        "remote": repo.remote,
    }
    result["status_id"] = _digest(
        json.dumps([session, repo.url, result, status, blobs])
    )
    if len(json.dumps(result)) >= LIMIT:
        raise Refused("git status exceeds the mesh reply limit")
    return Review(head, blobs, result)


def _selection(request: Message, review: Review) -> dict[str, str]:
    selection = request.get("paths")
    if not isinstance(selection, list):
        raise Refused("specify paths or an empty list for HEAD only")
    paths: dict[str, str] = {}
    for item in selection:
        if not isinstance(item, str) or item not in review.blobs:
            raise Refused(
                "choose only changed regular files or deletions from git status; "
                "private paths, links and files over 256 MiB cannot be selected"
            )
        paths[item] = review.blobs[item]
    return paths


async def _tree(repo: Path, head: str, paths: dict[str, str], index: Path) -> str:
    await _git(repo, "read-tree", head, index=index)
    await _git(repo, "add", "--", *paths, index=index)
    # Replacing a directory with one file can stage unrelated deletions.
    changed = await _git(
        repo,
        "diff-index",
        "--cached",
        "--no-renames",
        "--name-only",
        "-z",
        head,
        "--",
        index=index,
    )
    if set(changed.split("\0")).difference(paths, {""}):
        raise Refused("checkpoint would change unselected paths")
    staged = await _git(repo, "ls-files", "--stage", "-z", "--", *paths, index=index)
    expected = {f"{blob}\t{name}" for name, blob in paths.items() if blob}
    if set(staged.split("\0")) - {""} != expected:
        raise Refused("selected bytes changed or Git filters transformed them")
    return await _git(repo, "write-tree", index=index)


async def _snapshot(repo: Repository, request: Message) -> str:
    session = _text(request, "session")
    if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", session):
        raise Refused("invalid session")
    review = await _status(repo, session)
    if (
        request.get("op") == "git-handoff"
        or "head" in request
        or "status_id" in request
    ):
        if _text(request, "head") != review.head:
            raise Refused("source HEAD changed; review git status again")
        if _text(request, "status_id") != review.report["status_id"]:
            raise Refused("source changed; review git status again")
    paths = _selection(request, review)
    if not paths:
        return review.head
    with tempfile.TemporaryDirectory() as directory:
        tree = await _tree(repo.root, review.head, paths, Path(directory) / "index")
    return await _git(
        repo.root,
        "commit-tree",
        tree,
        "-p",
        review.head,
        "-m",
        f"mesh: checkpoint {session}",
    )


async def _publish(repo: Repository, ref: str, commit: str) -> None:
    # Git also updates tracking refs for a URL matching a configured remote.
    # Give this push a transient remote without fetch refspecs.
    name = f"albedo-{secrets.token_hex(16)}"
    report = await _git(
        repo.root,
        "-c",
        f"remote.{name}.url={repo.url}",
        "-c",
        f"remote.{name}.pushurl={repo.url}",
        "push",
        "--porcelain",
        "--no-follow-tags",
        "--recurse-submodules=no",
        f"--force-with-lease={ref}:",  # creation only
        "--",
        name,
        f"{commit}:{ref}",
    )
    if not any(line.startswith("*\t") for line in report.splitlines()):
        raise Refused("checkpoint branch already exists")


def _destination(repo: Repository, request: Message) -> Path:
    verify = request.get("op") == "git-check" or "url_id" in request
    if verify and _text(request, "url_id") != _digest(repo.url):
        raise Refused("destination remote does not match the push destination")
    return _new_path(request)


def _new_path(request: Message) -> Path:
    cwd = _absolute(request, "cwd")
    if cwd.exists(follow_symlinks=False) or ".git" in cwd.parts:
        raise Refused("restore requires a new worktree path")
    if not cwd.parent.is_dir():
        raise Refused("the worktree parent directory must exist")
    return cwd


def _commit(request: Message) -> str:
    commit = _text(request, "commit")
    if not re.fullmatch(r"[a-f0-9]{40}|[a-f0-9]{64}", commit):
        raise Refused("expected a full commit id")
    return commit


async def _restore(source: Repository, branch: str, cwd: Path, commit: str) -> Message:
    repo = source.root
    # A private ref binds this fetch to this checkout even during concurrent fetches.
    fetched = f"refs/albedo/restore/{secrets.token_hex(16)}"
    try:
        await _git(
            repo,
            "fetch",
            "--quiet",
            "--no-write-fetch-head",
            "--no-prune",
            "--no-tags",
            "--no-recurse-submodules",
            "--refmap=",
            "--",
            source.url,
            f"refs/heads/{branch}:{fetched}",
        )
        if await _git(repo, "rev-parse", "--verify", fetched) != commit:
            raise Refused("remote branch does not match the requested commit")
        if await _git(repo, "cat-file", "-t", fetched) != "commit":
            raise Refused("remote branch does not point to a commit")
        await asyncio.to_thread(cwd.mkdir, mode=0o700)
        await _git(repo, "worktree", "add", "-b", branch, "--", str(cwd), fetched)
        if await _git(cwd, "rev-parse", "--verify", "HEAD") != commit:
            raise Refused("restored worktree has the wrong commit")
        await _git(repo, "config", f"branch.{branch}.remote", source.remote)
        await _git(repo, "config", f"branch.{branch}.merge", f"refs/heads/{branch}")
    finally:
        await _git(repo, "update-ref", "-d", fetched)
    return {"commit": commit, "cwd": str(cwd)}


async def _new_branch(repo: Path, branch: str) -> None:
    if await _git(repo, "for-each-ref", f"refs/heads/{branch}"):
        raise Refused("destination already has that branch")


def _clone_url(request: Message, cwd: Path) -> str:
    url = _url(cwd.parent, _text(request, "url"))
    if _text(request, "url_id") != _digest(url):
        raise Refused("clone URL does not match the push destination")
    return url


async def _clone(request: Message, op: str, branch: str, cwd: Path) -> Message:
    """Make the destination's first copy of the repository, on the pushed branch."""
    url, remote = _clone_url(request, cwd), _text(request, "remote")
    if op == "git-check":
        # Learn that this machine cannot read the remote before the source pushes.
        await _git(cwd.parent, "ls-remote", "--quiet", "--", url, "HEAD", seconds=20)
        return {"ok": True}
    commit = _commit(request)
    await _git(
        cwd.parent,
        "clone",
        "--quiet",
        "--no-recurse-submodules",
        f"--origin={remote}",
        f"--branch={branch}",
        "--",
        url,
        str(cwd),
        seconds=CLONE_SECONDS,
    )
    if await _git(cwd, "rev-parse", "--verify", "HEAD") != commit:
        raise Refused("cloned branch has the wrong commit")
    return {"ok": True, "commit": commit, "cwd": str(cwd)}


async def _main_checkout(folder: object) -> Path | None:
    """The repository `folder` is in, at its main checkout."""
    if not isinstance(folder, str):
        return None
    flags = ("--path-format=absolute", "--git-common-dir")
    try:
        common = Path(await _git(Path(folder), "rev-parse", *flags))
    except Refused, OSError, ValueError:
        return None
    return common.parent if common.name == ".git" else None


async def _same_remote(root: Path, request: Message) -> bool:
    try:
        repo = await _repository({**request, "repo": str(root)}, destination=True)
    except Refused, OSError, ValueError:
        return False
    return _digest(repo.url) == request.get("url_id")


async def _find(request: Message) -> Message:
    """The first of `folders` in a repository with the same remote."""
    folders = request.get("folders")
    if not isinstance(folders, list):
        raise Refused("invalid folders")
    seen: list[Path] = []
    for folder in folders:
        root = await _main_checkout(folder)
        if root is None or root in seen:
            continue
        seen.append(root)
        if await _same_remote(root, request):
            branch = await _git(root, "branch", "--show-current")
            copy = {"repo": str(root), "branch": branch or None}
            return {"ok": True, "copy": copy, "parent": str(root.parent)}
    # A first clone goes beside the repositories this machine works in most.
    parent = seen[0].parent if seen else Path.home()
    return {"ok": True, "copy": None, "parent": str(parent)}


async def remote_id(request: Message) -> tuple[str, str]:
    """The name of the source's remote, and a digest of its URL to match copies by."""
    async with asyncio.timeout(10):
        repo = await _repository(request, destination=False)
    return repo.remote, _digest(repo.url)


async def _peer(notify: Notify, target: str, request: Message) -> Message:
    try:
        response = await notify(target, request)
    except (
        OSError,
        ValueError,
        asyncio.IncompleteReadError,
        asyncio.LimitOverrunError,
    ) as error:
        raise Refused("peer refused the operation or did not reply") from error
    if response.get("ok") is not True:
        raise Refused("peer refused the operation")
    return response


async def _branch(folder: Path, request: Message) -> str:
    branch = _text(request, "branch")
    if not branch.startswith("albedo/") or len(branch) > 200:
        raise Refused("expected a checkpoint branch under albedo/ (max 200 characters)")
    await _git(folder, "check-ref-format", f"refs/heads/{branch}")
    return branch


async def _handoff(
    request: Message, lookup: Lookup | None, notify: Notify | None
) -> Message:
    if not lookup or not notify:
        raise Refused("handoff requires a paired target")
    async with asyncio.timeout(25):
        repo = await _repository(request, destination=False)
        branch = await _branch(repo.root, request)
        target = lookup(_text(request, "target")).id
        cwd = str(_absolute(request, "cwd"))
        clone = "repo" not in request
        there = (
            {"url": repo.url} if clone else {"repo": str(_absolute(request, "repo"))}
        )
        check: Message = {
            "op": "git-check",
            **there,
            "cwd": cwd,
            "branch": branch,
            "remote": repo.remote,
            "url_id": _digest(repo.url),
        }
        try:
            await _peer(notify, target, check)
        except Refused as error:
            raise Refused(
                "destination check failed; check peer, repo, matching remote "
                "and new worktree path"
            ) from error
        commit = await _snapshot(repo, request)
        if await _repository(request, destination=False) != repo:
            raise Refused("source remote changed; review git status again")
        if await _git(repo.root, "rev-parse", "HEAD") != request.get("head"):
            raise Refused("source HEAD changed; review git status again")
        if lookup(target).id != target:
            raise Refused("target changed during preflight")
    try:
        await _publish(repo, f"refs/heads/{branch}", commit)
    except (Refused, OSError, ValueError) as error:
        raise Refused(
            f"push not confirmed; check {branch} for {commit} before retrying"
        ) from error
    restore = "git-clone" if clone else "git-restore"
    try:
        async with asyncio.timeout(CLONE_SECONDS + 15 if clone else 85):
            restored = await _peer(
                notify, target, {**check, "op": restore, "commit": commit}
            )
        if restored.get("commit") != commit or restored.get("cwd") != cwd:
            raise Refused("unexpected worktree")
    except (Refused, TimeoutError) as error:
        raise Refused(
            f"pushed {commit} to {branch}; restore not confirmed, "
            f"check {cwd} on {target}"
        ) from error
    return {
        "ok": True,
        "commit": commit,
        "cwd": cwd,
        "target": target,
        "remote": repo.remote,
        "branch": branch,
    }


async def _dispatch(request: Message, op: str) -> Message:
    if op == "git-find":
        return await _find(request)
    destination = op in ("git-check", "git-restore", "git-clone")
    if destination and "url" in request:
        cwd = _new_path(request)
        return await _clone(request, op, await _branch(cwd.parent, request), cwd)
    repo = await _repository(request, destination=destination)
    if op == "git-status":
        session = _text(request, "session") if "session" in request else ""
        return (await _status(repo, session)).report
    branch = await _branch(repo.root, request)
    if destination:
        cwd = _destination(repo, request)
        await _new_branch(repo.root, branch)
        if op == "git-check":
            return {"ok": True}
        result = await _restore(repo, branch, cwd, _commit(request))
    elif op == "git-checkpoint":
        commit = await _snapshot(repo, request)
        await _publish(repo, f"refs/heads/{branch}", commit)
        result = {"commit": commit}
    else:
        raise Refused("unknown git operation")
    return {"ok": True, "remote": repo.remote, "branch": branch, **result}


def _operation(request: Message) -> str:
    op = _text(request, "op")
    if op in ("git-checkpoint", "git-handoff") and request.get("consent") is not True:
        raise Refused("checkpoint requires explicit consent to push")
    return op


async def checkpoint(
    request: Message, lookup: Lookup | None = None, notify: Notify | None = None
) -> Message:
    try:
        op = _operation(request)
        if op == "git-handoff":
            return await _handoff(request, lookup, notify)
        async with asyncio.timeout(CLONE_SECONDS + 5 if op == "git-clone" else 80):
            return await _dispatch(request, op)
    except Refused as error:
        detail = str(error)
    except FileExistsError:
        detail = "restore requires a new worktree path"
    except TimeoutError:
        detail = "Git timed out; check the branch and destination before retrying"
    except OSError, ValueError:
        detail = "Git unavailable or invalid path, machine, or output"
    return {"ok": False, "status": 400, "error": detail}
