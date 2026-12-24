"""The files plugin's reads, edits, searches and listings in a real kernel.

The defects: a read that splits or miscounts lines across chunk boundaries
and separators, budgets and limits applied in the wrong order, an edit that
picks an ambiguous match or applies part of a list, a write that saves a
read listing, a search that hides what it skipped, raises on a clipped
result, or reads a ripgrep colour config. The plugin runs in a kernel
process with its jobs, which is all of it a daemon would add.
"""

import os
import tempfile
from pathlib import Path
from types import TracebackType
from typing import Self

from albedo_plugins import files as files_plugin
from job_owner_support import Owner

SCORING_HOST = """
import albedo_plugins.files as plugin
async def host(method, args):
    return [1.0 if "deadline = 0" in line else 0.0 for line in args["lines"]]
plugin._STATE.host = host
"""


class Workspace:
    """A kernel with the files plugin, in a fresh workspace."""

    def __init__(self, env: dict[str, str] | None = None) -> None:
        self.cells = 0
        self.owner = Owner(["files", "run"], env)

    def __enter__(self) -> Self:
        try:
            self.owner.wait_for(lambda f: f.get("type") == "ready")
        except BaseException:
            self.owner.close()
            raise
        self.workspace = Path(self.owner.workspace)
        return self

    def __exit__(
        self,
        _type: type[BaseException] | None,
        _error: BaseException | None,
        _traceback: TracebackType | None,
    ) -> None:
        self.owner.close()

    def execute(self, code: str) -> str:
        """What the cell printed; it must succeed."""
        self.cells += 1
        id = f"c{self.cells}"
        self.owner.send({"type": "execute", "id": id, "code": code})
        done = self.owner.wait_for(
            lambda f: f.get("type") == "done" and f.get("id") == id, timeout=60
        )
        assert done["status"] == "ok", done
        return done["output"]


def test_a_clipped_search_returns_truncated_rows() -> None:
    """A search whose output exceeds one preview page returns the rows
    it kept and says it was truncated, instead of raising."""
    with Workspace() as fx:
        (fx.workspace / "note.txt").write_text(
            "pinned short\n" + "pinned " + "x" * 100_000
        )
        output = fx.execute(
            "rows = await files.find('pinned', 'note.txt')\n"
            "print([row.line for row in rows], rows.truncated)"
        )
        assert output.strip() == "[1] True"


def test_an_edit_miss_says_when_only_whitespace_differs() -> None:
    with Workspace() as fx:
        (fx.workspace / "note.txt").write_text("if ok:\n    run()\n")
        output = fx.execute(
            "for old in ('if ok:\\n\\trun()', 'absent'):\n"
            "    try:\n        files.edit('note.txt', old, 'x')\n"
            "    except ValueError as error:\n        print(str(error).splitlines()[0])"
        )
        lines = output.splitlines()
        assert "whitespace differs" in lines[0]
        assert "whitespace differs" not in lines[1]


def test_find_searches_workspace_and_returns_context() -> None:
    with Workspace() as fx:
        (fx.workspace / "note.txt").write_text("before\nneedle\nafter\n")
        output = fx.execute(
            "rows = await files.find('needle', '.', context=1)\n"
            "print(rows)\nprint(files.read('note.txt', start_line=2, end_line=2))"
        )
        assert "note.txt" in output
        assert "needle" in output
        assert "before" in output
        assert "after" in output


def test_an_empty_find_says_what_was_searched_and_skipped() -> None:
    with Workspace() as fx:
        (fx.workspace / ".ignore").write_text("ignored.txt\n")
        (fx.workspace / "ignored.txt").write_text("needle\n")
        (fx.workspace / ".dot.txt").write_text("needle\n")
        (fx.workspace / "plain.txt").write_text("nothing\n")
        output = fx.execute(
            "print(await files.find('needle', '.'))\n"
            "print(await files.find('needle', '.', hidden=True, ignored=True))"
        )
        assert "no matches for 'needle'" in output
        assert "1 files searched" in output
        assert "skipped hidden files, .gitignore/.ignore rules" in output
        assert "ignored.txt" in output
        assert "rerun with hidden=True and/or ignored=True" in output
        assert output.count("no matches") == 1, output


def test_find_in_a_missing_root_raises_instead_of_returning_nothing() -> None:
    with Workspace() as fx:
        fx.execute(
            "try:\n    await files.find('needle', 'nowhere')\n"
            "except FileNotFoundError:\n    pass\n"
            "else:\n    raise AssertionError('missing search root accepted')"
        )


def test_cat_round_trips_text_and_write_refuses_a_read_listing() -> None:
    with Workspace() as fx:
        (fx.workspace / "note.txt").write_bytes(b"a\r\n\nb\n")
        (fx.workspace / "latin.txt").write_bytes(b"caf\xe9\n")
        output = fx.execute(
            "text = await files.cat('note.txt')\n"
            "assert text == 'a\\r\\n\\nb\\n', repr(text)\n"
            "files.write('note.txt', text.replace('b', 'c'))\n"
            "listing = files.read('note.txt')\n"
            "for content in (listing, listing.replace('c', 'd') + '\\nextra'):\n"
            "    try:\n        files.write('note.txt', content)\n"
            "    except ValueError as error:\n        print('refused:', error)\n"
            "files.write('table.md', '1 | a\\n2 | b\\n')\n"
            "try:\n    files.cat('latin.txt')\n"
            "except ValueError as error:\n    print('cat:', error)"
        )
        assert output.count("refused: content is a files.read listing") == 2
        assert "numbered lines 1-3" in output
        assert "cat: latin.txt is not UTF-8" in output
        assert (fx.workspace / "note.txt").read_bytes() == b"a\r\n\nc\n"
        assert (fx.workspace / "table.md").read_text() == "1 | a\n2 | b\n"


def test_reads_edits_and_searches_refuse_the_secret_store(tmp_path: Path) -> None:
    """creds.json, named directly or through a symlink, is refused by reads,
    edits and searches, and a search over the home skips it."""
    home = tmp_path / "albedo-home"
    home.mkdir()
    secret = "fixture-refresh-secret"
    (home / "creds.json").write_text(f'{{"refresh": "{secret}"}}')
    with Workspace({"ALBEDO_HOME": str(home)}) as fx:
        output = fx.execute(
            "import os\n"
            "home = os.environ['ALBEDO_HOME']\n"
            "os.symlink(f'{home}/creds.json', 'creds-link.json')\n"
            "for target in (f'{home}/creds.json', 'creds-link.json'):\n"
            "    try:\n        print(files.read(target))\n"
            "    except PermissionError:\n        print('refused read')\n"
            "    try:\n        files.edit(target, 'refresh: x', '')\n"
            "    except (PermissionError, ValueError) as error:\n"
            "        print('refused edit', error)\n"
            "try:\n    print(await files.find('refresh', f'{home}/creds.json'))\n"
            "except PermissionError:\n    print('refused find')\n"
            "print('home search', await files.find('fixture-refresh', home,"
            " hidden=True))"
        )
        assert secret not in output
        assert output.count("refused read") == 2, output
        assert "refused find" in output
        assert "home search []" in output


def test_a_file_result_is_awaitable_and_offers_content_and_text() -> None:
    with Workspace() as fx:
        (fx.workspace / "note.txt").write_text("hello\n")
        output = fx.execute(
            "text = await files.read('note.txt')\n"
            "print('awaited:', text.strip())\n"
            "print('content:', (await files.read('note.txt')).content.strip())\n"
            "print('text:', files.read('note.txt').text.strip())"
        )
        assert "awaited: 1 | hello" in output
        assert "content: 1 | hello" in output
        assert "text: 1 | hello" in output


def test_paths_searches_a_list_of_directories_with_a_list_of_globs() -> None:
    with Workspace() as fx:
        for directory, name in [("a", "one.md"), ("b", "two.txt"), ("c", "three.md")]:
            (fx.workspace / directory).mkdir()
            (fx.workspace / directory / name).write_text("x")
        output = fx.execute(
            "rows = await files.paths(None, ['a', 'b'], glob=['*.md', '*.txt'])\n"
            "print(sorted(str(row) for row in rows))"
        )
        assert "one.md" in output
        assert "two.txt" in output
        assert "three.md" not in output


def test_paths_globs_with_color_enabled_in_ripgrep_config(tmp_path: Path) -> None:
    config = tmp_path / "ripgrep.conf"
    config.write_text("--pretty\n")
    with Workspace({"RIPGREP_CONFIG_PATH": str(config)}) as fx:
        (fx.workspace / "src" / "deep").mkdir(parents=True)
        (fx.workspace / "src" / "deep" / "stream_test.go").write_text("x")
        output = fx.execute(
            "print([str(row) for row in await files.paths('src/*/*_test.go')])\n"
            "print([str(row) for row in await files.paths('./src/*/*_test.go')])"
        )
        assert output.count("['src/deep/stream_test.go']") == 2, output


def test_file_reads_enforce_budgets_and_character_limit_precedence() -> None:
    with Workspace() as fx:
        (fx.workspace / "budget.txt").write_text("a\nbb\nc\nd\n")
        (fx.workspace / "numbered.txt").write_text("\n" * 999_999 + "x\nz")
        output = fx.execute(
            "first = '     1 | a'\n"
            "second = '     2 | bb'\n"
            "both = first + '\\n' + second\n"
            "assert files.read('budget.txt', end_line=2, max_chars=23) == both\n"
            "assert files.read('budget.txt', end_line=1, max_chars=11) == first\n"
            "rejected = files.read('budget.txt', max_chars=10)\n"
            "assert ' | ' not in rejected\n"
            "assert all(\n"
            "    detail in rejected\n"
            "    for detail in (\n"
            "        'line 1', '10 characters', 'max_chars=10',\n"
            "        'start_line=1', 'end_line=1', 'max_chars=11',\n"
            "    )\n"
            ")\n"
            "for budget, shown, unshown, resume in (\n"
            "    (22, [first], 'lines 2-4', 2),\n"
            "    (23, [first, second], 'lines 3-4', 3),\n"
            "):\n"
            "    result = files.read('budget.txt', max_chars=budget).splitlines()\n"
            "    assert result[:-1] == shown\n"
            "    assert all(\n"
            "        detail in result[-1]\n"
            "        for detail in (\n"
            "            f'max_chars={budget}', unshown, f'start_line={resume}'\n"
            "        )\n"
            "    )\n"
            "result = files.read('budget.txt', limit=2, max_chars=23).splitlines()\n"
            "assert result[:-1] == [first, second]\n"
            "assert all(\n"
            "    detail in result[-1]\n"
            "    for detail in ('limit=2', '2 more through line 4', 'start_line=3')\n"
            ")\n"
            "result = files.read('budget.txt', limit=3, max_chars=23).splitlines()\n"
            "assert result[:-1] == [first, second]\n"
            "assert all(\n"
            "    detail in result[-1]\n"
            "    for detail in ('max_chars=23', 'lines 3-3', 'start_line=3')\n"
            ")\n"
            "assert 'limit=' not in result[-1]\n"
            "assert (\n"
            "    files.read(\n"
            "        'numbered.txt',\n"
            "        start_line=1000000,\n"
            "        end_line=1000000,\n"
            "        max_chars=12,\n"
            "    ) == '1000000 | x'\n"
            ")\n"
            "rejected = files.read(\n"
            "    'numbered.txt', start_line=1000000, end_line=1000000, max_chars=11\n"
            ")\n"
            "assert ' | ' not in rejected\n"
            "assert all(\n"
            "    detail in rejected\n"
            "    for detail in (\n"
            "        'line 1000000', '11 characters', 'max_chars=11',\n"
            "        'start_line=1000000', 'end_line=1000000', 'max_chars=12',\n"
            "    )\n"
            ")\n"
            "print('budgets and numbering checked')"
        )
        assert output.strip() == "budgets and numbering checked"


def test_file_reads_count_requested_windows_and_eof_exactly() -> None:
    with Workspace() as fx:
        (fx.workspace / "window.txt").write_text("a\nb\nc\nd")
        pattern = "a\r\nb\rc\nd\ve\ff\x1cg\x1dh\x1ei\x85j\u2028k\u2029last\n".encode()
        (fx.workspace / "bulk.txt").write_bytes(
            b"head\r\n" + pattern * 10_000 + b"tail\xe2\x82"
        )
        output = fx.execute(
            "assert (\n"
            "    files.read('window.txt', start_line=2, end_line=3)\n"
            "    == '     2 | b\\n     3 | c'\n"
            ")\n"
            "assert (\n"
            "    files.read('window.txt', start_line=3, end_line=99)\n"
            "    == '     3 | c\\n     4 | d'\n"
            ")\n"
            "for options, row, remaining, last, resume in (\n"
            "    ({'start_line': 2}, '     2 | b', 2, 4, 3),\n"
            "    ({'start_line': 2, 'end_line': 3}, '     2 | b', 1, 3, 3),\n"
            "    ({'start_line': 3, 'end_line': 99}, '     3 | c', 1, 4, 4),\n"
            "):\n"
            "    result = files.read('window.txt', limit=1, **options).splitlines()\n"
            "    assert result[:-1] == [row]\n"
            "    assert all(\n"
            "        detail in result[-1]\n"
            "        for detail in (\n"
            "            'limit=1',\n"
            "            f'{remaining} more through line {last}',\n"
            "            f'start_line={resume}',\n"
            "        )\n"
            "    )\n"
            "assert files.read('window.txt', start_line=4, limit=1) == '     4 | d'\n"
            "empty = files.read('window.txt', start_line=5, end_line=99)\n"
            "assert all(\n"
            "    detail in empty for detail in ('window.txt', '4 lines', 'line 5')\n"
            ")\n"
            "assert ' | ' not in empty\n"
            "result = files.read('bulk.txt', start_line=2, limit=1).splitlines()\n"
            "assert result[:-1] == ['     2 | a']\n"
            "assert all(\n"
            "    detail in result[-1]\n"
            "    for detail in (\n"
            "        'limit=1', '120000 more through line 120002', 'start_line=3'\n"
            "    )\n"
            ")\n"
            "result = files.read(\n"
            "    'bulk.txt', start_line=2, end_line=100000, limit=1\n"
            ").splitlines()\n"
            "assert result[:-1] == ['     2 | a']\n"
            "assert all(\n"
            "    detail in result[-1]\n"
            "    for detail in (\n"
            "        'limit=1', '99998 more through line 100000', 'start_line=3'\n"
            "    )\n"
            ")\n"
            "result = files.read('bulk.txt', start_line=120001, limit=1).splitlines()\n"
            "assert result[:-1] == ['120001 | last']\n"
            "assert all(\n"
            "    detail in result[-1]\n"
            "    for detail in (\n"
            "        'limit=1', '1 more through line 120002', 'start_line=120002'\n"
            "    )\n"
            ")\n"
            "assert (\n"
            "    files.read('bulk.txt', start_line=120001, end_line=120001)\n"
            "    == '120001 | last'\n"
            ")\n"
            "assert (\n"
            "    files.read('bulk.txt', start_line=120002) == '120002 | tail\\ufffd'\n"
            ")\n"
            "print('window counts checked')"
        )
        assert output.strip() == "window counts checked"


def test_file_reads_count_giant_lines_without_shortening_them() -> None:
    with Workspace() as fx:
        (fx.workspace / "giant.txt").write_text("head\n" + "x" * 1_048_576 + "\ntail\n")
        (fx.workspace / "unicode.txt").write_text("é" * 110_000)
        output = fx.execute(
            "assert files.read('giant.txt', start_line=3) == '     3 | tail'\n"
            "assert files.read('giant.txt', end_line=1) == '     1 | head'\n"
            "rejected = files.read('giant.txt', start_line=2, end_line=2)\n"
            "assert ' | ' not in rejected\n"
            "assert all(\n"
            "    detail in rejected\n"
            "    for detail in (\n"
            "        'line 2', '1048585 characters', 'max_chars=16000', '200000'\n"
            "    )\n"
            ")\n"
            "assert 'max_chars=1048586' not in rejected\n"
            "result = files.read('giant.txt', max_chars=32).splitlines()\n"
            "assert result[:-1] == ['     1 | head']\n"
            "assert all(\n"
            "    detail in result[-1]\n"
            "    for detail in ('max_chars=32', 'lines 2-3', 'start_line=2')\n"
            ")\n"
            "result = files.read('giant.txt', limit=1).splitlines()\n"
            "assert result[:-1] == ['     1 | head']\n"
            "assert all(\n"
            "    detail in result[-1]\n"
            "    for detail in ('limit=1', '2 more through line 3', 'start_line=2')\n"
            ")\n"
            "for budget in (16000, 110009):\n"
            "    rejected = files.read('unicode.txt', max_chars=budget)\n"
            "    assert ' | ' not in rejected\n"
            "    assert all(\n"
            "        detail in rejected\n"
            "        for detail in (\n"
            "            'line 1', '110009 characters', f'max_chars={budget}',\n"
            "            'start_line=1', 'end_line=1', 'max_chars=110010',\n"
            "        )\n"
            "    )\n"
            "assert (\n"
            "    files.read('unicode.txt', max_chars=110010)\n"
            "    == '     1 | ' + 'é' * 110000\n"
            ")\n"
            "print('giant lines counted and returned intact')"
        )
        assert output.strip() == "giant lines counted and returned intact"


def test_globbed_matches_ripgrep_relative_and_slashless_patterns() -> None:
    assert files_plugin._globbed(Path("src/main.py"), ["src/**/*.py"])
    assert files_plugin._globbed(Path("src/a/b.py"), ["src/**/*.py"])
    assert files_plugin._globbed(Path("src/main.py"), ["src/*.py"])
    assert not files_plugin._globbed(Path("src/a/b.py"), ["src/*.py"])
    assert files_plugin._globbed(Path("src/a/b.py"), ["*.py"])
    assert files_plugin._globbed(Path("a.py"), ["*.py"])
    assert files_plugin._globbed(Path("src/main.py"), ["./src/*.py"])
    assert not files_plugin._globbed(Path("src/a/b.py"), ["./src/*.py"])
    assert files_plugin._globbed(Path("src/main.py"), ["/src/*.py"])
    assert not files_plugin._globbed(Path("other/src/main.py"), ["/src/*.py"])
    assert files_plugin._globbed(Path("main.py"), ["/*.py"])
    assert not files_plugin._globbed(Path("src/main.py"), ["/*.py"])


def test_fallback_search_globs_relative_and_absolute_targets() -> None:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        (root / "src" / "a").mkdir(parents=True)
        main_py = root / "src" / "main.py"
        nested_py = root / "src" / "a" / "b.py"
        main_py.write_text("needle\n")
        nested_py.write_text("needle\n")
        previous = Path.cwd()
        os.chdir(root)
        try:
            for target, prefix in ((Path(), "src"), (root, f"{root}/src")):
                assert sorted(
                    files_plugin._fallback_paths(
                        None, [target], ["src/*.py"], 100, hidden=False
                    ),
                    key=str,
                ) == [f"{prefix}/main.py"]
                assert sorted(
                    files_plugin._fallback_paths(
                        None, [target], ["src/**/*.py"], 100, hidden=False
                    ),
                    key=str,
                ) == sorted([f"{prefix}/main.py", f"{prefix}/a/b.py"])
                query = files_plugin._Query(
                    "needle",
                    glob="src/*.py",
                    context=0,
                    max_results=50,
                    literal=True,
                    case_sensitive=True,
                    hidden=False,
                    ignored=False,
                )
                rows, _ = files_plugin._fallback_scan(query, [target])
                paths: list[str] = []
                for row in rows:
                    assert isinstance(row, files_plugin.Match)
                    paths.append(row.path)
                assert paths == [f"{prefix}/main.py"]
            assert list(
                files_plugin._fallback_paths(
                    None, [root], [f"{root}/src/*.py"], 100, hidden=False
                )
            ) == [f"{root}/src/main.py"]
        finally:
            os.chdir(previous)


def test_files_answer_with_numbered_lines() -> None:
    with Workspace() as fx:
        filler = "".join(f"value_{n} = {n}\n" for n in range(200))
        (fx.workspace / "lease.py").write_text(
            filler + "def expire_lease(lease):\n    lease.deadline = 0\n" + filler
        )
        (fx.workspace / "unrelated.py").write_text(filler)
        output = fx.execute(
            SCORING_HOST + "print(await files.ask('where do leases expire?', '.'))"
        )
    assert "lease.py\n" in output
    assert "\n202:     lease.deadline = 0\n" in output
    assert "unrelated.py" not in output
