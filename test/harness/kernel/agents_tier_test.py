"""What the `agents` binding asks the host for when a caller names a tier.

A tier can cost more, so the host is sent one only when the caller passed it:
a defect sends a null or blank one, or drops the one that was named. The checks
on the name itself are the daemon's (agents_tier_test.gleam).
"""

import asyncio
import sys
from collections.abc import Generator
from contextlib import contextmanager
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))
from albedo_plugins import agents
from albedo_plugins.remote_errors import RemoteError

ME = {"id": "me", "name": "me", "depth": 0}


class Host:
    def __init__(self) -> None:
        self.asked: list[tuple[str, dict[str, object]]] = []

    async def __call__(self, method: str, arguments: dict[str, object]) -> object:
        self.asked.append((method, arguments))
        match method:
            case "agents.models":
                tiered = arguments.get("tiers")
                return {"p/m": ["fast", "slow"]} if tiered else ["p/m", "p/n"]
            case "agents.switch":
                return {"model": "p/m", "pending": True}
            case _:
                return {**ME, "id": "other"}


@contextmanager
def answering() -> Generator[Host]:
    stub = Host()
    with pytest.MonkeyPatch.context() as patched:
        state = agents._State(host=stub, models_seen=True)
        patched.setattr(agents, "_STATE", state)
        patched.setattr(agents.agents, "self", agents._agent(dict(ME)), raising=False)
        yield stub


def test_a_tier_is_sent_only_when_it_is_named() -> None:
    async def ask(tier: str | None) -> None:
        me = agents.agents.self
        child = await me.spawn("t", name="c", model="p/m", tier=tier)
        await agents.agents.start("t", "peer", "p/m", tier=tier)
        await child.switch("p/m", tier=tier)

    with answering() as host:
        asyncio.run(ask(None))
        asyncio.run(ask(" fast "))
        with pytest.raises(TypeError, match="tier must be a non-empty str"):
            asyncio.run(ask(" "))
    methods = ["agents.spawn", "agents.start", "agents.switch"]
    assert [method for method, _ in host.asked] == methods * 2
    sent = [arguments for _, arguments in host.asked]
    assert not any("tier" in arguments for arguments in sent[:3])
    assert [arguments["tier"] for arguments in sent[3:]] == ["fast"] * 3


def test_spawn_and_start_pin_the_same_machine(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("ALBEDO_HOME", str(tmp_path))
    peer = tmp_path / "iroh/peers/box"
    peer.mkdir(parents=True, mode=0o700)
    (peer / "id").write_text("a" * 64)
    with answering() as host:
        asyncio.run(
            agents.agents.self.spawn("t", name="c", model="p/m", cwd="box:/work")
        )
        asyncio.run(agents.agents.start("t", "peer", "p/m", cwd="iroh://box/work"))
        asyncio.run(agents.agents.start("t", "ssh", "p/m", cwd="ssh://box/work"))
        with pytest.raises(RemoteError, match="no paired machine"):
            asyncio.run(
                agents.agents.start("t", "gone", "p/m", cwd="iroh://unknown/work")
            )
    pinned = "iroh://" + "a" * 64 + "/work"
    assert [args["cwd"] for _, args in host.asked] == [pinned, pinned, "box:/work"]


def test_models_lists_tiers_on_request() -> None:
    with answering():
        assert asyncio.run(agents.agents.models()) == ["p/m", "p/n"]
        offered = asyncio.run(agents.agents.models(tiers=True))
    assert offered == {"p/m": ["fast", "slow"]}
