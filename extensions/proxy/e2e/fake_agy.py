"""An ACP agent that can only answer by calling the supplied MCP server."""

import http.client
import json
import os
import sys
import threading
from contextlib import closing
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit


def send(**fields: Any) -> None:
    print(json.dumps({"jsonrpc": "2.0", **fields}), flush=True)


def python(url: str, code: str) -> str:
    call = {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "tools/call",
        "params": {"name": "python", "arguments": {"code": code}},
    }
    target = urlsplit(url)
    with closing(
        http.client.HTTPConnection("127.0.0.1", target.port, timeout=20)
    ) as conn:
        conn.request(
            "POST", target.path, json.dumps(call), {"Content-Type": "application/json"}
        )
        with conn.getresponse() as response:
            text = json.load(response)["result"]["content"][0]["text"]
    return json.loads(text.splitlines()[0])["output"].strip()


def cell(prompt: list[dict[str, Any]]) -> str:
    last = prompt[-1]["text"]
    if "block" in last:
        return "from pathlib import Path; Path('busy').touch(); await asyncio.sleep(60)"
    if "reopen" in last:
        assert "agent saw 42" in json.dumps(prompt)
        return "print(n + 1)"
    if "increment" in last:
        return "n += 2; Path('result').write_text(str(n)); print(n)"
    return "from pathlib import Path; n = 40; print(Path.cwd())"


def respond(prompt: list[dict[str, Any]], url: str, workspace: str) -> None:
    launch = [os.getpid(), str(Path.cwd()), workspace]
    (Path.home() / "agent-launch").write_text(json.dumps(launch))
    answer = python(url, cell(prompt))
    update = {
        "sessionUpdate": "agent_message_chunk",
        "content": {"type": "text", "text": f"agent saw {answer}"},
    }
    send(
        method="session/update",
        params={"sessionId": "remote", "update": update},
    )


def main() -> None:
    url = workspace = mode = ""
    blocked = None
    for line in sys.stdin:
        frame = json.loads(line)
        method = frame.get("method")
        params = frame.get("params", {})
        result: dict[str, Any] = {}
        if method == "initialize":
            result = {
                "protocolVersion": 1,
                "agentCapabilities": {"mcpCapabilities": {"http": True}},
            }
        elif method == "session/new":
            workspace = params["cwd"]
            url = params["mcpServers"][0]["url"]
            result = {
                "sessionId": "remote",
                "configOptions": [{"id": "mode", "currentValue": "default"}],
            }
        elif method == "session/set_config_option":
            assert params["configId"] == "mode"
            mode = params["value"]
        elif method == "session/cancel" and blocked is not None:
            (Path.home() / "cancelled").touch()
            send(id=blocked, result={"stopReason": "cancelled"})
            blocked = None
        elif method == "session/prompt":
            assert mode == "plan"
            if "block" in params["prompt"][-1]["text"]:
                blocked = frame["id"]
                threading.Thread(
                    target=python, args=(url, cell(params["prompt"])), daemon=True
                ).start()
                continue
            respond(params["prompt"], url, workspace)
            result = {"stopReason": "end_turn"}
        if "id" in frame:
            send(id=frame["id"], result=result)


if __name__ == "__main__":
    if "private" in sys.argv:
        (Path.home() / "private-launched").touch()
    main()
