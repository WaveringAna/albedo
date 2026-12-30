"""agents: spawn children, look up any session and read its messages, cancel
or close your own children.
Talking is mail.submit. Spawn returns once the child exists; its answer
arrives later as mail and starts your next turn."""

import heapq
import inspect
import re
import time
from dataclasses import dataclass, field
from itertools import islice
from pathlib import Path
from typing import Literal, TypedDict, overload
lazy import uuid

import albedo_cell_metrics
import albedo_hook as hook
import albedo_resources
from albedo_api import (
    HostError,
    HostSlot,
    KernelVisit,
    PythonApi,
    Record,
    nested_record,
    reply_as,
    reply_records,
    scoped_host,
)
from albedo_prompt_values import PromptLike, normalize
from albedo_worktree import Worktree
from albedo_worktree import decode as _worktree
lazy from albedo_plugins import remote_iroh


@dataclass
class _State(HostSlot):
    plugin: str = "agents"
    models_seen: bool = False
    last_progress: float = 0.0


_STATE = _State()


def _req_str(raw: dict[str, object], key: str) -> str:
    value = raw[key]
    if not isinstance(value, str):
        raise TypeError(f"agent {key} must be str, got {type(value).__name__}")
    return value


def _opt_str(raw: dict[str, object], key: str) -> str | None:
    value = raw.get(key)
    if value is not None and not isinstance(value, str):
        raise TypeError(f"agent {key} must be str or None, got {type(value).__name__}")
    return value


def _opt_bool(raw: dict[str, object], key: str) -> bool | None:
    value = raw.get(key)
    if value is not None and not isinstance(value, bool):
        raise TypeError(f"agent {key} must be bool or None, got {type(value).__name__}")
    return value


def _req_int(raw: dict[str, object], key: str) -> int:
    value = raw[key]
    if type(value) is not int:
        raise TypeError(f"agent {key} must be int, got {type(value).__name__}")
    return value


def _opt_int(raw: dict[str, object], key: str) -> int | None:
    value = raw.get(key)
    if value is not None and type(value) is not int:
        raise TypeError(f"agent {key} must be int or None, got {type(value).__name__}")
    return value


class SessionMatch(TypedDict):
    seq: int
    preview: str


def _session_matches(raw: object) -> list[SessionMatch] | None:
    if raw is None:
        return None
    if not isinstance(raw, list):
        raise TypeError(f"agent matches must be list or None, got {type(raw).__name__}")
    matches: list[SessionMatch] = []
    for item in raw:
        entry = reply_as(dict, item, "agent match")
        seq = entry["seq"]
        preview = entry["preview"]
        if type(seq) is not int or not isinstance(preview, str):
            raise TypeError("malformed agent match entry")
        matches.append({"seq": seq, "preview": preview})
    return matches


async def _act(method: str, args: dict[str, object]) -> object:
    """A host call that changes another session, reported to the hooks."""
    return await hook.around(method, args, lambda given: _STATE(method, given))


async def _handoff(kernel: KernelVisit, payload: dict[str, object]) -> object:
    if not isinstance(kernel, KernelVisit):
        raise TypeError("kernel must be a live remote connection")
    if "cwd" in payload or "worktree" in payload:
        raise ValueError("kernel cannot be combined with cwd or worktree")

    async def dispatch(given: dict[str, object]) -> object:
        async def spawn(workspace: str, visit: str) -> object:
            return await _STATE(
                "agents.spawn",
                {
                    **given,
                    "kernel": {
                        "workspace": remote_iroh.workspace(workspace) or workspace,
                        "visit": visit,
                    },
                },
            )

        return await kernel._handoff(spawn)  # noqa: SLF001 -- private plugin seam

    return await hook.around("agents.spawn", payload, dispatch)


class MessagePage(Record):
    """page.content and page["content"] both work; next_offset is None at the end."""

    seq: int
    offset: int
    content: str
    next_offset: int | None


class MessageMatches(Record):
    """matches.rows is a list of {seq, kind, preview}; read one with
    messages(seq=...)."""

    pattern: str
    offset: int
    count: int
    next_offset: int | None
    rows: list[dict[str, object]]


def _require_non_empty_str(label: str, value: object) -> str:
    if not isinstance(value, str) or not value.strip():
        raise TypeError(f"{label} must be a non-empty str")
    return value


def _optional_non_empty_str(label: str, value: object) -> str | None:
    if value is None:
        return None
    return _require_non_empty_str(label, value)


def _validate_cyber_access(value: str | None) -> str | None:
    if value is not None and value != "daybreak_blue":
        raise ValueError("cyber_access must be daybreak_blue or None")
    return value


@dataclass(frozen=True)
class Agent:
    """A handle to one agent. `running` and `closed` are set on snapshots
    from get(), children(), siblings(), and sessions(). During provider backoff,
    `retry_error` describes the failure, `retry_attempt` is the next attempt,
    and `retry_at_ms` is its scheduled start in Unix milliseconds. All three
    are None otherwise. `cwd`, `model`, `last_active` (Unix seconds of the last
    answer), `matches`, and `machine` are set only on snapshots from sessions().
    A mesh peer's handle and its qualified `id` are for mail only.
    `worktree` is the Worktree the agent runs in, or None; closing the agent
    never removes it. `prompts` and `assistant_name` are bounded snapshot metadata.
    `running=False` does not rule out a task waiting for kernel preparation."""

    id: str
    name: str
    role: str | None
    started_by: str | None
    depth: int
    parent: Agent | None = None
    running: bool | None = None
    closed: bool | None = None
    cwd: str | None = None
    model: str | None = None
    last_active: int | None = None
    matches: list[SessionMatch] | None = field(default=None, compare=False)
    worktree: Worktree | None = None
    prompts: Record | None = field(default=None, compare=False)
    assistant_name: str | None = None
    retry_error: str | None = None
    retry_at_ms: int | None = None
    retry_attempt: int | None = None
    machine: str | None = None

    async def spawn(
        self,
        task: str,
        *,
        name: str,
        model: str | None = None,
        effort: str | None = None,
        tier: str | None = None,
        prompts: PromptLike | None = None,
        assistant_name: str | None = None,
        deliverable: str | None = None,
        evidence_bar: str | None = None,
        falsifier: str | None = None,
        cwd: str | Path | None = None,
        kernel: KernelVisit | None = None,
        verifier: str | None = None,
        cyber_access: str | None = None,
        worktree: Worktree | bool = False,
    ) -> Agent:
        """Start a child with `task`. Its answer comes as mail.
        Choose an explicit model or prompts; prompts do not select model defaults.
        `tier` is one agents.models(tiers=True) lists for the model. It can cost
        more, so the child never takes yours: without it, the provider's default.
        `worktree=True` runs it in a fresh worktree of your repository, a
        Worktree runs it in that one; see child.worktree.
        `kernel=rem` transfers an idle remote visit, paired or over SSH, with
        the same profile and access. The child keeps the Python process,
        objects and current directory.
        All parent handles to the visit close. Omit cwd, worktree and verifier.
        Use `cwd=rem.workspace` instead for a fresh kernel on the same host."""
        if self.id != agents.self.id:
            raise PermissionError(
                "only agents.self.spawn(...) starts children: you spawn your own"
            )
        selection = _checked_selection("spawn", model, prompts, assistant_name)
        _require_non_empty_str("task", task)
        _require_non_empty_str("name", name)
        checked_effort = _optional_non_empty_str("effort", effort)
        checked_tier = _optional_non_empty_str("tier", tier)
        # The flag dies with the kernel a rest replaces, so a model from the
        # list still spawns.
        if (
            model is not None
            and not _STATE.models_seen
            and not _listed(model, await _offered())
        ):
            raise RuntimeError(
                "call await agents.models() first and pick a model from it"
            )
        checked_verifier = _optional_non_empty_str("verifier", verifier)
        brief = _brief(
            task,
            deliverable=deliverable,
            evidence_bar=evidence_bar,
            falsifier=falsifier,
            verifier=checked_verifier,
        )
        payload: dict[str, object] = {"task": brief, "name": name, **selection}
        if cwd is not None:
            payload["cwd"] = _directory(cwd)
        if checked_effort is not None:
            payload["effort"] = checked_effort.strip().lower()
        if checked_tier is not None:
            payload["tier"] = checked_tier.strip()
        if checked_verifier is not None:
            payload["verifier"] = checked_verifier.strip()
        if (checked_cyber := _validate_cyber_access(cyber_access)) is not None:
            payload["cyber_access"] = checked_cyber
        if (wanted := _worktree_arg(worktree)) is not None:
            payload["worktree"] = wanted
        if kernel is None:
            answer = await _act("agents.spawn", payload)
        else:
            answer = await _handoff(kernel, payload)
        return _agent(reply_as(dict, answer, "agents.spawn"))

    async def children(self) -> list[Agent]:
        if self.id != agents.self.id:
            raise PermissionError(
                "children() lists your own: use agents.self.children()"
            )
        return await _STATE.records("agents.children", {}, _agent)

    async def siblings(self) -> list[Agent]:
        if self.id != agents.self.id:
            raise PermissionError(
                "siblings() lists your own: use agents.self.siblings()"
            )
        return await _STATE.records("agents.siblings", {}, _agent)

    async def cancel(self, *, tree: bool = False) -> bool:
        """Stop this child's running turn; it keeps its session and work. With
        `tree=True` its own children, and theirs, are stopped too. True when a
        turn was running."""
        stopped = await _act("agents.cancel", {"id": _local(self.id), "tree": tree})
        return bool(stopped)

    async def switch(self, model: str, *, tier: str | None = None) -> Record:
        """Return {model: "provider/model", pending: bool} for an owned child's switch.
        A running step finishes first; the next request uses the new model. A second
        switch replaces the pending one. Invalid models or incompatible history are
        refused now; a later projection failure keeps the old model and mails you.
        The saved reasoning choice is preserved. An explicit effort unsupported by
        the new model is refused; inherit follows the profile, and default follows
        the model default. New-session defaults are unchanged.
        A new model drops the session's tier unless `tier` names one it offers;
        to change the tier alone, pass the current model. tier="default" clears it.
        """
        payload: dict[str, object] = {
            "id": _local(self.id),
            "model": _require_non_empty_str("model", model),
        }
        if (checked_tier := _optional_non_empty_str("tier", tier)) is not None:
            payload["tier"] = checked_tier.strip()
        return Record(
            reply_as(dict, await _act("agents.switch", payload), "agents.switch")
        )

    async def set_verifier(self, command: str | None) -> bool:
        """Replace this child's verifier command, or clear it with None. Only its
        parent may; a cleared verifier stops gating at once, and the child is told."""
        if command is not None and (
            not isinstance(command, str) or not command.strip()
        ):
            raise TypeError("verifier must be a non-empty str or None")
        if command is not None and len(command.strip()) > 4096:
            raise ValueError("verifier is at most 4096 characters")
        payload = {
            "id": _local(self.id),
            "command": None if command is None else command.strip(),
        }
        return bool(await _act("agents.set_verifier", payload))

    async def close(self) -> bool:
        """Done with this child: stop it, keep its messages and files, free its kernel.
        Returns True after kernel cleanup succeeds. A cleanup error leaves the child
        closed; repeat close to reconcile. A timeout can leave cleanup pending.
        Its worktree, if any, is kept: remove it with worktrees.remove()."""
        wt = self.worktree
        closed = bool(await _act("agents.close", {"id": _local(self.id)}))
        if wt is not None:
            print(
                f"worktree {wt.id} ({wt.path}) will not be deleted automatically; "
                f"call await worktrees.remove({wt.id!r}) to delete it."
            )
        return closed

    async def messages(
        self,
        seq: int = 0,
        *,
        through: int | None = None,
        offset: int = 0,
        limit: int = 4000,
    ) -> MessagePage:
        """A page of this session's messages as text from row `seq` on, or through
        row `through`, so `messages(n, through=n)` reads exactly row n. `offset` and
        `limit` count characters, not rows (at most 8000). Any session may read any
        other."""
        arguments = {
            "id": _local(self.id),
            "seq": seq,
            "through": through,
            "offset": offset,
            "limit": limit,
        }
        return MessagePage(await _STATE.dict_reply("agents.messages", arguments))

    async def search_messages(
        self,
        pattern: str,
        *,
        limit: int = 10,
        offset: int = 0,
        after_seq: int | None = None,
        before_seq: int | None = None,
    ) -> MessageMatches:
        """Message rows in the current session containing `pattern`, case-insensitively,
        oldest first; `after_seq` and `before_seq` search only the rows after and
        before a seq. A search of your own session does not count the call that
        runs it."""
        arguments = {
            "id": _local(self.id),
            "pattern": pattern,
            "limit": limit,
            "offset": offset,
            "after_seq": after_seq,
            "before_seq": before_seq,
        }
        return MessageMatches(
            await _STATE.dict_reply("agents.search_messages", arguments)
        )

    async def delete(self) -> None:
        await _act("agents.delete", {"id": _local(self.id)})


def _local(target: str) -> str:
    if re.match(r"[0-9a-f]{64}~", target):
        raise ValueError("remote session handles are for mail only")
    return target


def _agent(
    raw: dict[str, object], machine: str | None = None, prefix: str = ""
) -> Agent:
    parent = raw.get("parent")
    starter = _opt_str(raw, "started_by")
    return Agent(
        machine=machine,
        id=prefix + _req_str(raw, "id"),
        name=_req_str(raw, "name"),
        role=_opt_str(raw, "role"),
        started_by=prefix + starter if starter else starter,
        depth=_req_int(raw, "depth"),
        parent=_agent(parent, machine, prefix) if isinstance(parent, dict) else None,
        running=_opt_bool(raw, "running"),
        closed=_opt_bool(raw, "closed"),
        retry_error=_opt_str(raw, "retry_error"),
        retry_at_ms=_opt_int(raw, "retry_at_ms"),
        retry_attempt=_opt_int(raw, "retry_attempt"),
        cwd=_opt_str(raw, "cwd"),
        model=_opt_str(raw, "model"),
        last_active=_opt_int(raw, "last_active"),
        matches=_session_matches(raw.get("matches")),
        worktree=_worktree(wt)
        if not prefix and isinstance(wt := raw.get("worktree"), dict)
        else None,
        prompts=Record(value)
        if isinstance(value := raw.get("prompts"), dict)
        else None,
        assistant_name=_opt_str(raw, "assistant_name"),
    )


def _activity(agent: Agent) -> int:
    if agent.last_active is not None:
        return agent.last_active * 1000
    try:
        ident = uuid.UUID(agent.id.partition("~")[2] or agent.id)
    except ValueError:
        return 0
    return ident.time if ident.version == 7 else 0


def _peer_sessions(peer: dict[str, object]) -> list[Agent]:
    name = _req_str(peer, "name")
    endpoint = _req_str(peer, "id")
    if not re.fullmatch(r"[0-9a-f]{64}", endpoint):
        raise ValueError("invalid machine id")
    return reply_records(
        peer["sessions"], "peer sessions", lambda row: _agent(row, name, endpoint + "~")
    )


def _mesh_page(
    reply: dict[str, object], machine: str | None, offset: int, limit: int
) -> list[Agent]:
    directory = reply_as(dict, reply["directory"], "agent directory")
    name = _req_str(directory, "self")
    local = reply_records(
        reply["local"], "local sessions", lambda row: _agent(row, name)
    )
    if machine in (name, directory.get("self_id")) and machine is not None:
        return local
    peers = reply_records(directory["peers"], "peers", _peer_sessions)
    if machine is not None:
        return peers[0] if peers else []
    start = max(0, offset)
    merged = heapq.merge(local, *peers, key=_activity, reverse=True)
    return list(islice(merged, start, start + min(100, max(1, limit))))


def _checked_selection(
    operation: Literal["spawn", "start"],
    model: str | None,
    prompts: PromptLike | None,
    assistant_name: str | None,
) -> dict[str, object]:
    observation = albedo_cell_metrics.current.get()
    if observation is None:
        return _selection(model, prompts, assistant_name)
    try:
        selection = _selection(model, prompts, assistant_name)
    except TypeError, ValueError:
        observation.selection(
            operation, "missing" if model is None and prompts is None else "invalid"
        )
        raise
    observation.selection(operation, "ok")
    return selection


def _selection(
    model: str | None, prompts: PromptLike | None, assistant_name: str | None
) -> dict[str, object]:
    if model is None and prompts is None:
        raise TypeError("provide a model or prompts")
    if model is not None and (not isinstance(model, str) or not model.strip()):
        raise TypeError("model must be a non-empty str")
    selected: dict[str, object] = {"model": model or ""}
    if prompts is not None:
        selected["prompts"] = normalize(prompts).encode()
    if assistant_name is not None:
        if not isinstance(assistant_name, str) or not assistant_name.strip():
            raise TypeError("assistant_name must be a non-empty str or None")
        if len(assistant_name.encode("utf-8")) > 128 or any(
            ord(c) < 32 or ord(c) == 127 for c in assistant_name
        ):
            raise ValueError(
                "assistant_name must be display-safe and at most 128 UTF-8 bytes"
            )
        selected["assistant_name"] = assistant_name.strip()
    return selected


def _worktree_arg(worktree: object) -> str | bool | None:
    """What the host is sent for `worktree=`: None for no worktree, True for a
    fresh one, or a Worktree's id."""
    if worktree is False or worktree is None:
        return None
    if worktree is True:
        return True
    if isinstance(worktree, Worktree):
        return worktree.id
    raise TypeError(
        "worktree must be a Worktree or bool; use await worktrees.create(...), "
        "await worktrees.get(...), or worktree=True"
    )


def _directory(cwd: str | Path | None) -> str:
    """Use the spelling the daemon stores, never resolve a remote path here."""
    if cwd is None or cwd == "":
        return ""
    if not isinstance(cwd, (str, Path)):
        raise TypeError(
            "cwd must be a path, not a kernel. Use rem.workspace for its location"
        )
    if isinstance(cwd, str) and (target := remote_iroh.workspace(cwd)):
        return target
    return str(Path(cwd).expanduser().resolve())


async def _processes(
    owners: list[dict[str, object]],
) -> dict[str, list[dict[str, object]]]:
    """Live processes by session id. Jobs this kernel has just started are
    spawned first, so a run() on the previous line is already visible."""
    raw_jobs = albedo_resources.local_job_groups()
    own_jobs = await raw_jobs if inspect.isawaitable(raw_jobs) else raw_jobs
    return await albedo_resources.collect(owners, agents.self.id, own_jobs)


def _brief(
    task: str,
    *,
    deliverable: str | None,
    evidence_bar: str | None,
    falsifier: str | None,
    verifier: str | None = None,
) -> str:
    parts = [f"Task:\n{task.strip()}"]
    if deliverable:
        parts.append(
            f"Deliverable: {deliverable.strip()}\n"
            f"Write it to {deliverable.strip()}.partial and rename it "
            "into place when finished, so a reader never sees half of it."
        )
    if evidence_bar:
        parts.append(f"Evidence bar:\n{evidence_bar.strip()}")
    if falsifier:
        parts.append(f"Falsifier:\n{falsifier.strip()}")
    if verifier:
        parts.append(
            f"Verifier:\n`{verifier.strip()}` must exit 0 before "
            '`mail.submit("parent", ...)` or turn completion will succeed.'
        )
    parts.append(
        'When done: await mail.submit("parent", '
        "<short summary, with paths to anything large>)."
    )
    return "\n\n".join(parts)


async def _offered(cyber_access: str | None = None) -> list[str]:
    arguments: dict[str, object] = (
        {"cyber_access": cyber_access} if cyber_access else {}
    )
    models = [
        str(model) for model in await _STATE.list_reply("agents.models", arguments)
    ]
    if all("/" in model for model in models):
        return models
    # An older daemon lists bare ids for the caller's own profile.
    provider = (await _STATE.dict_reply("agents.self", {})).get("provider")
    return [
        model if "/" in model or not provider else f"{provider}/{model}"
        for model in models
    ]


def _listed(model: str, models: list[str]) -> bool:
    """Whether `model` names one of `models`, bare names included."""
    return any(model in (offered, offered.partition("/")[2]) for offered in models)


class Agents:
    self: Agent

    @overload
    async def models(
        self, *, cyber_access: str | None = None, tiers: Literal[False] = False
    ) -> list[str]: ...
    @overload
    async def models(
        self, *, cyber_access: str | None = None, tiers: Literal[True]
    ) -> dict[str, list[str]]: ...
    async def models(
        self, *, cyber_access: str | None = None, tiers: bool = False
    ) -> list[str] | dict[str, list[str]]:
        """Canonical choices; daybreak_blue filters to advertised
        account-scoped Blue models. `tiers=True` returns {model: [tier, ...]} for
        only the models that offer tiers; one whose tiers cannot be read now is
        left out, and naming a tier for it says why."""
        _validate_cyber_access(cyber_access)
        _STATE.models_seen = True
        if not tiers:
            return await _offered(cyber_access)
        arguments: dict[str, object] = {"tiers": True}
        if cyber_access:
            arguments["cyber_access"] = cyber_access
        offered = await _STATE.dict_reply("agents.models", arguments)
        return {
            model: [str(tier) for tier in listed]
            for model, listed in offered.items()
            if isinstance(listed, list)
        }

    async def start(
        self,
        task: str,
        name: str,
        model: str | None = None,
        *,
        prompts: PromptLike | None = None,
        assistant_name: str | None = None,
        cwd: str | Path | None = None,
        role: str | None = None,
        worktree: Worktree | bool = False,
        effort: str | None = None,
        tier: str | None = None,
    ) -> Agent:
        """Start a root peer owned by this session; its first letter is a request.
        Choose an explicit model or prompts; prompts do not select model defaults.
        `tier` works as in agents.self.spawn.
        `worktree=True` runs it in a fresh worktree of the repository at `cwd`
        (default yours), a Worktree runs it in that one."""
        selection = _checked_selection("start", model, prompts, assistant_name)
        if not all(isinstance(value, str) and value.strip() for value in (task, name)):
            raise TypeError("task and name must be non-empty strings")
        if effort is not None and (not isinstance(effort, str) or not effort.strip()):
            raise TypeError("effort must be a non-empty str")
        checked_tier = _optional_non_empty_str("tier", tier)
        payload: dict[str, object] = {
            "task": task,
            "name": name,
            **selection,
            "cwd": _directory(cwd),
            "role": role or "",
        }
        if effort is not None:
            payload["effort"] = effort.strip().lower()
        if checked_tier is not None:
            payload["tier"] = checked_tier.strip()
        if (wanted := _worktree_arg(worktree)) is not None:
            payload["worktree"] = wanted
        return _agent(
            reply_as(dict, await _act("agents.start", payload), "agents.start")
        )

    async def cancel_all(self, *, tree: bool = True) -> list[str]:
        """Stop the running turn of every one of your children, and with
        `tree=True` (the default) everything beneath them. Returns the ids of the
        sessions that were running. They keep their sessions and work."""
        stopped = await _act("agents.cancel_all", {"tree": tree})
        return [
            str(session) for session in reply_as(list, stopped, "agents.cancel_all")
        ]

    async def set_role(self, text: str, id: str | None = None) -> bool:
        """Set trimmed free-form role metadata on self, a child, or started peer."""
        if not isinstance(text, str) or len(text.strip()) > 512:
            raise TypeError("role must be at most 512 characters")
        return bool(
            await _act(
                "agents.set_role", {"role": text, "id": _local(id or agents.self.id)}
            )
        )

    async def progress(self, text: str) -> bool:
        """A short status (≤512 chars) the agents view shows without starting a
        turn. At most one per 10 seconds; returns False when throttled."""
        if not isinstance(text, str) or not text.strip():
            raise TypeError("progress(text) takes a non-empty str")
        now = time.monotonic()
        if now - _STATE.last_progress < 10:
            return False
        _STATE.last_progress = now
        return bool(await _STATE("agents.progress", {"text": text.strip()}))

    async def get(self, to: object) -> Agent:
        """A live snapshot of "parent", a child or sibling by name, an agent
        handle, or any local session id. Mesh addresses are for mail only."""
        target = getattr(to, "id", to)
        if not isinstance(target, str) or not target.strip():
            raise TypeError(
                'agents.get(to): to is "parent", a name, '
                "a session id, or an agent handle"
            )
        return _agent(
            await _STATE.dict_reply("agents.get", {"to": _local(target.strip())})
        )

    async def sessions(
        self,
        query: str = "",
        *,
        machine: str | None = None,
        cwd: str | None = None,
        limit: int = 20,
        offset: int = 0,
        open_only: bool = True,
        top_level_only: bool = False,
    ) -> list[Agent]:
        """Open sessions, most recently active first (at most 100 per call).
        Search here and on reachable mesh peers by default. For one machine,
        use `machine="local"`, a mesh name, or a machine ID. Remote snapshots
        and their IDs can be passed to mail.submit or mail.request.
        A `query` keeps those whose title or name contains it, or whose
        messages do, case-insensitively; each snapshot's `matches` then holds
        up to 3 of its newest matching rows as {seq, preview}. Read local rows
        with messages(seq=...). Your own messages are not searched. With `cwd`,
        only sessions opened in that directory. `open_only` excludes closed
        sessions but includes idle ones; set it false for history.
        `top_level_only` keeps sessions with no parent. Both filters apply
        before limit and offset. For mesh results after the first 1000 matches,
        select one machine."""
        if machine is not None:
            machine = _require_non_empty_str("machine", machine).strip()
        arguments: dict[str, object] = {
            "machine": machine,
            "query": query,
            "cwd": _directory(cwd),
            "open_only": open_only,
            "top_level_only": top_level_only,
            "limit": limit,
            "offset": offset,
        }
        reply = await _STATE("agents.sessions", arguments)
        if isinstance(reply, list):
            return reply_records(reply, "agents.sessions", _agent)
        return _mesh_page(
            reply_as(dict, reply, "agents.sessions"), machine, offset, limit
        )

    def spawn(self, *_: object, **__: object) -> None:
        raise AttributeError(
            "spawn lives on your handle: "
            "await agents.self.spawn(task, name=..., model=...)"
        )


class Resources:
    async def query(
        self,
        query: str = "",
        *,
        process: str | None = None,
        cwd: str | None = None,
        session: object = None,
    ) -> Record:
        """What every session's processes use, with session ids. `query` keeps
        processes whose name, command, or owning session name/id contains the
        text, case-insensitively; `process` matches only the process name or
        command; `cwd` keeps those running in that directory or below it (a
        relative or remote path matches as a substring). `session` is "self",
        "parent", a session name or id, or a handle, and limits the answer to
        that session; without it only sessions with a matching process are
        listed. Returns {sessions, processes, session_count, process_count,
        cpu_percent, memory_bytes, rss_bytes, total}; every figure counts the
        matching processes. Only processes on this machine are seen."""
        arguments: dict[str, object] = {}
        if session is not None:
            target = getattr(session, "id", session)
            if not isinstance(target, str) or not target.strip():
                raise TypeError(
                    'session is "self", "parent", a name, '
                    "a session id, or an agent handle"
                )
            arguments["to"] = _local(target.strip())
        owners = await _STATE.records("agents.resources", arguments, dict)
        found = await _processes(owners)
        q = query.lower()
        proc = process.lower() if process else ""
        wanted = _directory(cwd)
        sessions: list[dict[str, object]] = []
        matching: list[dict[str, object]] = []
        for owner in owners:
            owner_id = str(owner["id"])
            owner_text = f"{owner['name']}\n{owner_id}".lower()
            kept = [
                p
                for p in found.get(owner_id, [])
                if (not q or q in f"{owner_text}\n{p['name']}\n{p['command']}".lower())
                and (not proc or proc in f"{p['name']}\n{p['command']}".lower())
                and _in_directory(str(p["cwd"]), cwd, wanted)
            ]
            if kept or session is not None:
                sessions.append(albedo_resources.session_record(owner, kept))
                matching += kept
        total = {
            "session_count": len(sessions),
            **albedo_resources.totals(matching),
        }
        return nested_record(
            {
                "sessions": sessions,
                "processes": matching,
                **total,
                "total": total,
            }
        )


def _in_directory(actual: str, given: str | None, normalized: str) -> bool:
    if not given:
        return True
    return (
        actual == normalized
        or actual.startswith(normalized.rstrip("/") + "/")
        or given in actual
    )


resources = Resources()
agents = Agents()


class AgentsError(HostError):
    pass


async def _identify() -> None:
    agents.self = _agent(await _STATE.dict_reply("agents.self", {}))
    _STATE.models_seen = False


async def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = scoped_host(api.host, AgentsError)
    await _identify()
    if api.on_owner_change is not None:
        api.on_owner_change(_identify)
    return {
        "agents": agents,
        "resources": resources,
        "Agent": Agent,
        "AgentsError": AgentsError,
    }
