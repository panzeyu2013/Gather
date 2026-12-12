#!/usr/bin/env bash
# P3-5：Sources 严格告警门禁。
# 只构建 Sources（lib/exec）；测试 target 的告警不在此门禁内。
# 用法：./scripts/check-warnings.sh [core|app|all]（默认 all）
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

TARGET="${1:-all}"
case "$TARGET" in
    core|app|all) ;;
    *) echo "check-warnings: 未知目标 ${TARGET}（core|app|all）" >&2; exit 2 ;;
esac

# 两个 Package.swift 对非测试 target 启用 .treatAllWarnings(as: .error)。
# CI 的 swift test 也设置同一环境变量，生成相同的 Sources 构建计划。
source "$ROOT/scripts/lib/swift-test-env.sh"
export GATHER_STRICT_SOURCES=1
for package in core app; do
    if [ "$TARGET" = "$package" ] || [ "$TARGET" = all ]; then
        echo "== gather-${package}：Sources -warnings-as-errors"
        swift build --package-path "desktop/native/gather-$package" --disable-sandbox \
            --explicit-target-dependency-import-check error
    fi
done

echo "check-warnings: PASS"
