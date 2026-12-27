"""Shared helpers for generated sections of handwritten files."""


def replace_section(text: str, name: str, body: str) -> str:
    """Replace one whole marked section without touching either boundary."""
    lines = text.splitlines(keepends=True)
    begin = f"BEGIN GENERATED {name}"
    end = f"END GENERATED {name}"
    markers = {f"// {begin}", f"<!-- {begin} -->"}
    starts = [i for i, line in enumerate(lines) if line.strip() in markers]
    if len(starts) != 1:
        raise ValueError(f"expected one {begin} marker")
    start = starts[0]
    closing = lines[start].rstrip().replace(begin, end)
    stops = [i for i, line in enumerate(lines) if line.rstrip() == closing]
    if len(stops) != 1 or stops[0] <= start:
        raise ValueError(f"expected one matching {end} marker")
    ending = "\n\n" if closing.startswith("<!--") else "\n"
    lines[start + 1 : stops[0]] = [body.rstrip() + ending]
    return "".join(lines)
