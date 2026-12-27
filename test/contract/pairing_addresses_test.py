"""Every pairing address the daemon accepts works where it is used.

The daemon decides which web addresses and relays may be saved or used for
one invitation (apps/albedo/src/albedo/http/iroh/pairing.gleam), and asks the
pairing helper's parser about each one it accepts
(apps/albedo/src/albedo/http/iroh/iroh_relay.gleam). The CLI builds the
invitation link from the web address with Go's URL parser
(cli/internal/cli/web_pair.go), a browser opens that link with its own parser,
and the pairing helper registers with the relay through its parser
(native/iroh/src/lib.rs). An address the daemon accepts and Go or a browser
refuses turns an invitation the daemon already made into one that cannot be
opened. A relay the daemon writes in another spelling than the helper reads
as a move in the settings screen. Only running the parsers on the same
generated addresses catches a disagreement.

Each generated batch goes to the daemon. Every accepted web address must give
a link that Go reads back and that every browser engine that started opens as
the same page (test/contract/pairing_browsers.mjs). Every accepted relay must
come back from the helper in the daemon's spelling. The helper may refuse an
address the daemon's policy accepts only for a malformed `xn--` label, which
the policy cannot judge, so a helper that refuses more fails the test.
"""

import contextlib
import os
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import urlsplit

from hypothesis import given, settings
from hypothesis import strategies as st
from support import GleamPeer, LinePeer, shared

import hypothesis_profiles
import subproc

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]

LABELS = [
    "example",
    "a",
    "relay-1",
    "ABC",
    "xn--bcher-kva",
    "XN--BCHER-KVA",
    "xn--0",
    "xn--",
    "xn--a-ecp",
    "1",
    "0",
    "255",
    "256",
    "08",
    "0x1",
    "-a",
    "a-",
    "",
    "localhost",
]
HOSTS = [
    "127.0.0.1",
    "127.0.0.1.",
    "1.2.3.4",
    "1.2.3.4.",
    "localhost",
    "[::1]",
    "1.2.3.08",
    "a.1.",
]
PATHS = [
    "",
    "/",
    "/x",
    "//",
    "/a/b",
    "/%2e",
    "/%",
    "/%2",
    "/%zz",
    "/a%2Fb",
    "/%E2%82%AC",
    "/a b",
    "/é",
    "/a|b",
    "/{x}",
    "/a^b",
    "/a\\b",
    "/a'b",
    '/a"b',
    "/a<b>",
    "/a`b",
    "/;a=b",
    "/a:b",
    "/a@b",
]
QUERIES = ["", "", "?", "?a=b", "?a=%", "?a b", "?é", "?a=%zz", "?[x]"]

host = st.one_of(
    st.tuples(
        st.lists(st.sampled_from(LABELS), min_size=1, max_size=4),
        st.sampled_from(["", "", "."]),
    ).map(lambda parts: ".".join(parts[0]) + parts[1]),
    st.sampled_from(HOSTS),
)
port = st.one_of(
    st.just(""),
    st.integers(-1, 70_000).map(lambda value: f":{value}"),
    st.sampled_from([":443", ":0443", ":", ":abc"]),
)
address = st.tuples(
    st.sampled_from(["https://", "https://", "http://", "HTTPS://", "Https://"]),
    st.sampled_from(["", "", "", "u@"]),
    host,
    port,
    st.sampled_from(PATHS),
    st.sampled_from(QUERIES),
    st.sampled_from(["", "", "", "#", "#x"]),
).map("".join)

relay = st.tuples(
    st.sampled_from(["https://", "https://", "https://", "HTTPS://", "http://"]),
    st.sampled_from(["", "", "", "", "u@"]),
    host,
    port,
    st.sampled_from(["", "/", "/", "//", "/x"]),
    st.sampled_from(["", "", "", "", "?"]),
).map("".join)


def a_label_host(value: str) -> bool:
    """Whether a label of the host in `value` is an IDNA A-label."""
    try:
        host = urlsplit(value).hostname or value
    except ValueError:
        host = value
    return any(label.lower().startswith("xn--") for label in host.split("."))


def pairing_helper() -> str:
    """`ALBEDO_IROH_BIN`, which the gate exports, or the build
    test/iroh-helper.sh makes and locates."""
    if path := os.environ.get("ALBEDO_IROH_BIN"):
        return path
    built = subproc.run(
        [str(ROOT / "test" / "iroh-helper.sh")],
        check=True,
        stdout=subprocess.PIPE,
        text=True,
    )
    return built.stdout.strip()


@dataclass
class Peers:
    gleam: GleamPeer
    links: LinePeer
    browsers: LinePeer | None
    helper: str


def start(stack: contextlib.ExitStack) -> Peers:
    helper = pairing_helper()
    # The peer asks the helper as the daemon does.
    os.environ.setdefault("ALBEDO_IROH_BIN", helper)
    gleam = stack.enter_context(GleamPeer())
    build = stack.enter_context(tempfile.TemporaryDirectory(prefix="pairlinkcheck-"))
    binary = Path(build) / "pairlinkcheck"
    subproc.run(
        [
            "go",
            "build",
            "-o",
            str(binary),
            "./internal/cli/pairlinkcheck",
        ],
        cwd=ROOT / "cli",
        check=True,
        env=dict(os.environ, CGO_ENABLED="0"),
    )
    links = LinePeer([str(binary)], ROOT)
    stack.callback(links.close)
    if not os.environ.get("PLAYWRIGHT_MODULE"):
        print(
            "pairing_addresses: PLAYWRIGHT_MODULE is unset, so no browser "
            "opens the links; run inside nix develop",
            file=sys.stderr,
        )
        return Peers(gleam, links, None, helper)
    browsers = LinePeer(["node", str(HERE / "pairing_browsers.mjs")], ROOT)
    stack.callback(browsers.close)
    started = browsers.line()
    assert isinstance(started, dict)
    for engine, reason in started["skipped"].items():
        print(
            f"pairing_addresses: {engine} did not start, so it does not "
            f"open the links ({reason}). Set PLAYWRIGHT_BROWSERS_PATH to "
            "the Playwright browsers to include it.",
            file=sys.stderr,
        )
    engines_label = ", ".join(started["engines"]) or "no browser"
    print(f"pairing_addresses: links opened in {engines_label}", file=sys.stderr)
    return Peers(gleam, links, browsers, helper)


peers = shared(start)


@settings(max_examples=hypothesis_profiles.cases(100))
@given(st.lists(address, min_size=1, max_size=40))
def test_an_accepted_web_address_gives_a_working_link(values: list[str]) -> None:
    gleam, links_peer, browsers = peers().gleam, peers().links, peers().browsers
    cases: list[object] = [{"value": v} for v in values]
    policy = gleam.call("pairing_addresses", "web_address", cases)
    accepted = gleam.call("pairing_addresses", "web_address_checked", cases)
    for value, allowed, chosen in zip(values, policy, accepted, strict=True):
        if allowed is None:
            assert chosen is None, value
        elif chosen is None:
            # Only the helper's IDNA check refuses what the policy allows.
            assert a_label_host(value), f"the daemon refuses {value!r}"
        else:
            assert chosen == allowed, value
    kept = [a for a in accepted if isinstance(a, str)]
    links = links_peer.call([{"web_url": a} for a in kept])
    for value, link in zip(kept, links, strict=True):
        assert "error" not in link, f"the daemon accepts {value!r}"
    if browsers is None or not kept:
        return
    opened = browsers.call(
        [
            {"link": link["link"], "page": value, "invitation": link["invitation"]}
            for value, link in zip(kept, links, strict=True)
        ]
    )
    for value, engines in zip(kept, opened, strict=True):
        for engine, reason in engines.items():
            assert reason is None, f"{engine} cannot open {value!r}"


@settings(max_examples=hypothesis_profiles.cases(100))
@given(st.lists(relay, min_size=1, max_size=20))
def test_the_helper_reads_an_accepted_relay_in_the_daemon_spelling(
    values: list[str],
) -> None:
    accepted = peers().gleam.call(
        "pairing_addresses", "relay_origin", [{"value": v} for v in values]
    )
    for value, origin in zip(values, accepted, strict=True):
        if origin is None:
            continue
        assert isinstance(origin, str)
        for given_ in (value, origin):
            run = subproc.run(
                [peers().helper, "relay", given_],
                capture_output=True,
                text=True,
                check=False,
            )
            if run.returncode == 65 and a_label_host(given_):
                continue
            assert run.returncode == 0, f"{given_!r}: {run.stderr}"
            assert run.stdout.strip() == origin, f"{given_!r} from {value!r}"


def test_the_helper_accepts_the_default_addresses() -> None:
    """A helper that refuses everything would pass the properties above
    only for want of an accepted case. The defaults come from the daemon,
    which is their only owner, so a changed default is checked too."""
    gleam = peers().gleam
    web_url, relay = gleam.call(
        "pairing_addresses", "default", [{"value": "web_url"}, {"value": "relay"}]
    )
    assert isinstance(web_url, str)
    assert isinstance(relay, str)
    for op, value in [("web_address_checked", web_url), ("relay_origin", relay)]:
        [accepted] = gleam.call("pairing_addresses", op, [{"value": value}])
        assert accepted == value
    run = subproc.run(
        [peers().helper, "relay", str(relay)],
        capture_output=True,
        text=True,
        check=False,
    )
    assert run.returncode == 0, run.stderr
    assert run.stdout.strip() == relay


def test_the_helper_accepts_every_candidate_relay() -> None:
    """The daemon saves whichever candidate the helper measures closest,
    in the daemon's spelling, and starts the helper on it. A candidate the
    helper reads differently would read as a relay move, and one it
    refuses would stop pairing."""
    gleam = peers().gleam
    [candidates] = gleam.call("pairing_addresses", "candidate_relays", [{}])
    [relay] = gleam.call("pairing_addresses", "default", [{"value": "relay"}])
    assert isinstance(candidates, list) and isinstance(relay, str)
    assert relay in candidates
    # Every candidate is checked, and each one that fails is reported.
    failures = []
    for candidate in map(str, candidates):
        [accepted] = gleam.call(
            "pairing_addresses", "relay_origin", [{"value": candidate}]
        )
        run = subproc.run(
            [peers().helper, "relay", candidate],
            capture_output=True,
            text=True,
            check=False,
        )
        if (accepted, run.returncode, run.stdout.strip()) != (candidate, 0, candidate):
            failures.append((candidate, accepted, run.returncode, run.stderr))
    assert failures == []
