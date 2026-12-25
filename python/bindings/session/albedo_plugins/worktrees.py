"""worktrees: create, list, query, inspect, and remove isolated VCS worktrees."""

from pathlib import Path

import albedo_worktree
from albedo_api import HostSlot, PythonApi, Record, reply_records, scoped_host
from albedo_worktree import Worktree, WorktreeError
from albedo_worktree import decode as _worktree

_STATE = HostSlot("worktrees")


def _target(target: Worktree | str) -> str:
    key = target.id if isinstance(target, Worktree) else target
    if not isinstance(key, str) or not key.strip():
        raise TypeError("target is a Worktree or a worktree id, name, or path")
    return key.strip()


def _directory(path: str) -> str:
    return str(Path(path).expanduser().resolve())


def _arguments(**given: object) -> dict[str, object]:
    return {key: value for key, value in given.items() if value is not None}


WorktreeList = list[Worktree]


def _cwd(cwd: str | None) -> str | None:
    return None if cwd is None else _directory(cwd)


class Worktrees:
    """Create, find, and remove worktrees."""

    async def create(
        self,
        name: str | None = None,
        *,
        revision: str | None = None,
        branch: str | None = None,
        kind: str | None = None,
        cwd: str | None = None,
    ) -> Worktree:
        """Make a worktree of the repository enclosing `cwd` (default: your workspace).

        Without `name` one is chosen. `revision` and `branch` say what to start
        from and what to call it, in the owning VCS's terms. `kind` ("jj" or
        "git") picks the VCS when several own the repository; jj wins by default.
        """
        arguments = _arguments(
            name=name, revision=revision, branch=branch, kind=kind, cwd=_cwd(cwd)
        )
        return _worktree(await _STATE.dict_reply("worktrees.create", arguments))

    async def get(self, target: Worktree | str, *, cwd: str | None = None) -> Worktree:
        """The worktree with this id, name, or path; a Worktree is looked up afresh."""
        arguments = _arguments(target=_target(target), cwd=_cwd(cwd))
        return _worktree(await _STATE.dict_reply("worktrees.get", arguments))

    async def _matching(
        self,
        query: str = "",
        *,
        repo: str | None = None,
        kind: str | None = None,
        session: object = None,
        include_all: bool,
    ) -> WorktreeList:
        arguments, substring = _list_arguments(
            repo=repo, session=session, include_all=include_all
        )
        raw = await _STATE.dict_reply("worktrees.list", arguments)
        raw_sessions = raw.get("sessions") or {}
        if not isinstance(raw_sessions, dict):
            raise TypeError("worktrees.list sessions must be a dict")
        needle = query.casefold()
        wanted = None if kind is None else kind.casefold()
        matched: WorktreeList = []
        for wt in reply_records(raw["worktrees"], "worktrees.list", _worktree):
            session_info = raw_sessions.get(wt.session or "")
            owner = (
                str(session_info.get("name", ""))
                if isinstance(session_info, dict)
                else ""
            )
            if _matches_worktree(
                wt, owner, needle=needle, wanted=wanted, substring=substring
            ):
                matched.append(wt)
        return matched

    async def query(
        self,
        query: str = "",
        *,
        repo: str | None = None,
        kind: str | None = None,
        session: object = None,
        all: bool = False,  # noqa: A002
    ) -> Record:
        """Worktrees matching every filter given, as {worktrees, count}.

        `query` matches, case-insensitively, the id, name, path, workspace,
        repo, kind, revision, branch, and the owning session's name or id.
        `repo` is a repository path, or a substring of one; `kind` is "jj",
        "git", ...; `session` is "self", "parent", a name, a session id, or a
        handle, and keeps the worktrees that session works in. Without `all` or
        `repo` only your own repository is searched.
        """
        matched = await self._matching(
            query, repo=repo, kind=kind, session=session, include_all=all
        )
        return Record({"worktrees": matched, "count": len(matched)})

    async def list(
        self,
        query: str = "",
        *,
        repo: str | None = None,
        kind: str | None = None,
        session: object = None,
        all: bool = False,  # noqa: A002
    ) -> WorktreeList:
        """The worktrees `query` finds, as a list."""
        return await self._matching(
            query, repo=repo, kind=kind, session=session, include_all=all
        )

    async def remove(
        self, target: Worktree | str, *, force: bool = False, cwd: str | None = None
    ) -> bool:
        """Delete a worktree from its VCS and disk.

        Refuses mid-turn sessions without `force`.
        """
        arguments = _arguments(target=_target(target), force=force, cwd=_cwd(cwd))
        return bool(await _STATE("worktrees.remove", arguments))


def _list_arguments(
    *,
    repo: str | None,
    session: object,
    include_all: bool,
) -> tuple[dict[str, object], str]:
    arguments: dict[str, object] = {}
    substring = ""
    if repo is not None:
        if repo.startswith(("/", "~", "./", "../")) or repo in (".", ".."):
            arguments["repo"] = _directory(repo)
        else:
            substring = repo.casefold()
            include_all = True
    if include_all:
        arguments["all"] = True
    if session is not None:
        target = getattr(session, "id", session)
        if not isinstance(target, str) or not target.strip():
            raise TypeError(
                'session is "self", "parent", a name, a session id, or an agent handle'
            )
        arguments["to"] = target.strip()
    return arguments, substring


def _matches_worktree(
    wt: Worktree,
    owner: str,
    *,
    needle: str,
    wanted: str | None,
    substring: str,
) -> bool:
    if wanted is not None and wt.kind.casefold() != wanted:
        return False
    if substring and substring not in wt.repo.casefold():
        return False
    if not needle:
        return True
    fields = (
        wt.id,
        wt.name,
        wt.path,
        wt.workspace,
        wt.repo,
        wt.kind,
        wt.revision or "",
        wt.branch or "",
        wt.session or "",
        owner,
    )
    return any(needle in field.casefold() for field in fields)


worktrees = Worktrees()


def setup(api: PythonApi) -> dict[str, object]:
    scoped = scoped_host(api.host, WorktreeError)
    _STATE.host = scoped
    albedo_worktree.host = scoped
    return {
        "worktrees": worktrees,
        "Worktree": Worktree,
        "WorktreeError": WorktreeError,
    }
