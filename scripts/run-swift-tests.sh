#!/usr/bin/env bash
# CI 测试段唯一入口（T3：原 ci.yml 两个逐字重复的 14 行 heredoc 归一到这里）：
# 固定串行（--no-parallel；TEST_PARALLEL=1 才换 --parallel）+ explicit-target-
# dependency-import-check error + 输出落盘 + 进程组看门狗 + 失败摘要；
# 本地 scripts/test.sh 复用同一套 env 口径。
#
# >>> usage
#   scripts/run-swift-tests.sh core|app [额外 swift test 参数]
#   TEST_TIMEOUT=1200  看门狗秒数（默认 1200）
#   TEST_LOG=<path>    测试输出日志；默认 mktemp，CI 有 $RUNNER_TEMP 时默认
#                      $RUNNER_TEMP/gather-<core|app>-tests.log（失败可上传）
#   TEST_EVENT_STREAM=<path>  有值时追加 swift test --event-stream-output-path
#                      （Swift Testing 事件流，供剖析/归档；默认不追加，行为不变）
#   TEST_PARALLEL=1    追加 --parallel（本地排障用；CI 不设，保持串行）
#   RUN_SWIFT_TESTS_DRY_RUN=1  只打印完整命令不执行（Linux 验证参数装配）
# <<< usage
set -euo pipefail

# test.sh 只加载此入口的批次执行函数。无日志/超时选项时继续直接输出，
# 指定选项时同一轮所有批次共用日志，首批截断旧内容，后续追加。
TEST_RUN_LOG=""
run_swift_batch() {
    local package="$1" arg timeout
    shift
    local -a cmd=(swift test --package-path "$package" --explicit-target-dependency-import-check error)
    # Swift Testing 6.2 会忽略带等号的过滤参数。两种写法统一传两个参数。
    for arg in "$@"; do
        case "$arg" in
            --filter=*|--skip=*) cmd+=("${arg%%=*}" "${arg#*=}") ;;
            *) cmd+=("$arg") ;;
        esac
    done
    timeout="${TEST_TIMEOUT:-}"
    if [ -n "$timeout" ] || [ -n "${TEST_LOG:-}" ]; then
        timeout="${timeout:-1200}"
        if [[ ! "$timeout" =~ ^[1-9][0-9]*$ ]] || ! [ "$timeout" -le 2147483647 ]; then
            echo "TEST_TIMEOUT 必须是正整数秒（当前 '$timeout'）" >&2
            exit 2
        fi
        # 只向启动器发送 alarm 会留下仍在写日志的子进程。
        cmd=(python3 "$ROOT/scripts/validation/test-watchdog.py" "$timeout" "${cmd[@]}")
    fi
    if [ "${RUN_SWIFT_TESTS_DRY_RUN:-0}" = "1" ]; then
        printf '%q ' "${cmd[@]}"
        printf '\n'
        return
    fi
    if [ -z "$timeout" ]; then
        "${cmd[@]}"
        return
    fi

    if [ -z "$TEST_RUN_LOG" ]; then
        TEST_RUN_LOG="${TEST_LOG:-}"
        if [ -z "$TEST_RUN_LOG" ]; then
            TEST_RUN_LOG="$(mktemp "${TMPDIR:-/tmp}/.gather-tests.XXXXXX")"
        fi
        : >"$TEST_RUN_LOG"
    else
        printf '\n===== %s =====\n' "${package##*/}" >>"$TEST_RUN_LOG"
    fi
    echo "== ${package##*/} tests（日志：${TEST_RUN_LOG}；看门狗：${timeout}s）"
    if ! "${cmd[@]}" >>"$TEST_RUN_LOG" 2>&1; then
        echo "::error::${package##*/} tests failed or timed out（日志：${TEST_RUN_LOG}）"
        echo "=== failures ==="
        grep -nE '✘|recorded an issue|^error:' "$TEST_RUN_LOG" | head -40 || true
        echo "=== tail ==="
        tail -120 "$TEST_RUN_LOG"
        exit 1
    fi
    tail -20 "$TEST_RUN_LOG"
    if [ "${GATHER_FULL_TESTS:-0}" = 1 ]; then
        grep -E '^(PERF |REAL_PHOTO )' "$TEST_RUN_LOG" || true
        if grep -E '^➜ (Test|Suite) .* skipped[.:]' "$TEST_RUN_LOG" ||
           ! grep -Eq 'Test run with [1-9][0-9]* tests? .*passed' "$TEST_RUN_LOG"; then
            echo "::error::全量验证出现跳过项或缺少测试成功汇总"
            exit 1
        fi
    fi
}

if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    return
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

usage() {
    # 标记行定界（>>> usage/<<< usage），不依赖固定 sed 行号。
    sed -n '/^# >>> usage$/,/^# <<< usage$/p' "$0" \
        | sed -e '1d' -e '$d' -e 's/^# //' -e 's/^#$//'
}

TARGET="${1:-}"
case "$TARGET" in
    core) PKG="$ROOT/desktop/native/gather-core" ;;
    app) PKG="$ROOT/desktop/native/gather-app" ;;
    -h|--help) usage; exit 0 ;;
    *)
        echo "run-swift-tests.sh: 未知目标 ${TARGET:-<空>}（core|app）" >&2
        usage >&2
        exit 2
        ;;
esac
# 目标之后的参数原样透传给 swift test。
if [ "$#" -gt 0 ]; then
    shift
fi

TEST_TIMEOUT="${TEST_TIMEOUT:-1200}"
if [ -z "${TEST_LOG:-}" ] && [ -n "${RUNNER_TEMP:-}" ]; then
    TEST_LOG="$RUNNER_TEMP/gather-${TARGET}-tests.log"
fi
if [ -n "${TEST_EVENT_STREAM:-}" ]; then
    set -- --event-stream-output-path "$TEST_EVENT_STREAM" "$@"
fi
if [ "${TEST_PARALLEL:-0}" = "1" ]; then
    run_swift_batch "$PKG" --parallel "$@"
else
    run_swift_batch "$PKG" --no-parallel "$@"
fi
