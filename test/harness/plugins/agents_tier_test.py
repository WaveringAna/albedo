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


def test_models_lists_tiers_on_request() -> None:
    with answering():
        assert asyncio.run(agents.agents.models()) == ["p/m", "p/n"]
        offered = asyncio.run(agents.agents.models(tiers=True))
    assert offered == {"p/m": ["fast", "slow"]}
