"""Write the model fixtures beside this file.

Run it with a Python that has onnx and numpy, then run `nix fmt`.

Each model looks its token ids up in a table, so the vocabulary below decides
every answer.
"""

import json
from pathlib import Path

import numpy as np
import onnx
from onnx import TensorProto, helper, numpy_helper

OUT = Path(__file__).resolve().parent
LABELS = 3
# Each word's label. Everything else, including <unk>, has label 0.
VOCAB = {"<bos>": 0, "<eos>": 0, "<unk>": 0, "alice": 1, "josé": 1, "smith": 2}


def save(name: str, nodes: list, shape: list) -> None:
    table = np.eye(LABELS, dtype=np.float32)[list(VOCAB.values())]
    ids = ["input_ids", "attention_mask"]
    graph = helper.make_graph(
        nodes,
        name,
        [
            helper.make_tensor_value_info(i, TensorProto.INT64, ["batch", "tokens"])
            for i in ids
        ],
        [helper.make_tensor_value_info("logits", TensorProto.FLOAT, shape)],
        [
            numpy_helper.from_array(table, "table"),
            numpy_helper.from_array(np.array([1], dtype=np.int64), "axis"),
        ],
    )
    model = helper.make_model(graph, opset_imports=[helper.make_opsetid("", 18)])
    model.ir_version = 8
    onnx.checker.check_model(model)
    onnx.save(model, OUT / f"{name}.onnx")


def tokenizer() -> dict:
    words = {word: i for i, word in enumerate(VOCAB)}
    special = {
        word: {"id": word, "ids": [words[word]], "tokens": [word]}
        for word in ("<bos>", "<eos>")
    }
    first, last = ({"SpecialToken": {"id": w, "type_id": 0}} for w in special)
    text = {"Sequence": {"id": "A", "type_id": 0}}
    return {
        "version": "1.0",
        "truncation": None,
        "padding": None,
        "added_tokens": [],
        "normalizer": {"type": "Lowercase"},
        "pre_tokenizer": {"type": "Whitespace"},
        "post_processor": {
            "type": "TemplateProcessing",
            "single": [first, text, last],
            "pair": [text, {"Sequence": {"id": "B", "type_id": 1}}],
            "special_tokens": special,
        },
        "decoder": None,
        "model": {"type": "WordLevel", "vocab": words, "unk_token": "<unk>"},
    }


gather = helper.make_node("Gather", ["table", "input_ids"], ["found"], axis=0)
copy = helper.make_node("Identity", ["found"], ["logits"])
total = helper.make_node("ReduceSum", ["found", "axis"], ["logits"], keepdims=0)
save("tokens", [gather, copy], ["batch", "tokens", LABELS])
save("scores", [gather, total], ["batch", LABELS])
(OUT / "tokenizer.json").write_text(
    json.dumps(tokenizer(), indent=2, ensure_ascii=False) + "\n"
)
