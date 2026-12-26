"""The plain dictionaries the redaction code passes around."""

from typing import Any

# One JSON object of a protocol; readers check the fields they use.
type Message = dict[str, Any]  # noqa: AL021 -- decoded JSON

# {"start", "end", "label"} in code points, as the vendored rules write spans;
# merged ones also have "sources".
type Found = dict[str, Any]  # noqa: AL021 -- the vendored rules' own shape
