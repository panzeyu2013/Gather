# shellcheck shell=bash
# Shared Swift test cache paths. The RAM supervisor owns disposable scratch.
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$ROOT/.build/clang-module-cache}"
export GATHER_MODEL_CACHE_DIR="${GATHER_MODEL_CACHE_DIR:-$ROOT/.build/gather-model-cache}"
mkdir -p "$CLANG_MODULE_CACHE_PATH"
