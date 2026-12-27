"""Clips reach a model through each boundary a restart can cut.

What clips a model is sent, how they are copied, budgeted, priced and shaken
out is checked in process: packages/albedo_model/test (readable_media_test,
media_budget_test, clip_fps_test), apps/albedo/test/albedo/runtime/
media_copies_test.gleam and apps/albedo/test/albedo/kernel. Only a real daemon
shows the two process boundaries clips cross: a clip uploaded over HTTP is
served back and still sent after a restart, and a clip a cell shows
while no daemon listens waits in the kernel's outbox and lands once a new
daemon claims the cell. OpenCode Go picks the Gemini wire from the model's
name; the models.dev catalogue says the model reads audio and video. A fake
ffmpeg on the daemon's PATH fails every encode, so each clip is sent as it is.

Which bytes a `Range` header selects is checked against RFC 9110 in
packages/albedo_web/test/byte_range_test.gleam. The property here covers what
only the served route shows: the status, `Content-Range`, `Content-Length` and
bytes of stored clips, `If-Range`, and the `edge` query.
"""

import base64
import json
import os
import urllib.error
from collections.abc import Callable, Generator
from contextlib import contextmanager
from dataclasses import dataclass
from typing import Any

from hypothesis import example, given, settings
from hypothesis import strategies as st

import hypothesis_profiles
from harness import (
    Albedo,
    Provider,
    Reply,
    cell_result,
    operation_id,
    python,
    text,
    wait_until,
)

GEMINI = "gemini-media-fixture"
MODALITIES = {GEMINI: ["text", "image", "audio", "video"]}
MODELS_DEV = {
    "fixture": {
        "id": "fixture",
        "name": "Fixture",
        "api": "http://127.0.0.1",
        "models": {
            model: {
                "limit": {"context": 200000, "output": 4096},
                "modalities": {"input": modalities, "output": ["text"]},
            }
            for model, modalities in MODALITIES.items()
        },
    }
}
FFMPEG = "#!/bin/sh\nexit 1\n"


def webm() -> bytes:
    """An EBML header naming WebM, then a segment that runs to the end."""
    doctype = b"\x42\x82\x84webm"
    segment = b"\xec\x81\x00"
    return (
        b"\x1a\x45\xdf\xa3"
        + bytes([0x80 | len(doctype)])
        + doctype
        + b"\x18\x53\x80\x67"
        + bytes([0x80 | len(segment)])
        + segment
    )


def long_webm(size: int) -> bytes:
    """A WebM whose segment, of unknown size, runs `size` bytes."""
    doctype = b"\x42\x82\x84webm"
    return (
        b"\x1a\x45\xdf\xa3"
        + bytes([0x80 | len(doctype)])
        + doctype
        + b"\x18\x53\x80\x67\x01\xff\xff\xff\xff\xff\xff\xff"
        + b"\x00" * size
    )


def mp3(frames: int) -> bytes:
    """MPEG-1 layer III frames at 128 kbps and 44.1 kHz, silent."""
    return (b"\xff\xfb\x90\x64" + b"\x00" * 413) * frames


WEBM = webm()
WEBM_DATA = base64.b64encode(WEBM).decode()
# past a picture's 5 MiB bound, within a clip's 20 MiB.
LONG_MP3 = mp3(15_000)
LONG_MP3_DATA = base64.b64encode(LONG_MP3).decode()


def answered(request: dict[str, Any]) -> bool:
    """Whether the request carries a tool result, on the Gemini or Messages wire."""
    return "functionResponse" in json.dumps(request) or '"tool_result"' in json.dumps(
        request
    )


def asking(provider: Provider, words: str) -> list[dict[str, Any]]:
    """The requests whose conversation holds `words`."""
    return [
        request["request"]
        for request in provider.requests
        if words in json.dumps(request["request"])
    ]


def inline_parts(request: dict[str, Any]) -> list[dict[str, Any]]:
    """Every Gemini part of a request that carries inline data."""
    return [
        part
        for content in request["contents"]
        for part in content["parts"]
        if "inlineData" in part
    ]


def inline(request: dict[str, Any]) -> list[tuple[str, str]]:
    """Every Gemini inline part of a request, as (MIME type, base64)."""
    return [
        (part["inlineData"]["mimeType"], part["inlineData"]["data"])
        for part in inline_parts(request)
    ]


def ranged_webm(size: int) -> bytes:
    """A WebM of exactly `size` bytes, at least 17, whose segment holds bytes
    that differ from their neighbours, so a range cut one byte off shows."""
    doctype = b"\x42\x82\x84webm"
    header = b"\x1a\x45\xdf\xa3" + bytes([0x80 | len(doctype)]) + doctype
    # a one-byte size holds up to 126. past that the size is left unknown.
    known = size - len(header) - 5
    segment = (
        bytes([0x80 | known])
        if 0 <= known <= 126
        else b"\x01\xff\xff\xff\xff\xff\xff\xff"
    )
    head = header + b"\x18\x53\x80\x67" + segment
    return head + bytes((i * 31 + 7) % 251 for i in range(size - len(head)))


# The smallest clip the upload check takes, sizes either side of base64's
# three-byte groups, the largest segment with a one-byte size, and one past
# 64 KiB.
RANGED_SIZES = (17, 18, 19, 143, 65_537)


@dataclass(frozen=True)
class Span:
    """`first-last`, which RFC 9110 calls invalid when last < first."""

    first: int
    last: int


@dataclass(frozen=True)
class From:
    """Open-ended byte range `first-`."""

    first: int


@dataclass(frozen=True)
class Suffix:
    """Suffix byte range `-length`."""

    length: int


Spec = Span | From | Suffix


@dataclass(frozen=True)
class RangeCase:
    clip: int
    edge: bool
    header: bytes | None
    # the ranges asked for when the header is one valid byte range.
    spec: Spec | None
    if_range: str | None
    other: dict[str, str]


def covers(spec: Spec, length: int, position: int) -> bool:
    """RFC 9110 section 14.1.2: whether one range covers a position of a
    representation of `length` bytes."""
    if isinstance(spec, Span):
        return spec.first <= position <= spec.last
    if isinstance(spec, From):
        return spec.first <= position
    return position >= length - spec.length


def expected_range(case: RangeCase, length: int) -> tuple[int, list[int]]:
    """The status and the positions served, from RFC 9110: an `If-Range`
    that cannot match (the route sends no validator) or a header the server
    may ignore gets the whole body; one valid range gets the positions it
    covers, or 416 when it covers none. No uploaded clip is empty, so a
    suffix always covers a position or is zero-length."""
    if case.spec is None or case.if_range is not None:
        return 200, []
    if isinstance(case.spec, Span) and case.spec.last < case.spec.first:
        return 200, []
    positions = [p for p in range(length) if covers(case.spec, length, p)]
    return (206 if positions else 416), positions


def render_spec(spec: Spec, zeros: int) -> str:
    def position(n: int) -> str:
        return "0" * zeros + str(n)

    if isinstance(spec, Span):
        return position(spec.first) + "-" + position(spec.last)
    if isinstance(spec, From):
        return position(spec.first) + "-"
    return "-" + position(spec.length)


MALFORMED = (
    "bytes",
    "bytes=",
    "bytes=,",
    "bytes= , ,",
    "bytes=-",
    "=0-1",
    "bytes==0-1",
    "bytes 0-1",
    "bytes:0-1",
    "bytes =0-1",
    "bytes=0 -1",
    "bytes=0- 1",
    "bytes=+0-1",
    "bytes=0-+1",
    "bytes=-+1",
    "bytes=--1",
    "bytes=0--1",
    "bytes=0-1-2",
    "bytes=x-1",
    "bytes=0x1-2",
    "bytes=1e3-",
    "bytes=1.0-2",
    "bytes=0-1;q=1",
    "bytes=\u0661-\u0662",
    "bytes=\u22121",
    "bytes=0\u00a0-1",
)


@st.composite
def range_cases(draw: st.DrawFn, sizes: tuple[int, ...]) -> RangeCase:
    clip = draw(st.sampled_from(range(len(sizes))))
    length = sizes[clip]
    position = st.one_of(
        st.integers(0, length + 2),
        st.integers(max(0, length - 3), length + 3),
        st.integers(0, 3),
        st.integers(10**20, 10**20 + 9),
    )
    spec = st.one_of(
        st.builds(Span, position, position),
        st.builds(From, position),
        st.builds(Suffix, position),
    )
    unit = draw(st.sampled_from(("bytes", "Bytes", "BYTES")))
    pad = draw(st.sampled_from(("", " ", "\t", " \t ")))
    zeros = draw(st.integers(0, 2))
    empty = draw(st.booleans())

    def range_set(specs: list[Spec]) -> str:
        elements = [render_spec(item, zeros) for item in specs]
        if empty:
            elements = ["", *elements, ""]
        return (pad + "," + pad).join(elements)

    kind = draw(st.sampled_from(("one", "one", "one", "several", "unit", "bad")))
    one: Spec | None = None
    header: str | None
    if kind == "one":
        one = draw(spec)
        header = unit + "=" + pad + range_set([one]) + pad
    elif kind == "several":
        header = unit + "=" + range_set(draw(st.lists(spec, min_size=2, max_size=4)))
    elif kind == "unit":
        other = draw(st.sampled_from(("items", "byte", "bytess", "none", "")))
        header = other + "=" + range_set([draw(spec)])
    else:
        header = draw(st.sampled_from(MALFORMED))
    if draw(st.integers(0, 9)) == 0:
        header, one = None, None
    if_range = draw(
        st.one_of(
            st.none(),
            st.none(),
            st.none(),
            st.sampled_from(('"x"', 'W/"x"', "Wed, 21 Oct 2015 07:28:00 GMT")),
        )
    )
    # validators this route never sends, so neither condition can fail.
    other = draw(
        st.dictionaries(
            st.sampled_from(("If-None-Match", "If-Modified-Since")),
            st.sampled_from(('"x"', "Wed, 21 Oct 2015 07:28:00 GMT")),
            max_size=2,
        )
    )
    return RangeCase(
        clip=clip,
        edge=draw(st.booleans()),
        header=None if header is None else header.encode(),
        spec=one,
        if_range=if_range,
        other=other,
    )


@contextmanager
def start(
    model: str, script: Callable[[dict[str, Any]], Reply]
) -> Generator[tuple[Albedo, Provider]]:
    """A daemon offline but for the provider, which serves `model` from a
    models catalog, with ffmpeg replaced by FFMPEG."""
    provider = Provider(
        script, catalog={"data": [{"id": model_id} for model_id in MODALITIES]}
    )

    def offline(app: Albedo) -> None:
        (app.home / "models.json").write_text(json.dumps(MODELS_DEV))
        (app.home / "models.json.index").unlink(missing_ok=True)
        app.write_extensions({"models": {"refreshHours": 0}})
        tools = app.root / "media-tools"
        tools.mkdir(exist_ok=True)
        (tools / "ffmpeg").write_text(FFMPEG)
        (tools / "ffmpeg").chmod(0o755)
        app.env["PATH"] = str(tools) + os.pathsep + app.env["PATH"]

    app = Albedo(
        provider,
        providers={
            "go": {
                "extension": "opencode-go",
                "baseUrl": provider.url,
                "apiKey": "go-key",
                "model": model,
                "protocol": "chat_completions",
            },
        },
        prepare=offline,
    )
    with provider, app:
        yield app, provider


def attach(app: Albedo, session: str, mime: str, data: str) -> Any:
    return app.api(
        f"/sessions/{session}/inputs/{operation_id()}",
        {
            "kind": "message",
            "text": "listen",
            "images": [{"mime_type": mime, "data": data}],
        },
        method="PUT",
    )


def test_uploaded_clips_are_served_and_reload_after_a_restart() -> None:
    with start(GEMINI, lambda request: text("ok")) as (app, provider):
        session = app.session()
        with attach(app, session, "video/webm", WEBM_DATA) as response:
            assert response.status == 202
        app.idle(session)
        attach(app, session, "audio/mpeg", LONG_MP3_DATA).close()
        app.idle(session)

        [image, long] = [
            part["image"]
            for entry in app.history(session)["items"]
            if entry["kind"] == "user"
            for part in entry["content"]
            if part["kind"] == "image"
        ]
        assert long["original_bytes"] == len(LONG_MP3)
        assert (
            image["mime_type"],
            image["width"],
            image["height"],
            image["original_bytes"],
        ) == ("video/webm", 0, 0, len(WEBM))
        url = image["reference"]["url"]
        for query in ("", "?edge=256"):
            with app.api(url + query) as response:
                assert response.headers["content-type"] == "video/webm"
                assert response.read() == WEBM

        app.restart()
        with app.api(f"/sessions/{session}/media") as response:
            held = json.load(response)["clips_held"]
        assert held == len(WEBM_DATA) + len(LONG_MP3_DATA)
        app.prompt(session, "once more").close()
        app.idle(session)
        assert inline(asking(provider, "once more")[-1]) == [
            ("video/webm", WEBM_DATA),
            ("audio/mpeg", LONG_MP3_DATA),
        ]
        with app.api(url) as response:
            assert response.read() == WEBM
        with app.api(long["reference"]["url"]) as response:
            assert response.read() == LONG_MP3


def test_stored_clips_answer_byte_ranges_as_rfc_9110_says() -> None:
    with start(GEMINI, lambda request: text("ok")) as (app, _):
        session = app.session()
        clips = [ranged_webm(size) for size in RANGED_SIZES]
        app.api(
            f"/sessions/{session}/inputs/{operation_id()}",
            {
                "kind": "message",
                "text": "listen",
                "images": [
                    {"mime_type": "video/webm", "data": base64.b64encode(clip).decode()}
                    for clip in clips
                ],
            },
            method="PUT",
        ).close()
        app.idle(session)
        urls = [
            part["image"]["reference"]["url"]
            for entry in app.history(session)["items"]
            if entry["kind"] == "user"
            for part in entry["content"]
            if part["kind"] == "image"
        ]
        assert len(urls) == len(clips)
        reached: set[tuple[int, int, bool]] = set()

        @settings(max_examples=hypothesis_profiles.cases(100))
        @given(range_cases(RANGED_SIZES))
        # the first parser served these whole, served a signed position, and
        # served a range under an If-Range this route can never match.
        @example(RangeCase(0, False, b"bytes=-0", Suffix(0), None, {}))
        @example(RangeCase(0, False, b"bytes=17-", From(17), None, {}))
        @example(RangeCase(0, False, b"bytes=+1-2", None, None, {}))
        @example(RangeCase(0, False, b"bytes=1-2", Span(1, 2), '"x"', {}))
        def served(case: RangeCase) -> None:
            clip = clips[case.clip]
            headers: dict[str, Any] = dict(case.other)
            if case.header is not None:
                headers["Range"] = case.header
            if case.if_range is not None:
                headers["If-Range"] = case.if_range
            url = _with_edge(urls[case.clip], case.edge)
            try:
                with app.api(url, headers=headers) as response:
                    status, fields, body = (
                        response.status,
                        response.headers,
                        response.read(),
                    )
            except urllib.error.HTTPError as refused:
                status, fields, body = refused.code, refused.headers, refused.read()
            want, positions = expected_range(case, len(clip))
            reached.add((status, case.clip, case.edge))
            assert status == want, body[:200]
            assert int(fields["content-length"]) == len(body)
            assert fields["accept-ranges"] == "bytes"
            if status == 200:
                assert fields["content-range"] is None
                assert body == clip
            elif status == 206:
                assert (
                    fields["content-range"]
                    == f"bytes {positions[0]}-{positions[-1]}/{len(clip)}"
                )
                assert fields["content-type"] == "video/webm"
                assert body == clip[positions[0] : positions[-1] + 1]
            else:
                assert fields["content-range"] == f"bytes */{len(clip)}"
                assert body == b""

        served()
        _check_media_caching(app, urls[0], clips[0])
        if hypothesis_profiles.PROFILE == "gate":
            # the gate's seed must reach every answer, clip, and edge query.
            for index, values in enumerate(
                ({200, 206, 416}, set(range(len(clips))), {False, True})
            ):
                assert {key[index] for key in reached} == values


def _with_edge(url: str, edge: bool) -> str:
    if not edge:
        return url
    sep = "&" if "?" in url else "?"
    return f"{url}{sep}edge=256"


def _check_media_caching(app: Albedo, url: str, clip: bytes) -> None:
    with app.api(url) as first:
        tag = first.headers["etag"]
        assert tag and tag.startswith('"') and tag.endswith('"')
        assert "immutable" in first.headers["cache-control"]
    with app.api(url, headers={"If-None-Match": tag}) as cached:
        assert cached.status == 304
        assert cached.read() == b""
    with app.api(url, headers={"Range": "bytes=0-3", "If-Range": tag}) as ranged:
        assert ranged.status == 206
        assert ranged.read() == clip[:4]


def test_a_clip_a_cell_shows_while_albedo_is_down_survives_its_recovery() -> None:
    # the kernel holds the parts in its outbox while no daemon listens.
    video = long_webm(5 * 1024 * 1024)
    with start(GEMINI, lambda request: text("ok")) as (app, provider):
        clip, started, release, queued = (
            app.root / "down.webm",
            app.root / "down.started",
            app.root / "down.release",
            app.root / "down.queued",
        )
        clip.write_bytes(video)
        code = (
            "import asyncio, json, pathlib, sys\n"
            f"pathlib.Path({str(started)!r}).touch()\n"
            f"while not pathlib.Path({str(release)!r}).exists():\n"
            "    await asyncio.sleep(0.05)\n"
            "link = sys.modules['albedo_cells'].STATE.link\n"
            "async def watch_outbox():\n"
            "    while True:\n"
            "        with link.lock:\n"
            "            pending = link.outbox.pending()\n"
            "        has_blob = any(payload is not None for _, _, payload in pending)\n"
            "        has_done = any(\n"
            "            json.loads(data).get('type') == 'done'\n"
            "            for _, data, _ in pending\n"
            "        )\n"
            "        if has_blob and has_done:\n"
            f"            pathlib.Path({str(queued)!r}).touch()\n"
            "            return\n"
            "        await asyncio.sleep(0.02)\n"
            "asyncio.create_task(watch_outbox())\n"
            f"show_media({str(clip)!r})\n"
            "print('shown while albedo was down')"
        )
        provider.script = lambda request: (
            text("seen") if answered(request) else python(code)
        )
        session = app.session()
        app.prompt(session, "show it while down").close()
        wait_until(started.exists, 30, "the cell never started")

        def finish(_: Albedo) -> None:
            release.touch()
            wait_until(
                queued.exists,
                30,
                "the cell never queued its clip in the kernel outbox",
            )

        app.restart(crash=True, prepare=finish)
        app.idle(session)

        [entry] = [
            entry for entry in app.history(session)["items"] if entry["kind"] == "tool"
        ]
        result = cell_result(
            next(part["value"] for part in entry["content"] if part["kind"] == "json")
        )
        assert result["status"] == "ok"
        assert "shown while albedo was down" in result["output"]
        assert result.get("image_errors", []) == []
        [shown] = [
            part["image"] for part in entry["content"] if part["kind"] == "image"
        ]
        with app.api(shown["reference"]["url"]) as response:
            assert response.read() == video
