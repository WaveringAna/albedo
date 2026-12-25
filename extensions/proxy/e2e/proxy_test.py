"""The OpenAI-compatible proxy through the assembled daemon: a client's streamed
chat completion reaches the profile it names, through the provider adapter,
and streams back as Chat Completions deltas. A second daemon that uses the
proxy as its provider hears that a filter blocked the reply, and why.

The proxy's request projection, saved turns, efforts and audio are checked in
extensions/proxy/test (chat_test, stream_test), and who ingress admits to it
in admission_test there.
"""

import json
import sqlite3
from contextlib import closing
from itertools import product
from typing import Any

from harness import Albedo, Provider, Reply, operation_id, text

TOOLS = [
    {"type": "function", "function": {"name": "bash", "parameters": {"type": "object"}}}
]
OPENING = [
    {"role": "system", "content": "be brief"},
    {"role": "user", "content": "list files"},
]
CALL = {
    "id": "call-1",
    "type": "function",
    "function": {"name": "bash", "arguments": '{"command":"ls"}'},
}


def fixture(_request: dict[str, Any]) -> Reply:
    deltas: list[tuple[dict[str, Any], str | None]] = [
        ({"role": "assistant", "reasoning_content": "hmm"}, None),
        ({"content": "hel"}, None),
        (
            {
                "tool_calls": [
                    {
                        "index": 0,
                        **CALL,
                        "function": {"name": "bash", "arguments": '{"command":'},
                    }
                ]
            },
            None,
        ),
        ({"tool_calls": [{"index": 0, "function": {"arguments": '"ls"}'}}]}, None),
        ({}, "tool_calls"),
    ]
    events = [
        {
            "id": "c",
            "choices": [{"index": 0, "delta": delta, "finish_reason": reason}],
            **(
                {"usage": {"prompt_tokens": 7, "completion_tokens": 3}}
                if reason == "tool_calls"
                else {}
            ),
        }
        for delta, reason in deltas
    ]
    return Reply("raw", events=events)


def accumulate_calls(deltas: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """The tool calls a client builds from streamed deltas: each index's first
    fragment names the call, and later ones add to its arguments."""
    calls: dict[int, dict[str, Any]] = {}
    for delta in deltas:
        for fragment in delta.get("tool_calls", []):
            call = calls.get(fragment["index"])
            if call is None:
                assert {"id", "type", "function"} <= fragment.keys(), fragment
                calls[fragment["index"]] = {
                    "id": fragment["id"],
                    "type": fragment["type"],
                    "function": dict(fragment["function"]),
                }
            else:
                assert "id" not in fragment, fragment
                call["function"]["arguments"] += fragment["function"]["arguments"]
    assert sorted(calls) == list(range(len(calls))), calls
    return [calls[index] for index in sorted(calls)]


def last_sent(provider: Provider) -> tuple[str, dict[str, Any]]:
    record = provider.requests[-1]
    return record["path"], record["request"]


def test_streamed_chat_deltas_usage_and_provider_routing() -> None:
    with Provider(fixture) as provider:
        chat = f"chat-{provider.route}"
        profiles = {
            chat: {
                "baseUrl": provider.url + "/v1",
                "apiKey": "k",
                "model": "m-chat",
                "protocol": "chat_completions",
            },
        }
        with Albedo(provider, providers=profiles) as app:
            with app.api(
                "/extensions/proxy/v1/chat/completions",
                {
                    "model": chat,
                    "messages": OPENING,
                    "tools": TOOLS,
                    "stream": True,
                    "stream_options": {"include_usage": True},
                },
            ) as response:
                assert response.headers["content-type"].startswith("text/event-stream")
                lines = [
                    line[6:]
                    for line in response.read().decode().splitlines()
                    if line.startswith("data: ")
                ]
            assert lines[-1] == "[DONE]"
            stream = [json.loads(line) for line in lines[:-1]]
            deltas = [
                event["choices"][0]["delta"] for event in stream if event["choices"]
            ]
            assert deltas[0]["role"] == "assistant"
            assert "".join(delta.get("content", "") for delta in deltas) == "hel"
            assert (
                "".join(delta.get("reasoning_content", "") for delta in deltas) == "hmm"
            )
            [call] = accumulate_calls(deltas)
            assert call["id"].startswith("call-1__albedo__")
            assert call["function"] == CALL["function"]
            assert [
                event["choices"][0]["finish_reason"]
                for event in stream
                if event["choices"]
            ][-1] == "tool_calls"
            assert stream[-1]["usage"]["prompt_tokens"] == 7
            assert stream[-1]["choices"] == []
            assert all(event["model"] == chat for event in stream)
            path, sent = last_sent(provider)
            assert path.endswith("/v1/chat/completions"), path
            assert sent["model"] == "m-chat"
            assert sent["messages"][0] == OPENING[0]


EXPLANATION = "This request was declined because it could enable cyber harm."
# How the client daemon reaches the proxy: each wire's profile, and how its
# failed turn begins. Only Messages has a field for the category.
WIRES = {
    "chat": (
        {"extension": "openai", "protocol": "chat_completions"},
        f"the provider's filter blocked this reply: cyber: {EXPLANATION}",
    ),
    "responses": (
        {"extension": "openai", "protocol": "responses"},
        f"the provider's filter blocked this reply: cyber: {EXPLANATION}",
    ),
    "messages": (
        {"extension": "anthropic-api", "protocol": "chat_completions"},
        f"the provider's filter blocked this reply (cyber): {EXPLANATION}",
    ),
}


def blocked(said: str) -> Reply:
    """An Anthropic reply its classifier stopped after `said`."""
    text = [
        {
            "type": "content_block_start",
            "index": 0,
            "content_block": {"type": "text", "text": ""},
        },
        {
            "type": "content_block_delta",
            "index": 0,
            "delta": {"type": "text_delta", "text": said},
        },
        {"type": "content_block_stop", "index": 0},
    ]
    return Reply(
        "raw",
        events=[
            {
                "type": "message_start",
                "message": {"id": "msg_blocked", "usage": {"input_tokens": 3}},
            },
            *(text if said else []),
            {
                "type": "message_delta",
                "delta": {
                    "stop_reason": "refusal",
                    "stop_sequence": None,
                    "stop_details": {
                        "type": "refusal",
                        "category": "cyber",
                        "explanation": EXPLANATION,
                    },
                },
                "usage": {"output_tokens": 1},
            },
            {"type": "message_stop"},
        ],
    )


def failed_turn(app: Albedo, session: str, prompt: str) -> dict[str, Any]:
    resource = f"/sessions/{session}/inputs/{operation_id()}"
    app.api(resource, {"kind": "message", "text": prompt}, method="PUT").close()
    app.idle(session)
    with app.api(resource) as response:
        turn = json.load(response)["turn"]
    assert turn["state"] == "failed", turn
    return turn


def test_a_blocked_reply_ends_the_clients_turn_with_the_reason() -> None:
    """A client that hears a finished, empty reply asks again, is blocked
    again, and tells the person only that the model said nothing."""
    said = ""
    with Provider(lambda _request: blocked(said)) as upstream:
        claude = {
            "claude": {
                "extension": "anthropic-api",
                "baseUrl": upstream.url + "/v1",
                "apiKey": "k",
                "model": "claude-fixture",
                "protocol": "chat_completions",
            }
        }
        with Albedo(upstream, providers=claude, name="proxy") as proxy:
            profiles = {
                wire: {
                    **profile,
                    "baseUrl": f"{proxy.base}/extensions/proxy/v1",
                    "apiKey": proxy.connection["token"],
                    "model": "claude/claude-fixture",
                }
                for wire, (profile, _reason) in WIRES.items()
            }
            with Albedo(upstream, providers=profiles, name="client") as client:
                for wire, said in product(WIRES, ("", "Here is the first part")):
                    client.profile = wire
                    session = client.session()
                    _profile, reason = WIRES[wire]
                    expected = f"{reason}\n\n{said}" if said else reason
                    for prompt in ("go", "go on"):
                        earlier = len(upstream.requests)
                        turn = failed_turn(client, session, prompt)
                        assert turn["outcome"]["detail"] == expected, (wire, turn)
                        [asked] = upstream.requests[earlier:]
                        # The explanation is not replayed as the model's words.
                        assert EXPLANATION not in json.dumps(asked["request"])


def named(body: str) -> str:
    """The model a reply names, or the last one a stream names."""
    sent = [line[6:] for line in body.splitlines() if line.startswith("data: {")]
    replies = [json.loads(reply) for reply in sent or [body]]
    parts = [r.get("response") or r.get("message") or r for r in replies]
    return [part["model"] for part in parts if "model" in part][-1]


def test_every_route_names_the_model_that_answered() -> None:
    """The provider says which model answers. A client of any route reads that
    name rather than the one it asked for, and a daemon behind the proxy
    records it for its own requests."""
    asked = "claude/claude-fixture"
    said = [{"role": "user", "content": "hi"}]
    routes = {
        "chat/completions": {"messages": said},
        "messages": {"messages": said, "max_tokens": 64},
        "responses": {"input": "hi"},
    }
    with Provider(lambda _request: text("ok")) as upstream:
        claude = {
            "claude": {
                "extension": "anthropic-api",
                "baseUrl": upstream.url + "/v1",
                "apiKey": "k",
                "model": "claude-fixture",
                "protocol": "chat_completions",
            }
        }
        with Albedo(upstream, providers=claude, name="proxy") as proxy:
            for (route, body), stream in product(routes.items(), (False, True)):
                request = {"model": asked, "stream": stream, **body}
                with proxy.api(f"/extensions/proxy/v1/{route}", request) as response:
                    model = named(response.read().decode())
                assert model == "fixture-model", (route, stream)

            profiles = {
                wire: {
                    **WIRES[wire][0],
                    "baseUrl": f"{proxy.base}/extensions/proxy/v1",
                    "apiKey": proxy.connection["token"],
                    "model": asked,
                }
                for wire in ("messages", "responses")
            }
            with Albedo(upstream, providers=profiles, name="client") as client:
                for wire in profiles:
                    client.profile = wire
                    session = client.session()
                    resource = f"/sessions/{session}/inputs/{operation_id()}"
                    message = {"kind": "message", "text": "hi"}
                    client.api(resource, message, method="PUT").close()
                    client.idle(session)
                    ledger = client.home / "albedo.sqlite"
                    with closing(sqlite3.connect(ledger)) as db:
                        recorded = db.execute(
                            "SELECT model_version FROM provider_requests"
                            " WHERE session = ? AND kind = 'turn'",
                            (session,),
                        ).fetchall()
                    assert recorded == [("fixture-model",)], wire
