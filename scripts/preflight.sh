#!/usr/bin/env bash
# 本地预检入口：与 CI 同口径的纯静态门禁 + 门禁自测。
# 命名刻意用 preflight 而非 check-*.sh：check-docs-facts.sh 会把 scripts/check-*.sh
# 计成门禁脚本数，新增 check-all.sh 会让「24 道门禁」的文档与 CI 断言失配。
# 用法：scripts/preflight.sh [--with-warnings] [--help]
#   --with-warnings  追加 check-warnings core/app（需要本机构建，冷启动约 +3 分钟）
# 不在本脚本内：swift build/test 与真实 CI 测试（口径见 scripts/run-swift-tests.sh）。
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

START0=$SECONDS
WITH_WARNINGS=0
for arg in "$@"; do
  case "$arg" in
    --with-warnings) WITH_WARNINGS=1 ;;
    -h|--help) sed -n '2,7p' "$0"; exit 0 ;;
    *) echo "preflight: 未知参数 ${arg}（--with-warnings | --help）" >&2; exit 2 ;;
  esac
done

# 本机没装 shellcheck 时，用 gitignored 的 .gather/shellcheck 兜底（CI 由 ubuntu-latest 预装）。
if ! command -v shellcheck >/dev/null 2>&1 && [ -x "$ROOT/.gather/shellcheck" ]; then
  export PATH="$ROOT/.gather:$PATH"
fi

run() {
  local name="$1"; shift
  local t0=$SECONDS
  local out
  if out=$("$@" 2>&1); then
    printf 'ok    %-26s %ss\n' "$name" "$((SECONDS - t0))"
  else
    printf 'FAIL  %-26s %ss\n' "$name" "$((SECONDS - t0))" >&2
    printf '%s\n' "$out" | tail -40 >&2
    echo "preflight: FAILED（${name}）；修完重跑，或 git push --no-verify 明确绕过（CI 仍会跑）" >&2
    exit 1
  fi
}

echo "== 静态门禁（CI Repository gates 同序）"
run no-legacy            ./scripts/check-no-legacy.sh
run cleanup-ratchet      ./scripts/check-cleanup-ratchet.sh
run layering             ./scripts/check-layering.sh
run domain-events        ./scripts/check-domain-events.sh
run domain-writes        ./scripts/check-domain-writes.sh
run duplicate-symbols    ./scripts/check-duplicate-symbols.sh --strict
run test-catalog         ./scripts/check-test-catalog.sh --strict
run preview-surface      ./scripts/check-preview-surface.sh --strict
run design-system        ./scripts/check-design-system.sh
run select-star          ./scripts/check-select-star.sh --strict
run protocol-surface     ./scripts/check-protocol-surface.sh --strict
run coded-errors         ./scripts/check-coded-errors.sh
run backlog-evidence     ./scripts/check-backlog-evidence.sh
run repo-hygiene         ./scripts/check-repo-hygiene.sh
run docs-facts           ./scripts/check-docs-facts.sh
run perf-ratchet         ./scripts/check-perf-ratchet.sh
run lock-order           ./scripts/check-lock-order.sh --strict
run import-graph         ./scripts/check-import-graph.sh --strict
run module-size          ./scripts/check-module-size.sh --strict
run concurrency-whitelist ./scripts/check-concurrency-whitelist.sh --strict
run layer-symbols        ./scripts/check-layer-symbols.sh --strict
run public-surface-app   ./scripts/check-public-surface-app.sh --strict
run port-row-surface     ./scripts/check-port-row-surface.sh --strict
run hook-syntax          bash -n .githooks/pre-push

echo "== 门禁自测（证明门禁被改坏时会红）"
run self-test:cleanup-ratchet       ./scripts/check-cleanup-ratchet.sh --self-test
run self-test:perf-ratchet          ./scripts/check-perf-ratchet.sh --self-test
run self-test:lock-order            ./scripts/check-lock-order.sh --self-test
run self-test:import-graph          ./scripts/check-import-graph.sh --self-test
run self-test:module-size           ./scripts/check-module-size.sh --self-test
run self-test:concurrency-whitelist ./scripts/check-concurrency-whitelist.sh --self-test
run self-test:layer-symbols         ./scripts/check-layer-symbols.sh --self-test
run self-test:public-surface-app    ./scripts/check-public-surface-app.sh --self-test
run self-test:port-row-surface      ./scripts/check-port-row-surface.sh --self-test
run self-test:layering              ./scripts/check-layering.sh --self-test
run self-test:domain-events         ./scripts/check-domain-events.sh --self-test
run self-test:coded-errors          ./scripts/check-coded-errors.sh --self-test
run self-test:test-catalog          ./scripts/check-test-catalog.sh --self-test
run self-test:design-system         ./scripts/check-design-system.sh --self-test
run self-test:release-bundle        ./scripts/verify-release-bundle.sh --self-test
run self-test:profile-tests         ./scripts/profile-tests.sh --self-test
run self-test:test-shard            ./scripts/test-shard.sh --self-test
run self-test:test-ram              python3 ./scripts/lib/test_ram.py --self-test
run self-test:test-runner           ./scripts/validation/test-runner.py
run self-test:sqlite-bench          python3 scripts/perf-sqlite-bench.py --rows 100 --repeats 1

if [ "$WITH_WARNINGS" = 1 ]; then
  echo "== Sources 告警（需要构建，-warnings-as-errors）"
  run warnings:core ./scripts/check-warnings.sh core
  run warnings:app  ./scripts/check-warnings.sh app
fi

echo "preflight: ALL OK（$((SECONDS - START0))s）"
