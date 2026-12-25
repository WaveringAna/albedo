import base64
import contextlib
import os
import stat
from pathlib import Path

from albedo_api import HostError, HostSlot, PythonApi, reply_as, scoped_host

MAX_ATTACHMENT_BYTES: int = 25 * 1024 * 1024
STAGE_CHUNK_BYTES: int = 2 * 1024 * 1024
MAX_FILENAME_BYTES: int = 255

type AttachmentSource = str | os.PathLike[str] | bytes | bytearray | memoryview


_STATE = HostSlot("photon")


def _invalid(message: str) -> PhotonError:
    return PhotonError("photon", message)


async def _call_str(method: str, args: dict[str, object]) -> str:
    return reply_as(str, await _STATE(method, args), method)


def _validate_filename(name: object) -> str:
    if not isinstance(name, str) or not name.strip():
        raise _invalid("attachment needs a filename")
    if name in {".", ".."}:
        raise _invalid("attachment filename is invalid")
    if len(name.encode("utf-8")) > MAX_FILENAME_BYTES:
        raise _invalid("attachment filename exceeds 255 bytes")
    if any(ord(ch) < 32 or ord(ch) == 127 or ch in {"/", "\\"} for ch in name):
        raise _invalid(
            "attachment filename must be a plain name without path separators "
            "or control characters"
        )
    return name


def _validate_key(key: object) -> str | None:
    if key is None:
        return None
    if not isinstance(key, str) or not key.strip():
        raise _invalid("send key must be nonempty")
    return key


def _validate_bool(value: object, param: str) -> bool:
    if type(value) is not bool:
        raise _invalid(f"{param} must be a bool")
    return value


def _validate_message_ref(message_ref: object) -> str:
    if not isinstance(message_ref, str) or not message_ref.strip():
        raise _invalid("message_ref must be a nonempty string")
    return message_ref


async def _discard(upload_id: str) -> None:
    with contextlib.suppress(HostError, RuntimeError):
        await _STATE("photon.discard_attachment", {"upload_id": upload_id})


async def _stage_chunk(
    upload_id: str | None, offset: int, chunk: bytes | memoryview
) -> str:
    args: dict[str, object] = {
        "offset": offset,
        "data": base64.b64encode(chunk).decode("ascii"),
    }
    if upload_id is not None:
        args["upload_id"] = upload_id
    return await _call_str("photon.stage_attachment", args)


async def _stage_buffer(view: memoryview) -> str:
    total = len(view)
    if total == 0:
        raise _invalid("attachment must be nonempty")
    if total > MAX_ATTACHMENT_BYTES:
        raise _invalid("attachment exceeds 25 MiB limit")
    upload_id: str | None = None
    offset = 0
    try:
        while offset < total:
            chunk = view[offset : offset + STAGE_CHUNK_BYTES]
            upload_id = await _stage_chunk(upload_id, offset, chunk)
            offset += len(chunk)
    except BaseException:
        if upload_id is not None:
            await _discard(upload_id)
        raise
    assert upload_id is not None
    return upload_id


def _resolve_path(raw_path: str) -> Path:
    return Path(raw_path).expanduser().resolve()


def _open_regular_file(path: Path) -> int:
    try:
        descriptor = os.open(str(path), os.O_RDONLY | getattr(os, "O_NONBLOCK", 0))
    except OSError as exc:
        raise _invalid(f"could not open attachment {path}: {exc.strerror}") from exc
    try:
        info = os.fstat(descriptor)
    except OSError as exc:
        os.close(descriptor)
        raise _invalid(f"could not stat attachment {path}: {exc.strerror}") from exc
    if not stat.S_ISREG(info.st_mode):
        os.close(descriptor)
        raise _invalid(f"{path} is not a regular file")
    if info.st_size == 0:
        os.close(descriptor)
        raise _invalid(f"{path.name} is empty")
    if info.st_size > MAX_ATTACHMENT_BYTES:
        os.close(descriptor)
        raise _invalid(f"{path.name} exceeds 25 MiB limit")
    return descriptor


async def _stage_path(path: Path) -> str:
    descriptor = _open_regular_file(path)
    upload_id: str | None = None
    offset = 0
    with os.fdopen(descriptor, "rb") as handle:
        try:
            while chunk := handle.read(STAGE_CHUNK_BYTES):
                if offset + len(chunk) > MAX_ATTACHMENT_BYTES:
                    raise _invalid(f"{path.name} exceeds 25 MiB limit")
                upload_id = await _stage_chunk(upload_id, offset, chunk)
                offset += len(chunk)
        except BaseException:
            if upload_id is not None:
                await _discard(upload_id)
            raise
    if upload_id is None:
        raise _invalid(f"{path.name} is empty")
    return upload_id


async def _prepare_attachment(
    file: AttachmentSource, name: str | None
) -> tuple[str, str]:
    if isinstance(file, (bytes, bytearray, memoryview)):
        if name is None:
            raise _invalid("name is required when sending raw bytes")
        filename = _validate_filename(name)
        upload_id = await _stage_buffer(memoryview(file).cast("B"))
        return upload_id, filename
    if isinstance(file, (str, os.PathLike)):
        raw_path = os.fspath(file)
        if not isinstance(raw_path, str) or not raw_path.strip():
            raise _invalid("file path must be nonempty text")
        resolved = _resolve_path(raw_path)
        filename = _validate_filename(resolved.name if name is None else name)
        upload_id = await _stage_path(resolved)
        return upload_id, filename
    raise _invalid("file must be a path or bytes")


class Photon:
    async def send(self, text: str, *, key: str | None = None) -> str:
        """Send an iMessage to the paired chat without an incoming message reference.

        Pass a stable key to make retries idempotent: repeating the same key
        and text returns the stored message GUID without sending again.
        """
        args: dict[str, object] = {"text": text}
        if key is not None:
            args["key"] = key
        return await _call_str("photon.send", args)

    async def reply(self, message_ref: str, text: str, *, thread: bool = False) -> str:
        """Reply to an incoming iMessage in the paired chat; return the sent GUID.

        thread=True shows the reply under the message it answers.
        """
        return await _call_str(
            "photon.reply", {"guid": message_ref, "text": text, "thread": thread}
        )

    async def send_file(
        self,
        file: AttachmentSource,
        *,
        name: str | None = None,
        key: str | None = None,
        audio: bool = False,
    ) -> str:
        """Send a file attachment (up to 25 MiB) to the paired iMessage chat.

        Accepts a local file path or raw bytes (bytes/bytearray/memoryview).
        name overrides a path's basename and is required when passing raw bytes.
        Pass a stable key to make retries idempotent, and audio=True for a
        voice message. Returns the sent message GUID.
        """
        validated_key = _validate_key(key)
        validated_audio = _validate_bool(audio, "audio")
        upload_id, filename = await _prepare_attachment(file, name)
        args: dict[str, object] = {
            "upload_id": upload_id,
            "filename": filename,
            "audio": validated_audio,
        }
        if validated_key is not None:
            args["key"] = validated_key
        return await _call_str("photon.send_file", args)

    async def reply_file(
        self,
        message_ref: str,
        file: AttachmentSource,
        *,
        name: str | None = None,
        thread: bool = False,
        audio: bool = False,
    ) -> str:
        """Reply to an incoming iMessage with a file attachment (up to 25 MiB).

        Shares the single-reply reservation with photon.reply. Accepts a local
        file path or raw bytes (with name= required for raw bytes). thread=True
        threads the attachment under the message it answers; audio=True sends
        it as a voice message. Returns the sent message GUID.
        """
        validated_ref = _validate_message_ref(message_ref)
        validated_thread = _validate_bool(thread, "thread")
        validated_audio = _validate_bool(audio, "audio")
        upload_id, filename = await _prepare_attachment(file, name)
        return await _call_str(
            "photon.reply_file",
            {
                "guid": validated_ref,
                "upload_id": upload_id,
                "filename": filename,
                "thread": validated_thread,
                "audio": validated_audio,
            },
        )

    async def react(self, message_ref: str, emoji: str) -> str:
        """Add a Tapback to a paired incoming message and return its GUID."""
        return await _call_str("photon.react", {"guid": message_ref, "emoji": emoji})


class PhotonError(HostError):
    pass


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = scoped_host(api.host, PhotonError)
    return {"photon": Photon(), "PhotonError": PhotonError}
