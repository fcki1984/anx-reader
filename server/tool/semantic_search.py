"""Offline optional worker. stdin/stdout are private to one library process."""
import hashlib
import json
import sys
from pathlib import Path

import numpy as np
import onnxruntime as ort
from tokenizers import Tokenizer

# Pin the exact same files as LocalModel on Android and Windows.
MODELS = {
    "bge": ("15b717c382bcb518ba457b93ea6850ede7f4f1cd8937454aa06972366cd19bcc",
            "48cea5d44424912a6fd1ea647bf4fe50b55ab8b1e5879c3275f80e339e8fae26"),
    "e5": ("f80102d3f2a1229f387d3c81909990d8945513e347b0eab049f7de3c6f98c193",
           "0b44a9d7b51c3c62626640cda0e2c2f70fdacdc25bbbd68038369d14ebdf4c39"),
}
model, root = sys.argv[1:]
for name, digest in zip(("model.onnx", "tokenizer.json"), MODELS[model]):
    with (Path(root) / name).open("rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != digest:
            raise ValueError("Unexpected local model")

tokenizer = Tokenizer.from_file(str(Path(root) / "tokenizer.json"))
tokenizer.no_truncation()
tokenizer.no_padding()
options = ort.SessionOptions()
options.intra_op_num_threads = 2
options.inter_op_num_threads = 1
session = ort.InferenceSession(str(Path(root) / "model.onnx"), sess_options=options,
                               providers=["CPUExecutionProvider"])


def encode(text, query=False):
    if model == "e5":
        prefix = "query: " if query else "passage: "
    else:
        prefix = "为这个句子生成表示以用于检索相关文章：" if query else ""
    tokens = tokenizer.encode(prefix + text).ids
    header = len(tokenizer.encode(prefix.rstrip()).ids) - 1
    step = 511 - header
    vectors = []
    for pos in range(header, len(tokens) - 1, step):
        ids = np.asarray([tokens[:header] + tokens[pos:min(pos+step, len(tokens)-1)]
                          + tokens[-1:]], dtype=np.int64)
        tensors = {"input_ids": ids, "attention_mask": np.ones_like(ids),
                   "token_type_ids": np.zeros_like(ids)}
        hidden = session.run(["last_hidden_state"],
                             {x.name: tensors[x.name] for x in session.get_inputs()})[0][0]
        vectors.append(hidden.mean(axis=0) if model == "e5" else hidden[0])
    total = np.sum(vectors, axis=0)
    norm = np.linalg.norm(total)
    if not norm or not np.isfinite(norm):
        raise ValueError("Invalid output")
    return total / norm


# Retain vectors for the current book only. No raw text, chat or persistent index.
def rank(request, previous, matrix):
    key = request["identity"]
    if key != previous:
        matrix = np.stack([encode(s) for s in request["passages"]])
    scores = matrix @ encode(request["query"], query=True)
    order = np.argsort(-scores, kind="stable")[:10]
    return key, matrix, order.tolist()


previous, matrix = None, None
for line in sys.stdin:
    try:
        previous, matrix, hits = rank(json.loads(line), previous, matrix)
        print(json.dumps(hits), flush=True)
    except Exception:
        print("null", flush=True)
    finally:
        del line
