"""Offline optional worker. stdin/stdout are private to one library process."""
import base64
import hashlib
import json
import os
from math import isqrt
import sys
from pathlib import Path

import numpy as np
import onnxruntime as ort
from tokenizers import Tokenizer

def cpu_threads():
    # Respect both cpusets and runtime CPU quotas. Leave room for page
    # rendering, OCR and the service, even on an unconstrained host.
    try:
        cores = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cores = os.cpu_count() or 1
    try:
        quota, period = Path('/sys/fs/cgroup/cpu.max').read_text().split()
    except OSError:
        try:
            root = Path('/sys/fs/cgroup/cpu')
            quota, period = ((root / ('cpu.cfs_' + name + '_us')).read_text()
                             for name in ('quota', 'period'))
        except OSError:
            return isqrt(max(1, cores))
    if quota != 'max' and int(quota) > 0 and int(period) > 0:
        cores = min(cores, int(quota) // int(period))
    return isqrt(max(1, cores))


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
options.intra_op_num_threads = cpu_threads()
options.inter_op_num_threads = 1
session = ort.InferenceSession(str(Path(root) / "model.onnx"), sess_options=options,
                               providers=["CPUExecutionProvider"])


def encode(text, query=False, progress=False):
    if model == "e5":
        prefix = "query: " if query else "passage: "
    else:
        prefix = "为这个句子生成表示以用于检索相关文章：" if query else ""
    tokens = tokenizer.encode(prefix + text).ids
    header = len(tokenizer.encode(prefix.rstrip()).ids) - 1
    step = 511 - header
    total = None
    for pos in range(header, len(tokens) - 1, step):
        ids = np.asarray([tokens[:header] + tokens[pos:min(pos+step, len(tokens)-1)]
                          + tokens[-1:]], dtype=np.int64)
        tensors = {"input_ids": ids, "attention_mask": np.ones_like(ids),
                   "token_type_ids": np.zeros_like(ids)}
        hidden = session.run(["last_hidden_state"],
                             {x.name: tensors[x.name] for x in session.get_inputs()})[0][0]
        part = hidden.mean(axis=0, dtype=np.float64) if model == "e5" else hidden[0].astype(np.float64)
        if total is None:
            total = part
        else:
            total += part
        if progress:
            # No text or vector leaves the process in progress messages.
            print("progress", flush=True)
    if total is None:
        raise ValueError("No tokens")
    norm = np.linalg.norm(total)
    if not norm or not np.isfinite(norm):
        raise ValueError("Invalid output")
    return total / norm


# No text, matrix or query is cached between requests.
for line in sys.stdin:
    try:
        request = json.loads(line)
        result = [base64.b64encode(encode(text, request["asQuery"], request.get("progress", False)).astype("<f4")).decode("ascii")
                  for text in request["encode"]]
        print(json.dumps(result), flush=True)
    except Exception:
        print("null", flush=True)
    finally:
        request = result = None
        del line
