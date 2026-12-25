"""Check MCP tool results against their output schemas, one request a line.

The kernel's `mcp` binding (albedo_plugins/mcp_schema.py) starts this process
the first time a tool result has an `outputSchema` to be checked against, and
keeps it while the kernel runs; it exits at stdin EOF. Each request line is
`{"schema": ..., "instance": ...}` and each answer line `{"valid": ...,
"error": ...}`. `valid` is null when the result was not checked: the schema's
dialect is not one listed in DIALECTS, the schema is not valid in its
dialect, it refers to a document this never fetches, or the check passed its
bounds.

basic#json-schema-usage sets the rules: a schema without `$schema` is JSON
Schema 2020-12, a `$ref` that resolves to a network URI is never fetched, and
validation is bounded so a hostile schema cannot hold the validator. An
interval timer ends each check after CHECK_SECONDS, interrupting even a
regular expression that backtracks, and a schema or result deeper than
MAX_DEPTH or with more than MAX_NODES objects is not checked. The process
also limits itself: a check that spends CPU_SECONDS of CPU, which the timer
should have ended, kills it, and on Linux it may map at most ADDRESS_BYTES.
macOS refuses an address-space limit, so there the input bounds (the kernel
sends at most 1 MiB of result) and the CPU limit hold.
"""

import json
import math
import re
import resource
import signal
import sys
from collections.abc import Iterator
from types import FrameType
from typing import NoReturn

from jsonschema import (
    Draft4Validator,
    Draft6Validator,
    Draft7Validator,
    Draft201909Validator,
    Draft202012Validator,
    SchemaError,
)
from jsonschema.exceptions import best_match
from jsonschema.protocols import Validator
from referencing import Registry
from referencing.exceptions import NoSuchResource, Unresolvable

# The dialects checked, by `$schema` without its scheme or trailing "#". A
# schema without `$schema` is 2020-12.
DIALECTS: dict[str | None, type[Validator]] = {
    None: Draft202012Validator,
    "json-schema.org/draft/2020-12/schema": Draft202012Validator,
    "json-schema.org/draft/2019-09/schema": Draft201909Validator,
    "json-schema.org/draft-07/schema": Draft7Validator,
    "json-schema.org/draft-06/schema": Draft6Validator,
    "json-schema.org/draft-04/schema": Draft4Validator,
}

CHECK_SECONDS = 2.0
CPU_SECONDS = 4
ADDRESS_BYTES = 1 << 30
MAX_DEPTH = 64
MAX_NODES = 10_000
# The most characters of an error message an answer carries.
ERROR_CHARS = 500


class CheckTimeout(Exception):
    """A check ran past CHECK_SECONDS."""


def refuse(uri: str) -> NoReturn:
    """Every `$ref` outside the schema resolves to nothing: none is fetched."""
    raise NoSuchResource(ref=uri)


REGISTRY: Registry = Registry(retrieve=refuse)


def objects(value: object, depth: int = 0) -> Iterator[int]:
    """The depth of each object and array in `value`."""
    if isinstance(value, dict | list):
        yield depth
        for item in value.values() if isinstance(value, dict) else value:
            yield from objects(item, depth + 1)


def oversized(value: object, name: str) -> str | None:
    """Why `value`, the outputSchema or the structuredContent as `name` says,
    is past the bounds a check takes on, if it is."""
    for nodes, depth in enumerate(objects(value), start=1):
        if depth > MAX_DEPTH:
            return f"the {name} nests deeper than {MAX_DEPTH} levels"
        if nodes > MAX_NODES:
            return f"the {name} has more than {MAX_NODES} objects"
    return None


def dialect(schema: dict[str, object]) -> type[Validator] | str:
    """The validator for `schema`'s dialect, or why there is none."""
    declared = schema.get("$schema")
    if declared is not None and not isinstance(declared, str):
        return "the outputSchema's $schema is not a string"
    key = None
    if declared is not None:
        key = declared.split("://", 1)[-1].rstrip("#")
    found = DIALECTS.get(key)
    return found or f"the outputSchema's dialect {declared} is not supported"


def checker(schema: object) -> Validator | str:
    """A validator for `schema`, or why it is not checked."""
    if not isinstance(schema, dict):
        return "the outputSchema is not an object"
    found = dialect(schema)
    if isinstance(found, str):
        return found
    too_big = oversized(schema, "outputSchema")
    if too_big is not None:
        return too_big
    try:
        found.check_schema(schema)
    except SchemaError as error:
        return f"the outputSchema is not a valid schema: {error.message}"
    return found(schema, registry=REGISTRY)


def check(schema: object, instance: object) -> tuple[bool | None, str | None]:
    """Whether `instance` matches `schema`: True, False with the most relevant
    error, or None with why it was not checked."""
    validator = checker(schema)
    if isinstance(validator, str):
        return None, validator
    too_big = oversized(instance, "structuredContent")
    if too_big is not None:
        return None, too_big
    try:
        error = best_match(validator.iter_errors(instance))
    except Unresolvable as unresolved:
        return None, f"the outputSchema refers to {unresolved}, which is never fetched"
    except re.error as error:
        return None, f"the result could not be checked: {error}"
    if error is None:
        return True, None
    where = "/".join(str(part) for part in error.absolute_path)
    return False, f"{error.message} (at /{where})"


def bounded(schema: object, instance: object) -> tuple[bool | None, str | None]:
    """`check` within CHECK_SECONDS; a check that fails for any other reason
    is reported as not checked."""
    used = resource.getrusage(resource.RUSAGE_SELF)
    cap(resource.RLIMIT_CPU, math.ceil(used.ru_utime + used.ru_stime) + CPU_SECONDS)
    signal.setitimer(signal.ITIMER_REAL, CHECK_SECONDS)
    try:
        return check(schema, instance)
    except CheckTimeout:
        return None, f"the check did not finish within {CHECK_SECONDS:g} s"
    except (RecursionError, ValueError, TypeError, MemoryError) as error:
        return None, f"the result could not be checked: {error}"
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)


def expire(_signal: int, _frame: FrameType | None) -> None:
    raise CheckTimeout


def limit() -> None:
    """No core file when the CPU limit kills this process, and on Linux an
    address-space limit."""
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    if sys.platform == "linux":
        cap(resource.RLIMIT_AS, ADDRESS_BYTES)


def cap(kind: int, soft: int) -> None:
    """Set `kind`'s soft limit to `soft`, or to its hard limit if that is lower."""
    _, hard = resource.getrlimit(kind)
    if hard != resource.RLIM_INFINITY:
        soft = min(soft, hard)
    resource.setrlimit(kind, (soft, hard))


def answer(line: bytes) -> tuple[bool | None, str | None]:
    """The verdict on one request line."""
    try:
        request = json.loads(line)
    except (RecursionError, ValueError, MemoryError) as error:
        return None, f"the request could not be read: {error}"
    return bounded(request.get("schema"), request.get("instance"))


def main() -> None:
    limit()
    signal.signal(signal.SIGALRM, expire)
    for line in sys.stdin.buffer:
        valid, error = answer(line)
        reply = {
            "valid": valid,
            "error": None if error is None else error[:ERROR_CHARS],
        }
        sys.stdout.write(json.dumps(reply) + "\n")
        sys.stdout.flush()


if __name__ == "__main__":
    main()
