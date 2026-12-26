"""Redaction engine invariants that hold without the model runner.

The rules, the overlay, keep ranges, markers and offsets are checked with a
stand-in tagger; redaction_worker_test.py runs the real worker.
"""

import ast
import hashlib
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "python/runtime/services"))
from albedo_redaction import engine  # noqa: E402
from albedo_redaction.engine import Engine, EngineError, Keep  # noqa: E402
from albedo_redaction.shapes import Found  # noqa: E402

# Canonical syntax tree of trace_rules.py at the pinned upstream revision.
UPSTREAM_RULES = "55b5f8108074a637da9186f89042317ad0a34c6e77cedd20f263ef4871b9b13d"
MARKER = re.compile(r"\[REDACTED:([a-z_]+)#(\d+)\]")


def canonical(source: str) -> str:
    """A digest of the syntax tree that ignores formatting, comments and how
    imports are grouped, and is the same on every supported Python."""

    def walk(node: object) -> object:
        if isinstance(node, ast.AST):
            fields = tuple(
                (name, walk(value))
                for name, value in ast.iter_fields(node)
                if value is not None and value != []
            )
            return (type(node).__name__, fields)
        if isinstance(node, list):
            out = []
            for item in node:
                if isinstance(item, ast.Import):
                    out += [walk(ast.Import(names=[alias])) for alias in item.names]
                else:
                    out.append(walk(item))
            return tuple(out)
        return repr(node)

    return hashlib.sha256(repr(walk(ast.parse(source))).encode()).hexdigest()


class Names:
    """A stand-in tagger that tags "Alice" and "Bob" as people."""

    def windows(
        self, text: str, progress: engine.Progress | None = None
    ) -> list[Found]:
        found = [
            {"start": m.start(), "end": m.end(), "label": "PERSON"}
            for m in re.finditer(r"\b(?:Alice|Bob)\b", text)
        ]
        if progress:
            progress(len(text))
        return found


def outputs(clean: str, spans: tuple[engine.Span, ...]) -> list[tuple[str, str, str]]:
    return [(clean[s.start : s.end], s.category, s.source) for s in spans]


class VendoredRulesTest(unittest.TestCase):
    def test_vendored_rules_match_the_pinned_upstream_tree(self) -> None:
        source = (
            ROOT / "python/runtime/services/albedo_redaction/trace_rules.py"
        ).read_text()
        self.assertEqual(canonical(source), UPSTREAM_RULES)


class OverlayTest(unittest.TestCase):
    """Each gap the vendored rules leave is closed: the value is gone whole."""

    def assert_gone(self, text: str, value: str) -> str:
        clean, _ = Engine(None).redact(text)
        self.assertNotIn(value, clean)
        return clean

    def test_long_slot_value_is_redacted_whole(self) -> None:
        value = "A" * 150 + "B" * 150
        clean = self.assert_gone(f"API_TOKEN={value} next", "B" * 10)
        self.assertTrue(clean.endswith(" next"))

    def test_quoted_passphrase_is_redacted_whole(self) -> None:
        self.assert_gone('password: "correct horse battery staple"', "staple")
        self.assert_gone("secret = 'two words here'", "words")

    def test_escaped_quotes_inside_json_text(self) -> None:
        text = '{"args": "{\\"password\\": \\"correct horse battery\\"}"}'
        clean = self.assert_gone(text, "battery")
        self.assertIn('\\"password\\": \\"[REDACTED:', clean)

    def test_hyphenated_header_keys(self) -> None:
        self.assert_gone("X-Api-Key: 9f8e7d6c5b4a39281706f5e4d3c2b1a0", "9f8e7d6c")
        self.assert_gone("x-goog-api-key=AIzaFakeValue123456", "AIzaFake")

    def test_reference_pattern_is_narrow(self) -> None:
        self.assert_gone("password=abc(def123", "abc(def123")
        self.assert_gone("token=<s3cretvalue", "s3cretvalue")
        for reference in ('password=os.getenv("X")', "token=<your-token>"):
            clean, _spans = Engine(None).redact(reference)
            self.assertEqual(clean, reference)

    def test_email_addresses_without_the_model(self) -> None:
        self.assert_gone("mail ana.export@example.com today", "ana.export")
        self.assert_gone("from zoë+test@例え.jp", "zoë")
        for kept in ("brew python@3.15 and bun@1.4.4", "git@github.com:org/repo"):
            self.assertEqual(Engine(None).redact(kept)[0], kept)

    def test_user_directories_outside_ascii(self) -> None:
        self.assert_gone("/Users/José/proj", "Jos")
        clean = self.assert_gone("C:\\Users\\Ana Smith\\Desktop", "Ana")
        self.assertIn("Desktop", clean)


class EngineTest(unittest.TestCase):
    def test_markers_are_stable_for_one_engine(self) -> None:
        eng = Engine(Names())
        first, _ = eng.redact("ask Alice, then Bob")
        second, _ = eng.redact("Bob and Alice again")
        self.assertEqual(MARKER.findall(first), [("person", "1"), ("person", "2")])
        self.assertEqual(MARKER.findall(second), [("person", "2"), ("person", "1")])
        fresh, _ = Engine(Names()).redact("Bob")
        self.assertEqual(MARKER.findall(fresh), [("person", "1")])

    def test_output_spans_slice_markers_after_unicode(self) -> None:
        text = "😀 é\u0301 𝔘 Alice at 10.1.2.3 and Bob"
        clean, spans = Engine(Names()).redact(text)
        self.assertEqual(
            outputs(clean, spans),
            [
                ("[REDACTED:person#1]", "person", "model"),
                ("[REDACTED:ip_address#1]", "ip_address", "rule"),
                ("[REDACTED:person#2]", "person", "model"),
            ],
        )
        self.assertTrue(clean.startswith("😀 é\u0301 𝔘 "))

    def test_keep_ranges_are_copied_and_never_tagged_across(self) -> None:
        marker = "[REDACTED:known_secret#1]"
        text = f"postgres://app:{marker}@db.internal:5432/x and Alice"
        start = text.index(marker)
        keep = [Keep(start, start + len(marker), "known_secret")]
        clean, spans = Engine(Names()).redact(text, keep)
        self.assertIn(marker, clean)
        found = outputs(clean, spans)
        self.assertIn((marker, "known_secret", "keep"), found)
        self.assertNotIn("db.internal", clean)
        ends = [(s.start, s.end) for s in spans]
        self.assertEqual(ends, sorted(ends))
        self.assertTrue(all(a[1] <= b[0] for a, b in zip(ends, ends[1:], strict=False)))

    def test_keep_wins_over_the_veto(self) -> None:
        digest = "commit 0437917600640320706b4ae88726df7783434c87"
        clean, _ = Engine(None).redact(digest)
        self.assertEqual(clean, digest)
        start = digest.index("0437")
        clean, spans = Engine(None).redact(digest, [Keep(start, len(digest), "known")])
        self.assertEqual(outputs(clean, spans)[0][2], "keep")

    def test_public_shapes_stay(self) -> None:
        text = "deploy_key: ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKG9GL8IWKitR1Qoh"
        clean, _ = Engine(None).redact(text)
        self.assertIn("AAAAC3NzaC1lZDI1NTE5", clean)

    def test_opaque_base64_is_redacted(self) -> None:
        blob = (
            "gAAAAABoZ3QWZk9x3Lm2Qp8Rt1Vw4Xy7Za0Bc3De6Fg9Hj2Kl5"
            "Mn8Pq1Rs4Tu7Vw0Xy3Za6Bc9De2Fg5Hj8Kl1Mn4Pq7=="
        )
        clean, spans = Engine(None).redact(f"cipher {blob} end")
        self.assertNotIn(blob[:20], clean)
        self.assertEqual(spans[0].category, "opaque_blob")

    def test_invalid_input_fails_by_code_alone(self) -> None:
        eng = Engine(None)
        for text, keep in [
            ("lone \ud800 surrogate", []),
            ("abcdef", [Keep(2, 4, "k"), Keep(3, 5, "k")]),
            ("abc", [Keep(1, 9, "k")]),
        ]:
            with self.assertRaises(EngineError) as caught:
                eng.redact(text, keep)
            self.assertEqual(str(caught.exception), "invalid_request")
            self.assertIsNone(caught.exception.__cause__)

    def test_empty_text(self) -> None:
        self.assertEqual(Engine(Names()).redact(""), ("", ()))


class SpansFromTest(unittest.TestCase):
    def test_secret_widens_to_the_whole_token(self) -> None:
        text = 'key="sk_live_abc123" next'
        token = text.index("abc")
        tags = [engine.TAGS.index("B-SECRET_TOKEN")]
        spans = engine.spans_from(tags, [(token, token + 3)], text)
        self.assertEqual(text[spans[0]["start"] : spans[0]["end"]], "sk_live_abc123")

    def test_specials_and_outside_tags_are_skipped(self) -> None:
        text = "Alice Smith"
        b, i = engine.TAGS.index("B-PERSON"), engine.TAGS.index("I-PERSON")
        spans = engine.spans_from([b, b, i, 0], [(0, 0), (0, 5), (5, 11), (0, 0)], text)
        self.assertEqual([(s["start"], s["end"]) for s in spans], [(0, 11)])


if __name__ == "__main__":
    unittest.main()
