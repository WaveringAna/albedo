import builtins

from albedo_api import HostError, HostSlot, PythonApi, Record, scoped_host


class Hook(Record):
    id: str
    session: str
    name: str
    enabled: bool
    url: str
    intake_url: str | None
    signature_header: str
    signature_prefix: str
    revision: int


_STATE = HostSlot("webhooks")


async def _secret_reply(method: str, args: dict[str, object]) -> Record:
    value = await _STATE.dict_reply(method, args)
    hook = value["hook"]
    secret = value["secret"]
    if not isinstance(hook, dict) or not isinstance(secret, str):
        raise TypeError(f"malformed {method} reply")
    return Record({"hook": Hook(hook), "secret": secret})


# Edit signatures and docstrings here. test/checks/generate.py replaces each
# marked statement. For a new method, put `...` below `# generated`.
class Webhooks:
    async def list(self) -> builtins.list[Hook]:
        """Hooks targeting this session; a sender posts to `intake_url`. Agent
        management requires human opt-in."""
        # generated
        return await _STATE.records("webhooks.list", {}, Hook)

    async def delivery(self, id: str) -> Record:
        """Read one accepted payload for this session, even without management
        permission."""
        # generated
        return Record(await _STATE.dict_reply("webhooks.delivery", {"id": id}))

    async def create(self, name: str, secret: str | None = None) -> Record:
        """Create a signed endpoint; returns a generated secret when omitted."""
        # generated
        return await _secret_reply("webhooks.create", {"name": name, "secret": secret})

    async def rotate(
        self, id: str, *, revision: int, secret: str | None = None
    ) -> Record:
        # generated
        return await _secret_reply(
            "webhooks.rotate", {"id": id, "revision": revision, "secret": secret}
        )

    async def configure(
        self, id: str, *, revision: int, header: str, prefix: str = "sha256="
    ) -> Hook:
        # generated
        return Hook(
            await _STATE.dict_reply(
                "webhooks.configure",
                {"id": id, "revision": revision, "header": header, "prefix": prefix},
            )
        )

    async def enable(self, id: str, *, revision: int) -> Hook:
        # generated
        return Hook(
            await _STATE.dict_reply("webhooks.enable", {"id": id, "revision": revision})
        )

    async def disable(self, id: str, *, revision: int) -> Hook:
        # generated
        return Hook(
            await _STATE.dict_reply(
                "webhooks.disable", {"id": id, "revision": revision}
            )
        )

    async def delete(self, id: str, *, revision: int) -> Hook:
        # generated
        return Hook(
            await _STATE.dict_reply("webhooks.delete", {"id": id, "revision": revision})
        )


class WebhookError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = scoped_host(api.host, WebhookError)
    return {"webhooks": Webhooks(), "WebhookError": WebhookError}
