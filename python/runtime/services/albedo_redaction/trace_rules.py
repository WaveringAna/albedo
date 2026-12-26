# Vendored from nekomimi-llc/egemma-pii-secrets at revision
# 98eba7d519b1e639d6fb4ebbe83355d6f01a6502 (trace_rules.py, sha256
# 3a3a811e7d1baa66a6861838ad7ffe887dcecfe6f355c1bf2f03a386615d7742), Apache-2.0.
# Only formatted: test/harness/redaction/redaction_test.py checks that its syntax tree
# matches the upstream file. Put albedo's changes in overlay.py, not here.
import base64
import binascii

import re
import ipaddress

_OCT = r"(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)"
IPV4 = re.compile(rf"(?<![\w.]){_OCT}(?:\.{_OCT}){{3}}(?![\w.]|\.\d)")
IPV6 = re.compile(r"(?<![\w:])[0-9a-fA-F:]*:[0-9a-fA-F:]*:[0-9a-fA-F:]*(?![\w:])")
HOME = re.compile(r"(?:/Users/|/home/|[Cc]:\\\\?Users\\\\?)([A-Za-z0-9._-]+)")
LOGIN = re.compile(
    r"(?<![\w.@:/-])([a-z_][a-z0-9_.-]{0,31})@(?=(?:\d{1,3}(?:\.\d{1,3}){3}(?![\w.])|\[[0-9a-fA-F:]+\]|[A-Za-z][A-Za-z0-9-]*)(?![\w.-]*\.[A-Za-z]{2,}\b))"
)
SLOT = re.compile(
    r"""(?i)(?:\\*["'])?\b([A-Z0-9_]*(?:TOKEN|SECRET|PASSWORD|PASSWD|PWD|API_?KEY|ACCESS_?KEY|PRIVATE_?KEY|AUTH|AUTHORIZATION|COOKIE))\b(?:\\*["'])?\s*[:=]\s*(?:\\*["'])?([^\s"',}\]\\]{1,200})"""
)
URI_CRED = re.compile(r"\b[a-z][a-z0-9+.-]*://[^/\s:@'\"]+:([^@\s/'\"]+)@")
CONN = re.compile(r"\b[a-z][a-z0-9+.-]*://[^/\s:@'\"]+:[^@\s/'\"]+@[^\s'\"<>`]+")
CURL_U = re.compile(r"(?:\s-u|--user)\s+['\"]?[^:\s'\"]+:([^\s'\"]+)")
BEARER = re.compile(r"(?i)\b(?:bearer|token)\s+([A-Za-z0-9._~+/=-]{16,})")
REF = re.compile(
    r"^(?:\$\{?\w+\}?|process\.env\.\w+|os\.environ.*|<[^>]*>?|None|null|true|false|\*+|\.\.\.|\$\{\{.*|\{\{.*|(?:vault|env|ssm|secret|secrets|op|aws-sm|gcp-sm|keyvault):\S+|.*\w\(.*|(?i:settings|config|cfg|conf|env|os|process|vault|session|self|this|ctx|request|secrets|app|params|args|opts|options)\.[\w.]+)$"
)
SKIP_USERS = {
    "Shared",
    "runner",
    "nixbld",
    "root",
    "git",
    "admin",
    "debian",
    "ubuntu",
    "nixos",
    "postgres",
    "ec2-user",
    "core",
    "ipmi",
    "nobody",
    "www-data",
}
PEM_PRIVATE = re.compile(
    r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----(?:(?:\\n|\\r|\s)*[A-Za-z0-9+/=]{16,})+(?:(?:\\n|\\r|\s)*[A-Za-z0-9+/=]{1,15})?(?:(?:\\n|\\r|\s)*-----END [A-Z0-9 ]*PRIVATE KEY-----)?"
)
RAW_PREFIX = re.compile(
    r"(?<![A-Za-z0-9_-])(?:sk-ant-|sk-proj-|sk_live_|sk_test_|rk_live_|rk_test_|ghp_|gho_|ghs_|ghu_|github_pat_|glpat-|xox[abpr]-|hf_|npm_|dop_v1_|pplx-|nvapi-|xai-)[A-Za-z0-9._-]{8,}"
)
BASIC = re.compile(r"(?i)\bauthorization:\s*basic\s+([^\s\"',;]+)")

DB_URI = re.compile(
    r"(?i)\b(?:jdbc:[a-z0-9]+:(?://)?|(?:postgres(?:ql)?|mysql|mariadb|mongodb(?:\+srv)?|rediss?|amqps?|sqlserver|mssql|clickhouse|cassandra|cockroachdb|oracle)://)[^\s'\"<>`]+"
)

B64RUN = re.compile(
    r"(?<![A-Za-z0-9+/_-])[A-Za-z0-9+/_-]{20,}={0,2}(?![A-Za-z0-9+/_=-])"
)
DATA_URI = re.compile(r"data:[\w/+.-]+;base64,$")
KNOWN_PREFIX = re.compile(
    r"\b(?:sk-ant-|sk-proj-|sk_live_|sk_test_|rk_live_|sk-|sk_|ghp_|gho_|ghs_|github_pat_|glpat-|xox[abpr]-|AKIA[0-9A-Z]{12}|hf_|AIza|npm_|SG\.|dop_v1_|pplx-|nvapi-|xai-)[A-Za-z0-9._-]{8,}"
)


def _b64_text(s):
    """The decoded text of a base64 run, or None when it isn't base64 or doesn't decode to readable text."""
    t = s.rstrip("=")
    for alt in (None, b"-_"):
        try:
            raw = base64.b64decode(t + "=" * (-len(t) % 4), altchars=alt, validate=True)
        except binascii.Error, ValueError:
            continue
        try:
            txt = raw.decode("utf-8")
        except UnicodeDecodeError:
            return None
        return (
            txt
            if txt
            and sum(c.isprintable() or c in "\n\r\t" for c in txt) >= 0.9 * len(txt)
            else None
        )
    return None


def b64_spans(text, inner=None):
    """A base64 run whose decoded text holds a secret (by the rules, a known key prefix, or `inner`, e.g. the tagger) is redacted whole."""
    out = []
    for m in B64RUN.finditer(text):
        if DATA_URI.search(text[max(0, m.start() - 48) : m.start()]):
            continue
        txt = _b64_text(m.group(0))
        if txt is None:
            continue
        inside = rule_spans(txt, inner=inner, depth=0) + (inner(txt) if inner else [])
        if KNOWN_PREFIX.search(txt) or any(
            s["label"].startswith("SECRET") for s in inside
        ):
            out.append(
                {
                    "start": m.start(),
                    "end": m.end(),
                    "label": "SECRET_TOKEN",
                    "fine": "base64_contains_secret",
                }
            )
    return out


def opaque_blobs(text, min_len=40):
    """Long base64 runs that don't decode to text (encrypted, compressed, binary): candidates for the review list, never auto-redacted."""
    return [
        {"start": m.start(), "end": m.end(), "label": "OPAQUE_BLOB"}
        for m in B64RUN.finditer(text)
        if len(m.group(0)) >= min_len
        and not DATA_URI.search(text[max(0, m.start() - 48) : m.start()])
        and not re.fullmatch(r"[0-9a-f]+", m.group(0))
        and _b64_text(m.group(0)) is None
    ]


def rule_spans(text, inner=None, depth=1):
    out = []
    for m in IPV4.finditer(text):
        out.append({"start": m.start(), "end": m.end(), "label": "IP_ADDRESS"})
    for m in IPV6.finditer(text):
        try:
            ipaddress.IPv6Address(m.group(0))
        except ValueError:
            continue
        if re.fullmatch(r"[\d:]+", m.group(0)) and "::" not in m.group(0):
            continue  # times like 12:30:45
        out.append({"start": m.start(), "end": m.end(), "label": "IP_ADDRESS"})
    for m in HOME.finditer(text):
        if m.group(1) not in SKIP_USERS:
            out.append({"start": m.start(1), "end": m.end(1), "label": "PERSON"})
    for m in LOGIN.finditer(text):
        if m.group(1) not in SKIP_USERS:
            out.append({"start": m.start(1), "end": m.end(1), "label": "PERSON"})
    for m in SLOT.finditer(text):
        v = m.group(2)
        if (
            not REF.match(v)
            and v.lower() not in ("bearer", "basic", "token", "digest")
            and not re.search(r"[xX*•]{4,}", v)
        ):  # masked hints aren't values  # an auth scheme word, the value follows it
            out.append({"start": m.start(2), "end": m.end(2), "label": "SECRET_TOKEN"})
    for m in CONN.finditer(text):
        e = m.end()
        while e > m.start() and text[e - 1] in ".,;:)]}":
            e -= 1  # trailing punctuation is not part of the URI
        out.append({"start": m.start(), "end": e, "label": "SECRET_CONNECTION"})
    for rx in (URI_CRED, CURL_U, BEARER):
        for m in rx.finditer(text):
            out.append(
                {
                    "start": m.start(1),
                    "end": m.end(1),
                    "label": "SECRET_PASSWORD" if rx is not BEARER else "SECRET_TOKEN",
                }
            )
    for m in PEM_PRIVATE.finditer(text):
        out.append({"start": m.start(), "end": m.end(), "label": "SECRET_PRIVATE_KEY"})
    for m in RAW_PREFIX.finditer(text):
        if not re.search(
            r"[xX*•]{4,}|\.{3}", m.group(0)
        ):  # masked hints like ghp_XXXX0nVW or xoxb-xxxx…
            out.append({"start": m.start(), "end": m.end(), "label": "SECRET_TOKEN"})
    for m in DB_URI.finditer(text):
        e = m.end()
        while e > m.start() and text[e - 1] in ".,;:)]}":
            e -= 1  # trailing punctuation is not part of the URL
        out.append({"start": m.start(), "end": e, "label": "SECRET_CONNECTION"})
    for m in BASIC.finditer(text):
        out.append({"start": m.start(1), "end": m.end(1), "label": "SECRET_PASSWORD"})
    if depth > 0:
        out += b64_spans(text, inner)
    return out


VETO = [
    re.compile(r"data:[\w/+.-]+;base64,[A-Za-z0-9+/=]+"),  # inline images/fonts
    re.compile(
        r"\b(?:ssh-(?:rsa|ed25519|dss)|ecdsa-sha2-nistp\d+|sk-ssh-ed25519@openssh\.com) AAAA[A-Za-z0-9+/=]+"
    ),  # ssh public keys
    re.compile(
        r"-----BEGIN (?:CERTIFICATE|PUBLIC KEY|RSA PUBLIC KEY|CERTIFICATE REQUEST|X509 CRL)-----[\sA-Za-z0-9+/=]*(?:-----END [A-Z0-9 ]+-----)?"
    ),  # public PEM blocks
    re.compile(
        r"\b(?:sha1|sha256|sha384|sha512)[-:][A-Za-z0-9+/=]{20,}"
    ),  # integrity / content digests
    re.compile(
        r"(?i)\b(?:commit|revision|rev|sha|hash|digest) ([0-9a-f]{7,64})\b"
    ),  # hashes named as such
    re.compile(
        r"\bpk_(?:test|live)_[A-Za-z0-9]{10,}"
    ),  # stripe publishable keys (public by design)
]


def veto_ranges(text):
    """Character ranges that are provably public: never redacted, whatever the model says."""
    out = [
        (m.start(m.lastindex or 0), m.end(m.lastindex or 0))
        for rx in VETO
        for m in rx.finditer(text)
    ]
    for m in B64RUN.finditer(
        text
    ):  # base64 that decodes to plain JSON with no secret in it
        if (
            text[m.end() : m.end() + 1] == "."
            or text[max(0, m.start() - 1) : m.start()] == "."
        ):  # a JWT segment (header.payload.signature): a secret, never vetoed
            continue
        txt = _b64_text(m.group(0))
        if (
            txt
            and txt.lstrip()[:1] in "{["
            and not KNOWN_PREFIX.search(txt)
            and not any(
                s["label"].startswith("SECRET") for s in rule_spans(txt, depth=0)
            )
        ):
            out.append((m.start(), m.end()))
    return out


def apply_veto(spans, text, share=0.8):
    """Drop secret spans that lie (mostly) inside a provably public shape; base64 runs found to hide a secret are kept."""
    vr = veto_ranges(text)

    def covered(s):
        n = sum(max(0, min(e, s["end"]) - max(b, s["start"])) for b, e in vr)
        return n >= share * max(1, s["end"] - s["start"])

    return [
        s
        for s in spans
        if not (
            s["label"].startswith("SECRET")
            and s.get("fine") != "base64_contains_secret"
            and covered(s)
        )
    ]


if __name__ == "__main__":
    for t in [
        "ssh root@100.64.0.11 uptime",
        "listen 10.88.0.10:8080 and [::1]:443, 2001:41d0:700:2073::1/128",
        "/Users/dawn/proj/.envrc and /home/regent/ark",
        "mail ana@nekomimi.pet",
        "brew python@3.15 and bun@1.4.4",
        'MEALIE_TOKEN: "your-mealie-token", KEY=${KEY}, REDIS_URL=redis://default:hunter22@db:6379',
        "curl -u rokudev:1234 --digest x",
        "Authorization: Bearer abcdefghijklmnop1234",
        "version 1.3.48 and 12:30:45 and v10.6.1.2",
        "regent@vassago ~ %",
        "sha 2001:db8 no",
        "url = process.env.DATABASE_URL || 'postgres://app:s3cret@localhost:5432/app';",
        "see (mysql://u:p@db.internal/x).",
        "cfg=c2tfYW50X2FwaTAzX2szSng5UXdMbVo4cFIydFY=",
        "session_state=eyJ0aGVtZSI6ICJkYXJrIiwgImxhbmciOiAiZW4ifQ==",
        "blob REJfUEFTU1dPUkQ9Y29ycmVjdC1ob3JzZS05 end",
        "favicon data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAAB",
        "u=cG9zdGdyZXM6Ly9hcHA6czNjcmV0cHdAZGI6NTQzMi94",
        "commit 0437917600640320706b4ae88726df7783434c87 and uuid 0b6b5ee236534 0c798afaf287535ce4a",
        "gAAAAABoZ3QWZk9x3Lm2Qp8Rt1Vw4Xy7Za0Bc3De6Fg9Hj2Kl5Mn8Pq1Rs4Tu7Vw0Xy3Za6Bc9De2Fg5Hj8Kl1Mn4Pq7==",
        "the variable name ThisIsAVeryLongCamelCaseIdentifierName",
    ]:
        print(
            repr(t)[:70],
            [t[s["start"] : s["end"]][:24] + ":" + s["label"] for s in rule_spans(t)],
            [s["label"] for s in opaque_blobs(t)],
        )
    print(
        "--- veto: a fake 'model' flags every token of 12+ chars as a secret; what survives the veto"
    )
    for t in [
        'logo = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk"',
        'deploy_key: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKG9GL8IWKitR1Qoh"',
        "pub: |\n  -----BEGIN PUBLIC KEY-----\n  MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgK\n  -----END PUBLIC KEY-----",
        '"integrity": "sha512-KzfsOmYjeOohtEvS/Cmxw2VWkJtndvoxxVbVU3Gn2Rm"',
        "after commit 685559aff05bc7b28df86df76d1163093f54d0c2 it broke",
        "STRIPE_PUB_KEY=pk_test_ogX4gG0cEyvpoXoSRyAXpbH8F9HQ",
        "cursor=eyJ0aGVtZSI6ICJkYXJrIiwgImxhbmciOiAiZGUifQ",
        "STRIPE_SECRET=sk_live_ogX4gG0cEyvpoXoSRyAXpbH8F9HQ",
        "key -----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA",
        "cfg=eyJhcGlfa2V5IjogInNrX2xpdmVfazNKeDlRd0xtWjhwUjJ0VmFiYyJ9",
    ]:
        fake = [
            {"start": m.start(), "end": m.end(), "label": "SECRET_TOKEN"}
            for m in re.finditer(r"[^\s\"'=:|]{12,}", t)
        ] + rule_spans(t)
        print(
            repr(t)[:60], [t[s["start"] : s["end"]][:22] for s in apply_veto(fake, t)]
        )
