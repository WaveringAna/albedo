"""Cell compilation, AST safety guards, definition capture, and namespace types."""

import ast
import builtins
import collections
import importlib
import linecache
import os
import pathlib
import re
import sys
import traceback
import warnings
from collections.abc import Iterable, Iterator, Mapping, MutableMapping
from types import CodeType, ModuleType
from typing import NoReturn, override

import albedo_layout
import albedo_memory
import albedo_shell
import albedo_state


def _cannot_assign_tool(name: str) -> str:
    return f"cannot assign to kernel tool {name!r}; choose another variable name"


def _cannot_delete_tool(name: str) -> str:
    return f"cannot delete kernel tool {name!r}"


class Namespace(albedo_state.LazyNamespace):
    """The cell global namespace; tool bindings stay locked once plugins load."""

    def __init__(
        self,
        initial: dict[str, object],
        *,
        injected: set[str] | None = None,
    ) -> None:
        super().__init__(initial)
        self._protected: set[str] = set()
        self._injected: set[str] = injected if injected is not None else set()

    def inject(self, tools: dict[str, object]) -> None:
        self.update(tools)
        self._injected.update(tools)
        self.protect(tools)
        bindings = sys.modules["albedo"]
        assert isinstance(bindings, Bindings)
        bindings.bindings.update(tools)
        builtins = self["__builtins__"]
        assert isinstance(builtins, dict)
        builtins.update(tools)

    def protect(self, names: Iterable[str]) -> None:
        self._protected.update(names)

    def is_protected(self, name: str) -> bool:
        return name in self._protected

    def protected_names(self) -> frozenset[str]:
        return frozenset(self._protected)

    @override
    def __setitem__(self, key: str, value: object) -> None:
        if key in self._protected and value is not dict.get(self, key):
            raise albedo_shell.Refused(_cannot_assign_tool(key))
        if not self.pending and not self.failures:
            dict.__setitem__(self, key, value)
        else:
            super().__setitem__(key, value)

    @override
    def __delitem__(self, key: str) -> None:
        if key in self._protected:
            raise albedo_shell.Refused(_cannot_delete_tool(key))
        super().__delitem__(key)

    @override
    def pop(self, key: object, *default: object) -> object:
        if not isinstance(key, str):
            if len(default) > 1:
                raise TypeError(
                    f"pop expected at most 2 arguments, got {1 + len(default)}"
                )
            if default:
                return default[0]
            raise KeyError(key)
        if key in self._protected:
            raise albedo_shell.Refused(_cannot_delete_tool(key))
        if key in self.pending:
            self[key]
        return super().pop(key, *default)

    @override
    def popitem(self) -> tuple[str, object]:
        for key in reversed(list(self)):
            if key not in self._protected:
                value = self[key]
                del self[key]
                return key, value
        raise KeyError("popitem(): dictionary is empty")

    @override
    def setdefault(self, key: str, default: object = None) -> object:
        if key in self:
            return self[key]
        self[key] = default
        return default

    @override
    def update(self, *other: object, **kwargs: object) -> None:  # type: ignore[override]
        for key, value in dict(*other, **kwargs).items():
            self[key] = value

    @override
    def __ior__(self, other: object) -> Namespace:  # type: ignore[override]
        self.update(other)
        return self

    @override
    def clear(self) -> None:
        for key in list(self):
            if key not in self._protected and key not in self._injected:
                del self[key]


_PRELOADED_NAMES = (
    "asyncio",
    "base64",
    "collections",
    "datetime",
    "functools",
    "hashlib",
    "itertools",
    "json",
    "math",
    "os",
    "re",
    "shutil",
    "sys",
    "textwrap",
    "time",
)


def build_preloaded(lazy_modules: Mapping[str, object]) -> dict[str, object]:
    return {
        name: lazy_modules[name]
        if name in lazy_modules
        else importlib.import_module(name)
        for name in _PRELOADED_NAMES
    }


def session_builtins(
    preloaded: Mapping[str, object], bindings: dict[str, object]
) -> dict[str, object]:
    """Python's builtins plus the common standard-library modules and the
    injected bindings. Standard-library modules may be shadowed and `del`
    reveals them again; injected tool bindings are locked in cell globals."""
    return vars(builtins) | dict(preloaded) | {"Path": pathlib.Path} | bindings


class Bindings(ModuleType):
    """`import albedo` and `from albedo import files` answer the injected
    bindings, for code written as if they were a library."""

    def __init__(self, bindings: dict[str, object]) -> None:
        super().__init__("albedo", "The tool bindings every cell already has.")
        self.bindings = bindings

    @override
    def __getattr__(self, name: str) -> object:
        try:
            return self.bindings[name]
        except KeyError:
            raise AttributeError(f"albedo has no binding {name!r}") from None

    @override
    def __dir__(self) -> list[str]:
        return sorted(self.bindings)


_KERNEL_DIR = pathlib.Path(os.path.realpath(__file__)).parent
KERNEL_DIRS = {str(albedo_layout.ROOT) + os.sep, str(_KERNEL_DIR) + os.sep}
# Kernel frames a cell's code passes through without either raising there.
PASSAGES = {
    os.path.realpath(_KERNEL_DIR / "albedo_cells.py"),
    os.path.realpath(__file__),
    os.path.realpath(_KERNEL_DIR / "albedo_cell_tools.py"),
    os.path.realpath(albedo_memory.__file__),
}
CELL_FILE = re.compile(r"<albedo:[^>\"]*>")


def cell_traceback(error: BaseException) -> str:
    """`error`'s traceback for the cell's author: its own and library frames,
    plus the kernel frame that raised it, with the cell's file named `<cell>`."""
    report = traceback.TracebackException.from_exception(error)
    pending: list[traceback.TracebackException | None] = [report]
    seen: list[traceback.TracebackException] = []
    while pending:
        part = pending.pop()
        if part is None or any(part is done for done in seen):
            continue
        seen.append(part)
        frames = list(part.stack)
        kept = [
            frame
            for frame in frames
            if not any(frame.filename.startswith(root) for root in KERNEL_DIRS)
        ]
        if (
            frames
            and frames[-1] not in kept
            and os.path.realpath(frames[-1].filename) not in PASSAGES
        ):
            kept.append(frames[-1])
        part.stack = traceback.StackSummary.from_list(kept)
        pending += [part.__cause__, part.__context__, *(part.exceptions or [])]
    return CELL_FILE.sub("<cell>", "".join(report.format()))


_COUNTER_SUFFIX = re.compile(r"\b([A-Za-z_]+)[0-9A-F]\b")
_CORRUPTED_PREFIX = re.compile(
    r"^(?:n+|u32|u33|u4e|u00004e|(?:gpui)+)(?:[ ]{2,}\S|\}\s*$)"
)


def degenerate_reason(source: str) -> str | None:
    """Why an unstarted cell's source looks like token-stream corruption, or None."""
    if "\x00" in source:
        return "null bytes in cell source"
    lines = [
        _COUNTER_SUFFIX.sub(r"\1", line.strip())
        for line in source.splitlines()
        if len(line.strip()) > 20 and not line.strip().startswith("#")
    ]
    run = 1
    for prev, cur in zip(lines, lines[1:], strict=False):
        run = run + 1 if prev == cur else 1
        if run >= 4:
            return "repeated-line generation loop"
    for idx in range(len(lines) - 5):
        if (
            lines[idx] == lines[idx + 2] == lines[idx + 4]
            and lines[idx + 1] == lines[idx + 3] == lines[idx + 5]
        ):
            return "repeated-line generation loop"
    stray = sum(
        1 for line in source.splitlines() if _CORRUPTED_PREFIX.match(line) is not None
    )
    if stray >= 2:
        return "corrupted newline prefixes in multiline string"
    return None


class _Guard:
    """Refuses a cell's source before it runs, as a SyntaxError at `node`."""

    def __init__(self, source: str, filename: str) -> None:
        self._source = source
        self._filename = filename

    def _refuse(self, node: ast.AST, message: str) -> NoReturn:
        lineno = getattr(node, "lineno", 1)
        col = getattr(node, "col_offset", 0) + 1
        end_lineno = getattr(node, "end_lineno", lineno)
        end_col_offset = getattr(node, "end_col_offset", None)
        end_col = col if end_col_offset is None else end_col_offset + 1
        lines = self._source.splitlines(keepends=True)
        line = lines[lineno - 1] if 1 <= lineno <= len(lines) else ""
        location = (self._filename, lineno, col, line, end_lineno, end_col)
        raise SyntaxError(message, location)


def _is_builtin_or_io_open(func: ast.expr) -> bool:
    if isinstance(func, ast.Name):
        return func.id == "open"
    return (
        isinstance(func, ast.Attribute)
        and func.attr == "open"
        and isinstance(func.value, ast.Name)
        and func.value.id == "io"
    )


def _open_call(call: ast.Call) -> tuple[ast.AST | None, ast.AST | None]:
    target: ast.AST | None = None
    mode: ast.AST | None = None
    if call.args and _is_builtin_or_io_open(call.func):
        target = call.args[0]
        mode = call.args[1] if len(call.args) >= 2 else None
    elif isinstance(call.func, ast.Attribute) and call.func.attr == "open":
        target = call.func.value
        mode = call.args[0] if call.args else None
    for kw in call.keywords:
        if kw.arg == "mode":
            mode = kw.value
    return target, mode


def _open_write_target(node: ast.AST) -> str | None:
    if not isinstance(node, ast.Call):
        return None
    target, mode = _open_call(node)
    if (
        target is not None
        and isinstance(mode, ast.Constant)
        and isinstance(mode.value, str)
        and "w" in mode.value
    ):
        return ast.dump(target)
    return None


def _is_read_mode(mode: ast.AST | None) -> bool:
    if mode is None:
        return True
    return (
        isinstance(mode, ast.Constant)
        and isinstance(mode.value, str)
        and "r" in mode.value
        and "w" not in mode.value
    )


def _open_read_target(node: ast.AST) -> str | None:
    if not isinstance(node, ast.Call):
        return None
    if isinstance(node.func, ast.Attribute) and node.func.attr in (
        "read_text",
        "read_bytes",
    ):
        return ast.dump(node.func.value)
    target, mode = _open_call(node)
    if target is not None and _is_read_mode(mode):
        return ast.dump(target)
    return None


TRUNCATION_GUIDANCE = (
    "open(path, 'w') truncates the file before evaluating .write(...) arguments; "
    "read the file into a variable before opening it for writing"
)


def _write_calls(
    node: ast.AST, writers: dict[str, str]
) -> Iterator[tuple[ast.Call, str | None]]:
    for call in ast.walk(node):
        if not (
            isinstance(call, ast.Call)
            and isinstance(call.func, ast.Attribute)
            and call.func.attr in ("write", "writelines")
        ):
            continue
        holder = call.func.value
        if isinstance(holder, ast.Name):
            target = writers.get(holder.id)
        elif isinstance(holder, ast.NamedExpr):
            target = _open_write_target(holder.value)
        else:
            target = _open_write_target(holder)
        yield call, target


class _TruncateGuard(_Guard):
    def __init__(self, source: str, filename: str) -> None:
        super().__init__(source, filename)
        # The scope's names bound to a file opened to write or to read, each
        # with the dumped AST of the file's path.
        self.writers: dict[str, str] = {}
        self.readers: dict[str, str] = {}

    def _drop(self, *names: str) -> None:
        for name in names:
            self.writers.pop(name, None)
            self.readers.pop(name, None)

    def _bind(
        self, target: ast.AST, writer: str | None, reader: str | None = None
    ) -> None:
        if not isinstance(target, ast.Name):
            self._drop(*_bound_names(target))
        elif writer is not None:
            self.writers[target.id] = writer
        elif reader is not None:
            self.readers[target.id] = reader
        else:
            self._drop(target.id)

    def _bind_statement(self, statement: ast.stmt) -> None:
        if isinstance(statement, ast.Assign):
            value, writer = statement.value, _open_write_target(statement.value)
            reader = _open_read_target(
                value.value if isinstance(value, ast.NamedExpr) else value
            )
            for target in statement.targets:
                self._bind(target, writer, reader)
        elif isinstance(statement, ast.AnnAssign) and isinstance(
            statement.target, ast.Name
        ):
            value = statement.value
            self._bind(statement.target, _open_write_target(value) if value else None)
        else:
            self._drop(*_bound_names(statement))

    def _check_call(self, call: ast.Call, target: str | None) -> None:
        if target is None:
            return
        for arg in [*call.args, *(kw.value for kw in call.keywords)]:
            for sub in ast.walk(arg):
                if not isinstance(sub, ast.Call):
                    continue
                read = _open_read_target(sub)
                if (
                    read is None
                    and isinstance(sub.func, ast.Attribute)
                    and isinstance(sub.func.value, ast.Name)
                ):
                    # `reader.read()` through a tracked with- or reader-bound
                    # name reads the file that name was bound to.
                    read = self.readers.get(sub.func.value.id)
                if read == target:
                    self._refuse(call, TRUNCATION_GUIDANCE)

    def _check_node(self, node: ast.AST) -> None:
        for call, target in _write_calls(node, self.writers):
            self._check_call(call, target)

    def _scan_def(
        self, statement: ast.FunctionDef | ast.AsyncFunctionDef | ast.ClassDef
    ) -> None:
        bases = statement.bases if isinstance(statement, ast.ClassDef) else []
        for node in [*statement.decorator_list, *bases]:
            self._check_node(node)
        self._drop(statement.name)
        if isinstance(statement, (ast.FunctionDef, ast.AsyncFunctionDef)):
            for node in ast.walk(statement):
                if isinstance(node, (ast.Global, ast.Nonlocal)):
                    self._drop(*node.names)
        outer = self.writers, self.readers
        self.writers, self.readers = {}, {}
        self.scan(statement.body)
        self.writers, self.readers = outer

    def _scan_try(self, statement: ast.Try | ast.TryStar) -> None:
        self.scan(statement.body)
        for handler in statement.handlers:
            if handler.name:
                self._drop(handler.name)
            self.scan(handler.body)
        self.scan(statement.orelse)
        self.scan(statement.finalbody)

    def _scan_with(self, statement: ast.With | ast.AsyncWith) -> None:
        for item in statement.items:
            self._check_node(item.context_expr)
            if item.optional_vars is not None:
                self._bind(
                    item.optional_vars,
                    _open_write_target(item.context_expr),
                    _open_read_target(item.context_expr),
                )
        self.scan(statement.body)

    def _scan_branches(
        self, statement: ast.For | ast.AsyncFor | ast.If | ast.While
    ) -> None:
        if isinstance(statement, (ast.For, ast.AsyncFor)):
            self._check_node(statement.iter)
            self._drop(*_bound_names(statement.target))
        else:
            self._check_node(statement.test)
        self.scan(statement.body)
        self.scan(statement.orelse)

    def _scan_match(self, statement: ast.Match) -> None:
        self._check_node(statement.subject)
        for case in statement.cases:
            self._drop(*_bound_names(case.pattern))
            self.scan(case.body)

    def _scan_statement(self, statement: ast.stmt) -> None:
        if isinstance(statement, (ast.With, ast.AsyncWith)):
            self._scan_with(statement)
        elif isinstance(
            statement, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)
        ):
            self._scan_def(statement)
        elif isinstance(statement, (ast.For, ast.AsyncFor, ast.If, ast.While)):
            self._scan_branches(statement)
        elif isinstance(statement, (ast.Try, ast.TryStar)):
            self._scan_try(statement)
        elif isinstance(statement, ast.Match):
            self._scan_match(statement)
        else:
            self._check_node(statement)
            self._bind_statement(statement)

    def scan(self, statements: list[ast.stmt]) -> None:
        for statement in statements:
            self._scan_statement(statement)


def _guard_truncate_before_read(source: str, tree: ast.Module, filename: str) -> None:
    """Refuse a write whose arguments read the file being truncated.

    The truncate lands before the write's arguments evaluate, whatever binds
    the writer: an inline call, a name a with statement or an assignment
    binds, or a with-bound reader the arguments read through. Statements are
    visited in order, and only provable shapes are refused: any other
    binding of a tracked name drops it, so a refusal never invents a
    relationship the source does not state.
    """
    _TruncateGuard(source, filename).scan(tree.body)


class _ToolGuard(_Guard):
    def __init__(self, source: str, filename: str, protected: frozenset[str]) -> None:
        super().__init__(source, filename)
        self._protected = protected

    def _refuse_tool(
        self, node: ast.AST, name: str, *, deleting: bool = False
    ) -> NoReturn:
        refusal = _cannot_delete_tool if deleting else _cannot_assign_tool
        self._refuse(node, refusal(name))

    def _walk_nested(self, node: ast.AST) -> None:
        for sub in ast.walk(node):
            if isinstance(sub, ast.Global):
                for name in sub.names:
                    if name in self._protected:
                        self._refuse_tool(sub, name)

    def _walk_def(
        self, node: ast.FunctionDef | ast.AsyncFunctionDef | ast.ClassDef
    ) -> None:
        if node.name in self._protected:
            self._refuse_tool(node, node.name)
        for dec in node.decorator_list:
            self.walk_module(dec)
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            for default in node.args.defaults + [
                item for item in node.args.kw_defaults if item is not None
            ]:
                self.walk_module(default)
        else:
            for base in node.bases:
                self.walk_module(base)
            for keyword in node.keywords:
                self.walk_module(keyword.value)
        self._walk_nested(node)

    def _check_import(self, node: ast.Import | ast.ImportFrom) -> None:
        if isinstance(node, ast.Import):
            for alias in node.names:
                bound = alias.asname or alias.name.split(".")[0]
                if bound in self._protected:
                    self._refuse_tool(alias, bound)
            return
        for alias in node.names:
            bound = alias.asname or alias.name
            if bound in self._protected and not (
                node.module == "albedo" and bound == alias.name
            ):
                self._refuse_tool(alias, bound)

    def _check_binding(self, node: ast.AST) -> None:
        if isinstance(node, ast.Name) and isinstance(node.ctx, (ast.Store, ast.Del)):
            if node.id in self._protected:
                self._refuse_tool(node, node.id, deleting=isinstance(node.ctx, ast.Del))
        elif isinstance(node, (ast.ExceptHandler, ast.MatchAs, ast.MatchStar)):
            if node.name in self._protected:
                self._refuse_tool(node, node.name)
        elif isinstance(node, ast.MatchMapping):
            if node.rest in self._protected:
                self._refuse_tool(node, node.rest)
        elif isinstance(node, (ast.Import, ast.ImportFrom)):
            self._check_import(node)

    def walk_module(self, node: ast.AST) -> None:
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            self._walk_def(node)
            return
        if isinstance(node, ast.Lambda):
            for default in node.args.defaults + [
                item for item in node.args.kw_defaults if item is not None
            ]:
                self.walk_module(default)
            self._walk_nested(node.body)
            return
        if isinstance(
            node, (ast.ListComp, ast.SetComp, ast.DictComp, ast.GeneratorExp)
        ):
            for sub in ast.walk(node):
                if isinstance(sub, ast.NamedExpr) and sub.target.id in self._protected:
                    self._refuse_tool(sub.target, sub.target.id)
            return
        self._check_binding(node)
        for child in ast.iter_child_nodes(node):
            self.walk_module(child)


def _guard_tools(
    source: str, tree: ast.Module, filename: str, protected: frozenset[str]
) -> None:
    _guard_truncate_before_read(source, tree, filename)
    if not protected:
        return
    guard = _ToolGuard(source, filename, protected)
    for statement in tree.body:
        guard.walk_module(statement)


# Cells whose source linecache holds, oldest first; see remember_source.
CELL_SOURCES: collections.OrderedDict[str, None] = collections.OrderedDict()
CELL_SOURCES_LIMIT = 256


def remember_source(source: str, filename: str) -> None:
    """Lets inspect.getsource read what a cell defined, as for a file: a filter
    or a callback saves its own source that way. linecache keeps an entry with
    no mtime through checkcache; the oldest cells' entries are dropped."""
    linecache.cache[filename] = (
        len(source),
        None,
        source.splitlines(keepends=True),
        filename,
    )
    CELL_SOURCES.pop(filename, None)
    CELL_SOURCES[filename] = None
    while len(CELL_SOURCES) > CELL_SOURCES_LIMIT:
        oldest, _ = CELL_SOURCES.popitem(last=False)
        _ = linecache.cache.pop(oldest, None)


def compile_cell(
    source: str,
    filename: str,
    protected: frozenset[str] = frozenset(),
) -> tuple[CodeType, CodeType | None, ast.Module]:
    """Compile every part before running; return the unmodified tree for state
    capture."""
    with warnings.catch_warnings():
        # A regex in a plain string ("\d") runs fine; its SyntaxWarning would
        # only ride along in the result.
        warnings.simplefilter("ignore", SyntaxWarning)
        tree = ast.parse(source, filename=filename)
        _guard_tools(source, tree, filename, protected)
        original = ast.Module(body=list(tree.body), type_ignores=tree.type_ignores)
        last = tree.body[-1] if tree.body else None
        trailing = None
        if isinstance(last, ast.Expr):
            _ = tree.body.pop()
            trailing = ast.Expression(last.value)
        prefix: CodeType = compile(
            tree, filename, "exec", ast.PyCF_ALLOW_TOP_LEVEL_AWAIT
        )
        suffix: CodeType | None = (
            compile(trailing, filename, "eval", ast.PyCF_ALLOW_TOP_LEVEL_AWAIT)
            if trailing
            else None
        )
    return prefix, suffix, original


def _bound_names(node: ast.AST) -> set[str]:
    names = {
        item.id
        for item in ast.walk(node)
        if isinstance(item, ast.Name) and isinstance(item.ctx, (ast.Store, ast.Del))
    }
    for item in ast.walk(node):
        if isinstance(item, ast.ExceptHandler):
            if item.name:
                names.add(item.name)
        elif isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
            names.add(item.name)
    return names


def index_definition(aliases: dict[str, set[str]], key: str) -> None:
    if "#" in key:
        aliases.setdefault(key.partition("#")[0], set()).add(key)


def reindex_definitions(
    definitions: MutableMapping[str, str], aliases: dict[str, set[str]]
) -> None:
    aliases.clear()
    for key in definitions:
        index_definition(aliases, key)


def _drop_definition(
    definitions: MutableMapping[str, str], aliases: dict[str, set[str]], name: str
) -> None:
    definitions.pop(name, None)
    for key in aliases.pop(name, ()):
        del definitions[key]


def _decorator_source_span(
    statement: ast.stmt, lines: list[str], previous_end: int
) -> ast.stmt:
    if (
        not isinstance(statement, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef))
        or not statement.decorator_list
    ):
        return statement
    # A decorator expression may start after its @ on another line.
    # The preceding statement bounds the scan away from string contents.
    for index in range(previous_end, statement.lineno - 1):
        if lines[index].lstrip(" \t\f").startswith("@"):
            source_span = ast.copy_location(ast.Pass(), statement)
            source_span.lineno = index + 1
            source_span.col_offset = 0
            return source_span
    return statement


def _statement_bound_names(statement: ast.stmt) -> tuple[set[str], bool]:
    if isinstance(statement, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
        return {statement.name}, True
    if isinstance(statement, ast.Import):
        return {
            alias.asname or alias.name.split(".")[0] for alias in statement.names
        }, True
    if isinstance(statement, ast.ImportFrom):
        return {
            alias.asname or alias.name for alias in statement.names if alias.name != "*"
        }, True
    return _bound_names(statement), False


def _definition_changes(
    source: str, tree: ast.Module
) -> list[tuple[ast.stmt, set[str], str | None, bool]]:
    changes: list[tuple[ast.stmt, set[str], str | None, bool]] = []
    # Match Python source lines without splitting formfeeds or Unicode separators.
    lines = re.split(r"\r\n|\r|\n", source)
    previous_end = 0
    for statement in tree.body:
        source_span = _decorator_source_span(statement, lines, previous_end)
        previous_end = statement.end_lineno or statement.lineno
        names, definition = _statement_bound_names(statement)
        if names:
            changes.append(
                (
                    statement,
                    names,
                    ast.get_source_segment(source, source_span) if definition else None,
                    isinstance(statement, ast.Import),
                )
            )
    return changes


def _is_plain_dotted_import(statement: ast.stmt, name: str, *, is_import: bool) -> bool:
    return (
        is_import
        and isinstance(statement, ast.Import)
        and any(
            alias.name.startswith(name + ".") and alias.asname is None
            for alias in statement.names
        )
    )


def _has_dotted_import(statement: ast.stmt, *, is_import: bool) -> bool:
    return (
        is_import
        and isinstance(statement, ast.Import)
        and any("." in alias.name and alias.asname is None for alias in statement.names)
    )


def _record_captured_definition(
    definitions: MutableMapping[str, str],
    aliases: dict[str, set[str]],
    statement: ast.stmt,
    names: set[str],
    segment: str,
    *,
    is_import: bool,
) -> None:
    key = next(iter(names), "definition")
    if _has_dotted_import(statement, is_import=is_import):
        while key in definitions:
            key += "#2"
    elif key in definitions:
        _drop_definition(definitions, aliases, key)
    # One source segment is replayed once; its imports bind every listed name.
    if segment not in definitions.values():
        definitions[key] = segment
        index_definition(aliases, key)


def capture_definitions(
    source: str,
    tree: ast.Module,
    definitions: MutableMapping[str, str],
    aliases: dict[str, set[str]],
    upto_line: int | None = None,
) -> None:
    for statement, names, segment, is_import in _definition_changes(source, tree):
        if (
            upto_line is not None
            and (statement.end_lineno or statement.lineno) >= upto_line
        ):
            continue
        for name in names:
            # Plain dotted imports share their root binding and must accumulate.
            if not _is_plain_dotted_import(statement, name, is_import=is_import):
                _drop_definition(definitions, aliases, name)
        if segment is not None:
            _record_captured_definition(
                definitions, aliases, statement, names, segment, is_import=is_import
            )


def called_bindings(source: str, injected: set[str]) -> list[str]:
    """The injected bindings a cell's code calls, as dotted names such as
    `files.find` or `run`, sorted; the loop compares them across steps."""
    try:
        tree = ast.parse(source)
    except SyntaxError, ValueError:
        return ["syntax_error"]
    names: set[str] = set()
    for node in ast.walk(tree):
        if not isinstance(node, ast.Call):
            continue
        parts: list[str] = []
        target = node.func
        while isinstance(target, ast.Attribute):
            parts.append(target.attr)
            target = target.value
        if (
            isinstance(target, ast.Name)
            and (target.id in injected or target.id == "open")
            and not target.id.startswith("_")
        ):
            names.add(".".join([target.id, *reversed(parts)][:3]))
    return sorted(names)[:64]


def first_line(code: str) -> str:
    """The cell's first line that is not blank or a comment, for one-line displays."""
    for line in code.splitlines():
        stripped = line.strip()
        if stripped and not stripped.startswith("#"):
            return stripped[:200]
    return "python cell"
