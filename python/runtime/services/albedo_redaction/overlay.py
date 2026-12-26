"""Rules albedo adds on top of the vendored trace_rules, one gap each.

Each rule only adds spans; the vendored rules and veto run unchanged. Spans
use the vendored shape: {"start", "end", "label"} in code points.
"""

import re
from collections.abc import Iterator

from albedo_redaction import trace_rules
from albedo_redaction.shapes import Found

_KEY = (
    r"[A-Z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|PWD|API_?KEY"
    r"|ACCESS_?KEY|PRIVATE_?KEY|AUTH|AUTHORIZATION|COOKIE)"
)
_SCHEMES = ("bearer", "basic", "token", "digest")
_MASKED = re.compile(r"[xX*•]{4,}")

# The vendored SLOT stops a value after 200 characters; this one takes the
# whole unquoted run, so the tail of a long token is not left behind.
LONG_SLOT = re.compile(
    rf"""(?i)(?:\\*["'])?\b({_KEY})\b(?:\\*["'])?\s*[:=]\s*(?:\\*["'])?([^\s"',}}\]\\]{{201,}})"""
)

# A quoted value is taken up to its closing quote, spaces included, so a
# passphrase is redacted whole. The second form is a quote escaped once or
# more, as in JSON held inside a string.
QUOTED_SLOT = re.compile(
    rf"""(?i)(?:\\*["'])?\b({_KEY})\b(?:\\*["'])?\s*[:=]\s*(?P<q>["'])(?P<v>(?:\\.|(?!(?P=q))[^\\\n]){{1,4096}})(?P=q)"""
)
ESCAPED_SLOT = re.compile(
    rf"""(?i)(?:\\*["'])?\b({_KEY})\b(?:\\*["'])?\s*[:=]\s*(?P<e>\\+)(?P<q>["'])(?P<v>(?:(?!(?P=e)(?P=q))[^\n]){{1,4096}}?)(?P=e)(?P=q)"""
)

# Header-style keys joined with hyphens (X-Api-Key, x-goog-api-key,
# client-secret), which the vendored word-only key pattern misses.
HYPHEN_KEY = re.compile(
    r"""(?i)(?<![\w-])((?:[a-z0-9]+-)*(?:api-key|access-key|private-key|secret-key|signing-key|auth-token|access-token|refresh-token|session-token|id-token|[a-z0-9]+-(?:token|secret|password|passwd|signature|cookie|credentials?)|set-cookie|cookie|authorization))(?:\\*["'])?\s*[:=]\s*(?:\\*["'])?([^\s"',;}\]\\]+)"""
)

# The vendored REF treats any value with "word(" in it, or starting with "<",
# as a reference. These narrower forms keep a call (`get_secret(name)`,
# `os.getenv(`) or a whole placeholder (`<your-token>`) and redact the rest.
REF = re.compile(
    r"^(?:\$\{?\w+\}?|process\.env\.\w+|os\.environ.*|<[^<>\s]*>|None|null|true|false|\*+|\.\.\.|\$\{\{.*|\{\{.*"
    r"|(?:vault|env|ssm|secret|secrets|op|aws-sm|gcp-sm|keyvault):\S+"
    r"|[A-Za-z_][\w.]*\((?:[\w.]*\))?"
    r"|(?i:settings|config|cfg|conf|env|os|process|vault|session|self|this|ctx|request|secrets|app|params|args|opts|options)\.[\w.]+)$"
)

# User directory names in any script. A name with spaces counts only when a
# path separator follows it (C:\Users\Ana Smith\...).
_NAME = r"[^\s/\\:'\"<>|`$;,()\[\]{}]+"
HOME = re.compile(
    rf"(?:/Users/|/home/|[Cc]:\\\\?Users\\\\?)({_NAME}(?: {_NAME})*(?=[/\\])|{_NAME})"
)


# Email addresses. The vendored rules leave them to the model; this keeps one
# that the model misses from going out whole. Package pins (python@3.15) have
# no alphabetic top-level label, and service logins such as git@github.com are
# skipped like the vendored user rules skip them.
EMAIL = re.compile(
    r"(?<![\w.%+-])([\w.%+-]{1,64})@(?:[\w-]{1,63}\.)+[^\W\d_]{2,24}(?![\w-])"
)


def _value(value: str) -> bool:
    return (
        not REF.match(value)
        and value.lower() not in _SCHEMES
        and not _MASKED.search(value)
    )


def _slots(text: str) -> Iterator[re.Match[str]]:
    """Secrets assigned to a name, in the group each pattern calls its value."""
    yield from LONG_SLOT.finditer(text)
    yield from HYPHEN_KEY.finditer(text)
    # The vendored rules skip these as references; most are not.
    for m in trace_rules.SLOT.finditer(text):
        if trace_rules.REF.match(m.group(2)):
            yield m


def _span(m: re.Match[str], group: int | str, label: str) -> Found:
    return {"start": m.start(group), "end": m.end(group), "label": label}


def spans(text: str) -> list[Found]:
    """Spans for the gaps the vendored rules leave, labelled like theirs."""
    out = [_span(m, 2, "SECRET_TOKEN") for m in _slots(text) if _value(m.group(2))]
    out += [
        _span(m, "v", "SECRET_TOKEN")
        for pattern in (QUOTED_SLOT, ESCAPED_SLOT)
        for m in pattern.finditer(text)
        if _value(m.group("v"))
    ]
    for pattern, group, label in ((HOME, 1, "PERSON"), (EMAIL, 0, "EMAIL")):
        out += [
            _span(m, group, label)
            for m in pattern.finditer(text)
            if m.group(1) not in trace_rules.SKIP_USERS
        ]
    return out
