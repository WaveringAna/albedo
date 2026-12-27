"""Code similarity: the Python side of the contract.

`albedo/agent/model_loop/similarity.gleam` claims to answer whether
`difflib.SequenceMatcher(None, a, b).ratio() >= threshold`, over Unicode
scalars with autojunk on. ``PYTHON_OPS`` computes that ratio for the Gleam
runner's batches of string pairs.
"""

import difflib
from collections.abc import Callable


def _ratios(cases: list[object]) -> list[object]:
    results: list[object] = []
    for case in cases:
        assert isinstance(case, dict)
        a, b = case["a"], case["b"]
        assert isinstance(a, str) and isinstance(b, str)
        results.append(difflib.SequenceMatcher(None, a, b).ratio())
    return results


PYTHON_OPS: dict[str, Callable[[list[object]], list[object]]] = {
    "ratios": _ratios,
}
