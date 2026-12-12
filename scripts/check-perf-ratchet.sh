#!/usr/bin/env bash
# Swift 源码的性能反模式计数基线。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 "$ROOT/scripts/lib/swift-ratchets.py" "perf" "$@"
