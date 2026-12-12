#!/usr/bin/env bash
# Swift 源码和测试的清理计数基线。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 "$ROOT/scripts/lib/swift-ratchets.py" "cleanup" "$@"
