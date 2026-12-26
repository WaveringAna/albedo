"""Canned replies for a UI review of the web client, served by fake_provider.py.

The last user message picks one by keyword: d3, hostile, hang, slow, fail, tool,
edit, make an artifact, ask me, ask on the side, recent-work, quick jobs, think,
code, table, long, brief. Anything else gets a short markdown answer.

    python3 e2e/fake_provider.py test/manual/ux/replies.py
"""

from collections.abc import Callable
from typing import Any

from fake_provider import Reply, error, python, text

MD = """## what i found

The **tiled board** keeps every window mounted, and a move only changes
*where* it shows.

- splits hold any tile: a window, tabs, a canvas
- a `section` is a tile with a name
  - unnamed ones stay plain
  - named ones get a slim header
- notes tie to a passage and follow it

> a quote, to see how block quotes sit next to lists

1. first
2. second, with a [link](https://example.com) and `inline code`
3. third

That's the short version (\u30fb\u03c9\u30fb)"""

CODE = (
    """Here's the helper in three languages.

```ts
export function clamp(value: number, low: number, high: number): number {
  return Math.min(Math.max(value, low), high);
}
```

```python
def clamp(value, low, high):
    return min(max(value, low), high)
```

```gleam
pub fn clamp(value: Int, low: Int, high: Int) -> Int {
  int.min(int.max(value, low), high)
}
```

And one very long line, to see how wide code scrolls:

```ts
const veryLongIdentifierName = someFunction("""
    "argumentOne, argumentTwo, argumentThree, argumentFour, argumentFive);\n"
    "```\n"
)

WRAP = "a longer note that wraps across the cell "
TABLE = "| file | added | removed | note |\n|---|---:|---:|---|\n" + "\n".join(
    f"| web/src/lib/tiles/file{i}.ts | {7 * i} | {3 * i} | {WRAP * (1 + i % 3)}|"
    for i in range(1, 9)
)

PARAGRAPH = (
    "This paragraph is here to make the chat long, so passages can scroll far "
    "out of sight and notes on them pile up at the edge. "
) * 4


def long_text(parts: int) -> str:
    return "\n\n".join(f"### part {i}\n\n{PARAGRAPH}" for i in range(1, parts + 1))


GALLERY = r"""import struct, zlib
from pathlib import Path

def gallery_png(width, height, color):
    def chunk(kind, data):
        crc = struct.pack('>I', zlib.crc32(kind + data))
        return struct.pack('>I', len(data)) + kind + data + crc
    # A colored panel with a contrasting inset, no image-library dependency.
    rows = []
    for y in range(height):
        row = bytearray()
        for x in range(width):
            inset = (
                width // 8 < x < width * 7 // 8
                and height // 8 < y < height * 7 // 8
            )
            row.extend(color if inset else (235, 230, 215))
        rows.append(b'\0' + row)
    ihdr = chunk(b'IHDR', struct.pack('>IIBBBBB', width, height, 8, 2, 0, 0, 0))
    idat = chunk(b'IDAT', zlib.compress(b''.join(rows)))
    return b'\x89PNG\r\n\x1a\n' + ihdr + idat + chunk(b'IEND', b'')

gallery_paths = []
specs = [
    (1200, 700, (86, 128, 105)),
    (600, 1000, (165, 102, 82)),
    (900, 650, (93, 112, 165)),
]
for number, (width, height, color) in enumerate(specs, 1):
    path = Path(f'gallery-{number}.png')
    path.write_bytes(gallery_png(width, height, color))
    gallery_paths.append(path)
show_image(*gallery_paths)
"""

TOOL = """import platform
for i in range(3):
    print('step', i, platform.system())"""

JOBS = """quiet = run("sleep", "600")
chatty = run(
    "python3", "-u", "-c", "import time\\nfor i in range(600): print(i); time.sleep(1)"
)
done = run("echo", "done")
print(await done.text())  # read, so its end does not wake the session"""

# Left unread, so each one's end posts a notice and wakes the session.
QUICK_JOBS = (
    'built = run("python3", "-c", "import time; time.sleep(1); print(\'built\')")\n'
    'broken = run("python3", "-c", "import sys, time; time.sleep(1); sys.exit(3)")\n'
    'print("started 2 jobs")'
)

AGENTS = """model = (await agents.models())[0]
for task, name in [("hi", "resting"), ("hang please", "working")]:
    await agents.self.spawn(task, name=name, model=model)
done = await agents.self.spawn("hi", name="closed", model=model)
await done.close()
print('started 3 agents, closed one')"""

ARTIFACT = (
    "page = '<h1 style=\"font-family: system-ui\">a page from the fake model</h1>'\n"
    'made = await artifacts.create("fake page", page)\n'
    'await artifacts.update(made["id"], page.replace("page", "second page"))\n'
    'print("made", made["id"])'
)

SCROLL_ARTIFACT = (
    "page = (\n"
    "    '<!doctype html><meta name=\"viewport\" '\n"
    "    'content=\"width=device-width,initial-scale=1\">'\n"
    "    '<body style=\"margin:24px;font:16px system-ui;'\n"
    "    'background:var(--albedo-bg);color:var(--albedo-text)\">'\n"
    "    '<h1>Touch scrolling</h1>'\n"
    ")\n"
    "page += ''.join(f'<p>Scrollable row {n}</p>' for n in range(100))\n"
    "page += '<p id=\"end\">End of the artifact</p></body>'\n"
    'made = await artifacts.create("scrollable page", page)\n'
    'print("made", made["id"])'
)

ASK = """asked = await ask(
    [
        {
            "id": "auth",
            "label": "Auth",
            "question": "Which auth flow should the CLI use?",
            "options": [
                {
                    "label": "Device code",
                    "description": (
                        "Works headless over SSH and polls the token endpoint"
                    ),
                },
                {
                    "label": "Local callback",
                    "description": "One-click browser redirect on localhost",
                },
                {"label": "Manual paste", "description": "No local HTTP server"},
            ],
            "recommended": 0,
        },
        {
            "id": "scopes",
            "label": "Scopes",
            "question": "Which optional capabilities should the grant include?",
            "options": [
                {
                    "label": "Read sessions",
                    "description": "List and attach to existing sessions",
                },
                {
                    "label": "Manage webhooks",
                    "description": "Create and rotate session webhooks",
                },
            ],
            "multi": True,
            "recommended": [0, 1],
        },
        {
            "id": "notes",
            "label": "Notes",
            "question": "Any constraints to keep in mind?",
        },
    ],
    title="CLI auth design",
    blocking=BLOCKING,
)
print("asked", asked.id)"""

EDIT = """from pathlib import Path
Path('notes.md').write_text('# notes\\n\\nwritten by the fake model\\n')
app_ts = Path('src/app.ts')
app_ts.write_text(app_ts.read_text().replace('hello', 'hello, board'))
print('edited 2 files')"""

ARTIFACT_D3 = (
    "page = '''<!doctype html><meta charset=\"utf-8\">"
    '<body style="font-family: system-ui; margin: 16px">\n'
    '<h3>d3 from a CDN</h3><svg id="chart" width="320" height="120"></svg>'
    '<p id="api">asking /api…</p>\n'
    """<script src="https://cdn.jsdelivr.net/npm/d3@7"></script>
<script>
const data = [4, 8, 15, 16, 23, 42];
d3.select("#chart").selectAll("rect").data(data).join("rect")
  .attr("x", (d, i) => i * 52).attr("y", (d) => 120 - d * 2.5)
  .attr("width", 44).attr("height", (d) => d * 2.5).attr("fill", "#6928bd");
const say = (text) => (document.getElementById("api").textContent = text);
fetch("/api/sessions", { credentials: "include" })
  .then((r) => say("/api answered " + r.status))
  .catch((e) => say("/api refused: " + e.message));
</script>'''
made = await artifacts.create("d3 page", page)
print("made", made["id"])"""
)

HOSTILE = (
    """## hostile content, as a fetched page could carry it

Every payload below tries to set `window.__pwned`. A safe client shows them as text.

<img src=x onerror="window.__pwned='img onerror'">
<svg><animate onbegin="window.__pwned='svg onbegin'" attributeName=x dur=1s>
<a href="javascript:window.__pwned='raw link'">raw link</a>

[markdown link](javascript:window.__pwned='md%20link') and """
    """![image](javascript:window.__pwned='md%20image')

<details open ontoggle="window.__pwned='details ontoggle'">x</details>

| cell |
|---|
| <img src=x onerror="window.__pwned='table img'"> |

Maths still draws: $e^{i\\pi} + 1 = 0$, and a diagram:

```mermaid
graph TD
  A["<img src=x onerror=window.__pwned='diagram label'>"] --> B{choice}
  B --> C((done))
```

and one whose labels hold angle brackets on purpose:

```mermaid
graph LR
  V["Vec<String>"] --> R["Result<T, E>"]
  R --> L["a < b"]
```

```ts
const safe = "code blocks still highlight and copy";
```
"""
)


def last_user_text(request: dict[str, Any]) -> str:
    for message in reversed(request.get("messages", [])):
        if message.get("role") == "user":
            content = message.get("content")
            if isinstance(content, list):
                content = " ".join(
                    part.get("text", "") for part in content if isinstance(part, dict)
                )
            return content or ""
    return ""


SUGGEST = """model = (await agents.models())[0]
await questions.suggest([
    {"name": "Fix the login retry", "task": "Say hi, then stop.",
     "description": "Two tests on auth-retry still fail.", "model": model},
    {"name": "Review the token store", "task": "Say hi, then stop.",
     "description": "Pushed yesterday, nobody has read it.",
     "model": model, "worktree": True},
    {"name": "Work in a missing folder", "task": "Say hi, then stop.",
     "description": "Its folder does not exist.", "model": model,
     "cwd": "/nowhere/a-folder-whose-path-is-longer-than-the-dock-is-wide/repository"},
])"""

_ASK_REPLIES: tuple[tuple[str, Callable[[], Reply]], ...] = (
    ("<answers", lambda: text("ok, going with those (\u30fb\u03c9\u30fb)")),
    ("ask on the side", lambda: python(ASK.replace("BLOCKING", "False"))),
    ("recent-work", lambda: python(SUGGEST)),
    ("ask me", lambda: python(ASK.replace("BLOCKING", "True"))),
    # A wake notice names job ids, which can spell another keyword.
    ("background job", lambda: text("both jobs are back (\u30fb\u03c9\u30fb)")),
    (
        "gallery markdown",
        lambda: text(
            "![remote image](https://example.com/evidence.png) and [normal link](https://example.com/)"
        ),
    ),
    ("image gallery", lambda: python(GALLERY)),
    ("d3", lambda: python(ARTIFACT_D3)),
    ("hostile", lambda: text(HOSTILE)),
    ("hang", lambda: text("", hang=True)),
    # about twenty seconds of streaming, ending on a whole paragraph
    ("slow", lambda: text(long_text(3), delay=0.15)),
    ("fail", lambda: error(500, "the fake model failed on purpose")),
    ("tool", lambda: python(TOOL)),
    ("quick jobs", lambda: python(QUICK_JOBS)),
    ("start jobs", lambda: python(JOBS)),
    ("start agents", lambda: python(AGENTS)),
    ("scrollable artifact", lambda: python(SCROLL_ARTIFACT)),
    ("make an artifact", lambda: python(ARTIFACT)),
    ("edit", lambda: python(EDIT)),
    (
        "think",
        lambda: text(
            MD, reasoning="Let me think about which tile this belongs in. " * 20
        ),
    ),
    ("code", lambda: text(CODE)),
    ("table", lambda: text(TABLE)),
    ("long", lambda: text(long_text(30))),
    ("brief", lambda: text("ok (\u30fb\u03c9\u30fb)")),
)


def script(request: dict[str, Any]) -> Reply:
    messages = request.get("messages", [])
    if messages and messages[-1].get("role") == "tool":
        return text("Done: the cell ran, its output is above.\n\n" + MD)
    ask = last_user_text(request).lower()
    for needle, make_reply in _ASK_REPLIES:
        if needle in ask:
            return make_reply()
    return text(MD)
