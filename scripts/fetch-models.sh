#!/usr/bin/env bash
# Fetches the optional MixFixer CoreML model from Hugging Face (no Git LFS required)
# and compiles it into Resources/MixFixer_ced_mini_44k.mlmodelc for local ./build.sh.
#
# Override defaults via environment variables:
#   HF_REPO="12ohan/mixfixer-ane-eq"
#   HF_SUBDIR="coreml/MixFixer_ced_mini_44k.mlpackage"
#   OUT_DIR="Resources/MixFixer_ced_mini_44k.mlmodelc"
set -euo pipefail

cd "$(dirname "$0")/.."

HF_REPO="${HF_REPO:-12ohan/mixfixer-ane-eq}"
HF_SUBDIR="${HF_SUBDIR:-coreml/MixFixer_ced_mini_44k.mlpackage}"
OUT_DIR="${OUT_DIR:-Resources/MixFixer_ced_mini_44k.mlmodelc}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/poise-models.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "Fetching $HF_SUBDIR from Hugging Face repo $HF_REPO..."

if command -v hf >/dev/null 2>&1; then
    hf download "$HF_REPO" \
        --include "${HF_SUBDIR}/**" \
        --local-dir "$TMP_DIR"
elif python3 -c "import huggingface_hub" >/dev/null 2>&1; then
    HF_REPO="$HF_REPO" HF_SUBDIR="$HF_SUBDIR" TMP_DIR="$TMP_DIR" python3 - <<'PY'
import os
from huggingface_hub import snapshot_download

snapshot_download(
    repo_id=os.environ["HF_REPO"],
    allow_patterns=[os.environ["HF_SUBDIR"] + "/**"],
    local_dir=os.environ["TMP_DIR"],
)
PY
else
    echo "Error: neither 'hf' CLI nor Python 'huggingface_hub' is available." >&2
    echo "Install one of them (e.g. 'pip install huggingface_hub' or 'brew install huggingface-cli') and re-run." >&2
    exit 1
fi

SRC_PKG="$TMP_DIR/$HF_SUBDIR"
if [[ ! -d "$SRC_PKG" ]]; then
    echo "Error: expected downloaded package at $SRC_PKG" >&2
    exit 1
fi

mkdir -p "$(dirname "$OUT_DIR")"
rm -rf "$OUT_DIR"
echo "Compiling $SRC_PKG -> $OUT_DIR ..."
xcrun coremlcompiler compile "$SRC_PKG" "$(dirname "$OUT_DIR")"

# coremlcompiler names the output directory after the .mlpackage stem.
COMPILED="$(dirname "$OUT_DIR")/$(basename "${HF_SUBDIR%.mlpackage}").mlmodelc"
if [[ "$COMPILED" != "$OUT_DIR" && -d "$COMPILED" ]]; then
    mv "$COMPILED" "$OUT_DIR"
fi

if [[ ! -d "$OUT_DIR" ]]; then
    echo "Error: compilation did not produce $OUT_DIR" >&2
    exit 1
fi

echo "Done! Compiled model installed at: $OUT_DIR"
du -sh "$OUT_DIR"
