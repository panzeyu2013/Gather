#!/usr/bin/env bash
# 直接运行 Core 的写回验收，沿用 test.sh 的临时卷、看门狗和空批次检查。
# 用法 ./scripts/validation/run-v1-fixtures.sh [fixtures-dir]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fixtures="${1:-$ROOT/.build/validation/fixtures-matrix}"
if [[ ! -d "$fixtures" ]]; then
    echo "fixtures dir not found: $fixtures（先跑 fixtures.py generate --matrix）" >&2
    exit 2
fi
GATHER_VALIDATION_FIXTURES="$(cd "$fixtures" && pwd -P)"
export GATHER_VALIDATION_FIXTURES GATHER_FULL_TESTS=1
command=("$ROOT/scripts/test.sh" core --filter V1FixtureRoundTripTests)
if [[ "${RUN_SWIFT_TESTS_DRY_RUN:-0}" == 1 ]]; then
    exec "${command[@]}"
fi

# 各次验收独立检查日志，最后完成的一次原子发布到约定位置。
logs="${GATHER_VALIDATION_OUT:-$ROOT/.build/validation}/logs"
mkdir -p "$logs"
log="$(cd "$logs" && pwd -P)/v1-fixtures-roundtrip.log"
batch="$(mktemp "$log.XXXXXX")"
rc=0
TEST_LOG="$batch" "${command[@]}" || rc=$?
if [[ "$rc" == 0 ]] && ! grep -Fxq 'GATHER_V1_MATRIX files=100' "$batch"; then
    echo "error: JPEG matrix did not complete all 100 files" | tee -a "$batch" >&2
    rc=1
fi
echo "EXIT:$rc" >> "$batch"
mv -f "$batch" "$log"
echo "log: $log"
exit "$rc"
