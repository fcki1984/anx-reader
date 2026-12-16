#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/../../.."
fixture=test/fixtures/embedding_bench
cache=${E5_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/anx-e5-bench}
mkdir -p "$cache"
cache=$(realpath "$cache")

# Fetching is opt-in. The benchmark itself only reads verified local files.
artifact() {
  local model=$1 revision=$2 remote=$3 file=$4 digest=$5
  local target="$cache/$model/$file"
  if [[ ! -f $target && $fetch == yes ]]; then
    mkdir -p "$cache/$model"
    curl -fsSL --retry 2 --max-time 600 -o "$target.part" \
      "https://huggingface.co/Xenova/multilingual-e5-$model/resolve/$revision/$remote"
    echo "$digest  $target.part" | sha256sum --check
    mv "$target.part" "$target"
  fi
  echo "$digest  $target" | sha256sum --check
}

fetch=no
if [[ ${1:-} == --fetch ]]; then fetch=yes; fi
small=761b726dd34fb83930e26aab4e9ac3899aa1fa78
base=1ec9243030a27d1a115d5c340572074c125b58b2
artifact small "$small" onnx/model_quantized.onnx model.onnx f80102d3f2a1229f387d3c81909990d8945513e347b0eab049f7de3c6f98c193
artifact small "$small" tokenizer.json tokenizer.json 0b44a9d7b51c3c62626640cda0e2c2f70fdacdc25bbbd68038369d14ebdf4c39
artifact base "$base" onnx/model_quantized.onnx model.onnx df7a9a29309e3ad491e1783adf8baee710262cc06079c7cbab63c630277fac94
artifact base "$base" tokenizer.json tokenizer.json 62c24cdc13d4c9952d63718d6c9fa4c287974249e16b7ade6d5a85e7bbb75626
if [[ $fetch == yes ]]; then exit 0; fi

export LD_LIBRARY_PATH="${PUB_CACHE:-$HOME/.pub-cache}/hosted/pub.dev/onnxruntime_v2-1.23.2+2/linux${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
results=$(mktemp -d "$cache/runs.XXXXXXXX")
echo "Results in $results"
for run in 1 2 3; do
  for size in small base; do
    E5_DIR="$cache/$size" E5_SIZE="$size" E5_OUTPUT="$results/$size-$run.json" \
      flutter test --no-pub -j1 -r expanded "$fixture/compare.dart"
  done
done
python3 - "$results" <<'PY'
import json
import pathlib
import statistics
import sys

root = pathlib.Path(sys.argv[1])
report = {}
for size in ("small", "base"):
    runs = [json.loads(p.read_text()) for p in sorted(root.glob(size + "-*.json"))]
    metrics = [k for k in runs[0] if k.endswith(("_us", "_rss_bytes"))]
    stable = {k: v for k, v in runs[0].items() if k not in metrics}
    if not all(all(r[k] == v for k, v in stable.items()) for r in runs):
        raise SystemExit("Ranking or configuration differed across runs")
    report[size] = {**stable,
                    "runs": [{k: r[k] for k in metrics} for r in runs],
                    "median": {k: statistics.median(r[k] for r in runs) for k in metrics}}
output = json.dumps(report, indent=2) + "\n"
(root / "results.json").write_text(output)
print(output)
PY
