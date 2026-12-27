"""Contract generation must protect handwritten code and reject drift in CI."""

from pathlib import Path

import pytest

from checks import generate
from checks.codegen import replace_section, webhooks


def test_check_reports_drift_without_rewriting_input(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr(generate, "ROOT", tmp_path)
    path = tmp_path / "table.md"
    path.write_text("before\n")
    outputs = {path: "after\n"}
    assert generate.update(outputs, check=True) == 1
    assert path.read_text() == "before\n"
    assert generate.update(outputs, check=False) == 0
    assert generate.update(outputs, check=True) == 0


def test_section_replacement_refuses_ambiguous_boundaries() -> None:
    begin = "  // BEGIN GENERATED requests\n"
    end = "  // END GENERATED requests\n"
    for text in (begin, end, end + begin, begin + begin + end, begin + end + end):
        with pytest.raises(ValueError):
            replace_section(text, "requests", "replacement")


def test_webhook_signature_owns_both_payload_and_decoder(tmp_path: Path) -> None:
    path = tmp_path / webhooks.BINDING
    path.parent.mkdir(parents=True)
    path.write_text(
        "class Webhooks:\n"
        "    async def probe(self, *, nonce: int) -> Hook:\n"
        "        # generated\n"
        "        ...\n"
    )
    outputs = webhooks.outputs(tmp_path)
    assert '"webhooks.probe", {"nonce": nonce}' in outputs[path]
    gleam = outputs[tmp_path / webhooks.REQUEST]
    assert 'decode.field("nonce", decode.int)' in gleam
    assert 'rpc.args(args, ["nonce"]' in gleam
    # A generator must not overwrite a handwritten implementation.
    path.write_text(path.read_text().replace("# generated\n        ...", "return hook"))
    with pytest.raises(ValueError, match="missing # generated"):
        webhooks.outputs(tmp_path)
