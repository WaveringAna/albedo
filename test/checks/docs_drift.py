#!/usr/bin/env python3
"""Checks repository docs against the tree, so a renamed command, flag, file or heading
fails here.

    python3 test/checks/docs_drift.py

Check local Markdown links (including keeping bundled skill links inside
apps/albedo/priv/skills/), wiki heading levels, wiki index coverage, and CLI
`--flag` invocations in AGENTS.md, robot-docs/*.md, and SKILL.md files.
In the user guides (the pages site/src/docs/nav.mjs lists under
"guide"), every `/command` must be declared somewhere in the daemon or a client,
every `--flag` of an `albedo` command must be a flag the CLI defines, an extension
called on or off by default must be so in the registry, and a repository path in
a code span must exist.
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DOCS = ROOT / "docs"
WIKI = ROOT / "robot-docs"
WIKI_INDEX = WIKI / "README.md"
REGISTRY = ROOT / "apps/albedo/src/albedo/assembly/composition/extensions.gleam"
# Where a slash command or a CLI flag is declared:
# the daemon, its extensions, and the clients.
COMMAND_SOURCES = [
    "apps/albedo/src",
    "extensions",
    "packages",
    "cli/internal",
    "web/src",
]
FLAG_SOURCES = ["cli/internal/cli", "cli/internal/attach/meshcmd", "cli/cmd"]
# Written as examples, not as commands that exist.
PLACEHOLDERS = {"/skill", "/skill-name"}
REPO_DIRS = (
    "apps/",
    "cli/",
    "extensions/",
    "native/",
    "packages/",
    "python/",
    "release/",
    "scripts/",
    "site/",
    "test/",
    "web/",
)
COMPONENT_DOC_DIRS = (
    "apps",
    "cli",
    "e2e",
    "native",
    "nix",
    "packages",
    "perf",
    "python",
    "release",
    "site",
    "test",
    "tools",
    "web",
)
EXCLUDED_DIR_PARTS = {
    "build",
    "node_modules",
    "target",
    "third_party",
    ".git",
    ".jj",
    ".venv",
}


def slug(heading: str) -> str:
    """The id site/src/docs/render.mjs gives a heading."""
    text = re.sub(r"<[^>]+>", "", heading.lower().strip())
    text = re.sub(r"[^\w\s-]", "", text, flags=re.UNICODE)
    return re.sub(r"\s", "-", text)


def anchors(page: Path) -> set[str]:
    seen: dict[str, int] = {}
    body = prose(page)
    found = set(re.findall(r'<a id="([^"]+)"></a>', body))
    for line in body.splitlines():
        match = re.match(r"#{2,6}\s+(.*)", line)
        if not match:
            continue
        # Links and code in a heading contribute their text only.
        text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", match.group(1)).replace("`", "")
        base = slug(text)
        count = seen.get(base, 0)
        seen[base] = count + 1
        found.add(f"{base}-{count}" if count else base)
    return found


def prose(page: Path) -> str:
    """The page without fenced code, so shell comments aren't headings or links."""
    return re.sub(
        r"^```.*?^```", "", page.read_text(encoding="utf-8"), flags=re.S | re.M
    )


def guide_pages() -> list[Path]:
    text = (ROOT / "site/src/docs/nav.mjs").read_text(encoding="utf-8")
    listed = [
        match.group(1)
        for match in re.finditer(
            r"\{\s*file:\s*'([^']+)'[^}]*group:\s*'guide'[^}]*\}",
            text,
            flags=re.S,
        )
    ]
    return [ROOT / name for name in listed if name != "docs/readme.md"]


def markdown_files() -> list[Path]:
    found: list[Path] = []
    for root_file in ("README.md", "AGENTS.md"):
        candidate = ROOT / root_file
        if candidate.exists():
            found.append(candidate)
    for directory in (
        "docs",
        "extensions",
        "robot-docs",
        ".agents/skills",
        "apps/albedo/priv/skills",
        "apps/albedo/priv/instructions",
        *COMPONENT_DOC_DIRS,
    ):
        base = ROOT / directory
        if not base.exists():
            continue
        for path in base.rglob("*.md"):
            if EXCLUDED_DIR_PARTS & set(path.relative_to(ROOT).parts):
                continue
            if directory in COMPONENT_DOC_DIRS and path.name not in (
                "README.md",
                "UPSTREAM.md",
            ):
                continue
            found.append(path)
    return sorted(set(found))


def corpus(roots: list[str], suffixes: tuple[str, ...]) -> str:
    parts = []
    for root in roots:
        for path in (ROOT / root).rglob("*"):
            if (
                path.suffix in suffixes
                and "node_modules" not in path.parts
                and "build" not in path.parts
            ):
                parts.append(path.read_text(errors="replace"))
    return "\n".join(parts)


def default_extensions() -> set[str]:
    """The names in the registry's default list (the last string list in its file)."""
    lists = re.findall(r"\[\s*((?:\"[a-z0-9-]+\",?\s*)+)\]", REGISTRY.read_text())
    return set(re.findall(r'"([a-z0-9-]+)"', lists[-1]))


def _check_page_links(
    page: Path, generated_api_ref: Path, problems: list[str]
) -> set[Path]:
    label = str(page.relative_to(ROOT))
    bundled_skills = (ROOT / "apps/albedo/priv/skills").resolve()
    in_bundled_skills = page.resolve().is_relative_to(bundled_skills)
    links = set()
    for target, anchor in re.findall(r"\]\(([^)#\s]*)(?:#([^)\s]*))?\)", prose(page)):
        if re.match(r"[a-z]+:", target):
            continue
        file = (page.parent / target).resolve() if target else page.resolve()
        links.add(file)
        if in_bundled_skills and not file.is_relative_to(bundled_skills):
            problems.append(
                f"{label}: link to {target} escapes apps/albedo/priv/skills/"
            )
            continue
        if file == generated_api_ref:
            continue
        if not file.exists():
            problems.append(f"{label}: link to {target}, which does not exist")
        elif anchor and file.suffix == ".md" and anchor not in anchors(file):
            problems.append(
                f"{label}: link to {target or page.name}#{anchor}, "
                "which has no such heading"
            )
    return links


def _check_wiki_page(page: Path, indexed: set[Path], problems: list[str]) -> None:
    label = str(page.relative_to(ROOT))
    if page != WIKI_INDEX and page not in indexed:
        problems.append(f"{label}: missing from {WIKI_INDEX.relative_to(ROOT)}")
    levels = [len(h) for h in re.findall(r"^(#{1,6})[ \t]+", prose(page), re.M)]
    if levels.count(1) != 1:
        problems.append(f"{label}: expected one top-level heading")
    previous = 0
    for level in levels:
        if level > previous + 1:
            problems.append(f"{label}: heading jumps from level {previous} to {level}")
        previous = level


def check_links(problems: list[str]) -> None:
    generated_api_ref = (DOCS / "api-reference.html").resolve()
    indexed = _check_page_links(WIKI_INDEX, generated_api_ref, problems)
    for page in markdown_files():
        if page != WIKI_INDEX:
            _check_page_links(page, generated_api_ref, problems)
        if page.is_relative_to(WIKI):
            _check_wiki_page(page, indexed, problems)


def _check_guide_commands(
    label: str, text: str, commands: str, problems: list[str]
) -> None:
    for command in sorted(
        set(re.findall(r"`(/[a-z][a-z-]*)(?=[`\s])", text)) - PLACEHOLDERS
    ):
        if f'"{command}"' not in commands and f'"{command[1:]}"' not in commands:
            problems.append(
                f"{label}: {command} is not a command the daemon or a client declares"
            )


def _check_guide_flags(label: str, text: str, flags: str, problems: list[str]) -> None:
    # Inline command examples and shell command lines can share a paragraph
    # with options for other programs or CSS custom properties.
    invocations = re.findall(
        r"(?:^|`|&&|\|\||[;|])[ \t]*(?:bin/)?albedo[ \t]+([^`\n#;&|]*)",
        text,
        re.MULTILINE,
    )
    for arguments in invocations:
        for flag in set(re.findall(r"--[a-z][a-z0-9-]*", arguments)):
            if flag != "--help" and f'"{flag[2:]}"' not in flags:
                problems.append(f"{label}: {flag} is not a flag the CLI defines")


def _check_sentence_extension_defaults(
    label: str, sentence: str, defaults: set[str], problems: list[str]
) -> None:
    if re.search(r"off by default|[Ee]nable `[a-z-]+` in `/extensions`", sentence):
        named = set(
            re.findall(
                r"[Ee]nable `([a-z-]+)` in `/extensions`"
                r"|`([a-z-]+)` extension is off",
                sentence,
            )
        )
        for name in {n for pair in named for n in pair if n} & defaults:
            problems.append(f"{label}: says to enable {name}, which is on by default")
    for stated in re.findall(
        r"((?:`[a-z0-9-]+`(?:,? and |, )?)+)(?: extensions?)? "
        r"\(?(?:is |are )?enabled by default",
        sentence,
    ):
        for name in set(re.findall(r"`([a-z0-9-]+)`", stated)) - defaults:
            problems.append(
                f"{label}: says {name} is enabled by default, and it is not"
            )


def _check_guide_repo_paths(
    label: str, text: str, repo_dirs: str, problems: list[str]
) -> None:
    paths = set(re.findall(rf"`((?:{repo_dirs})[\w./-]+)`", text)) | set(
        re.findall(
            rf"^((?:{repo_dirs})[\w./-]+)",
            text,
            flags=re.M,
        )
    )
    for path in paths:
        if not (ROOT / path).exists():
            problems.append(f"{label}: names {path}, which does not exist")


def contributor_and_skill_pages() -> list[Path]:
    pages: list[Path] = []
    agents = ROOT / "AGENTS.md"
    if agents.exists():
        pages.append(agents)
    wiki = ROOT / "robot-docs"
    if wiki.exists():
        pages.extend(wiki.glob("*.md"))
    for path in markdown_files():
        if path.name == "SKILL.md":
            pages.append(path)
    return sorted(set(pages))


def check_contributor_and_skill_flags(
    problems: list[str], flags: str | None = None
) -> None:
    flag_corpus = corpus(FLAG_SOURCES, (".go",)) if flags is None else flags
    for page in contributor_and_skill_pages():
        label = str(page.relative_to(ROOT))
        _check_guide_flags(
            label, page.read_text(encoding="utf-8"), flag_corpus, problems
        )


def check_guides(problems: list[str]) -> None:
    commands = corpus(COMMAND_SOURCES, (".gleam", ".go", ".ts", ".svelte"))
    flags = corpus(FLAG_SOURCES, (".go",))
    defaults = default_extensions()
    repo_dirs = "|".join(re.escape(d) for d in REPO_DIRS)
    for page in guide_pages():
        label = str(page.relative_to(ROOT))
        text = page.read_text()
        _check_guide_commands(label, text, commands, problems)
        _check_guide_flags(label, text, flags, problems)
        for sentence in re.split(r"(?<=[.:])\s+", re.sub(r"\s+", " ", prose(page))):
            _check_sentence_extension_defaults(label, sentence, defaults, problems)
        _check_guide_repo_paths(label, text, repo_dirs, problems)


def main() -> int:
    problems: list[str] = []
    check_links(problems)
    check_guides(problems)
    check_contributor_and_skill_flags(problems)
    for problem in problems:
        print(problem)
    print(f"docs drift: {len(problems)} problem(s)" if problems else "docs drift: none")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
