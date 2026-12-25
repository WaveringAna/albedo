from typing import override

import albedo_hook as hook
import albedo_trace
from albedo_api import HostSlot, PythonApi, Record


class WebSearch(Record):
    """One answered search: `r.answer` and `r["answer"]` both work. It prints
    as the answer followed by its numbered sources."""

    answer: str
    sources: list[Record]

    @override
    def __str__(self) -> str:
        lines = [self.answer, ""] if self.answer else []
        for index, source in enumerate(self.sources, 1):
            dated = f" ({source.published})" if source.published else ""
            lines.append(f"[{index}] {source.title}{dated}\n    {source.url}")
            if source.snippet:
                lines.append(f"    {source.snippet}")
        return "\n".join(lines)

    __repr__ = __str__

    def markdown(self) -> str:
        """The answer and a list of its linked sources, for the transcript."""
        lines = [self.answer, ""] if self.answer else []
        lines += [f"- [{source.title}]({source.url})" for source in self.sources]
        return "\n".join(lines)


_STATE = HostSlot("web_search")


@hook.reported("web_search", {"query": "query", "limit": "limit"})
async def web_search(query: str, limit: int = 8) -> WebSearch:
    """Search the web: a written answer and the sources behind it."""

    async def search() -> WebSearch:
        given: dict[str, object] = {"query": query, "limit": limit}
        found = await _STATE.dict_reply("web_search.search", given)
        answer = found["answer"]
        sources = found["sources"]
        if not isinstance(answer, str) or not isinstance(sources, list):
            raise TypeError("malformed web_search.search reply")
        return WebSearch(
            answer=answer,
            sources=[Record(source) for source in sources if isinstance(source, dict)],
        )

    return await albedo_trace.noted(
        "web", query, search(), lambda result: (True, result.markdown())
    )


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = api.host
    return {"web_search": web_search}
