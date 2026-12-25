from albedo_api import HostError, HostSlot, PythonApi, reply_as, scoped_host

PLATFORMS: tuple[str, ...] = ("darwin",)


_STATE = HostSlot("macos_messages")


async def _call_list(method: str, args: dict[str, object]) -> list[dict[str, object]]:
    return reply_as(list, await _STATE(method, args), method)


class Messages:
    async def status(self) -> dict[str, object]:
        """Inspect macOS Messages readiness, database/Contacts access, and scopes."""
        return await _STATE.dict_reply("macos_messages.status", {})

    async def contacts(
        self, query: str | None = None, *, limit: int = 20
    ) -> list[dict[str, object]]:
        """Search in-scope Apple Contacts by name, nickname, organization, or handle."""
        args: dict[str, object] = {"limit": limit}
        if query is not None:
            args["query"] = query
        return await _call_list("macos_messages.contacts", args)

    async def chats(
        self, limit: int = 20, *, query: str | None = None
    ) -> list[dict[str, object]]:
        """List recent in-scope macOS Messages chats, matching contact names too."""
        args: dict[str, object] = {"limit": limit}
        if query is not None:
            args["query"] = query
        return await _call_list("macos_messages.chats", args)

    async def read(
        self,
        chat: str,
        limit: int = 20,
        *,
        before: str | None = None,
        after: str | None = None,
    ) -> dict[str, object]:
        """Read messages from an in-scope chat by alias, handle, or GUID."""
        args: dict[str, object] = {"chat": chat, "limit": limit}
        if before is not None:
            args["before"] = before
        if after is not None:
            args["after"] = after
        return await _STATE.dict_reply("macos_messages.read", args)

    async def search(
        self,
        query: str,
        *,
        chat: str | None = None,
        limit: int = 20,
    ) -> list[dict[str, object]]:
        """Search message text across in-scope chats or one specified chat."""
        args: dict[str, object] = {"query": query, "limit": limit}
        if chat is not None:
            args["chat"] = chat
        return await _call_list("macos_messages.search", args)

    async def send(
        self,
        to: str,
        text: str,
        *,
        service: str | None = None,
        key: str | None = None,
    ) -> dict[str, object]:
        """Send a text message as you via Messages.app to an in-scope target.

        Pass service='iMessage', 'SMS', or 'RCS' when addressing a direct handle,
        and pass a stable key to make retries idempotent without double-sending.
        """
        args: dict[str, object] = {"to": to, "text": text}
        if service is not None:
            args["service"] = service
        if key is not None:
            args["key"] = key
        return await _STATE.dict_reply("macos_messages.send", args)


class MessagesError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = scoped_host(api.host, MessagesError)
    return {"messages": Messages(), "MessagesError": MessagesError}
