#!/usr/bin/env bash
# CI 测试段唯一入口（T3：原 ci.yml 两个逐字重复的 14 行 heredoc 归一到这里）：
# 固定串行（--no-parallel；TEST_PARALLEL=1 才换 --parallel）+ explicit-target-
# dependency-import-check error + 输出落盘 + 进程组看门狗 + 失败摘要；
# 本地 scripts/test.sh 复用同一套 env 口径。
#
# >>> usage
#   scripts/run-swift-tests.sh core|app [额外 swift test 参数]
#   TEST_TIMEOUT=1200  看门狗秒数（默认 1200）
#   TEST_LOG=<path>    显式保存完整日志。启用内存卷时，默认只将失败日志复制到
#                      CI 的 $RUNNER_TEMP 或本地的 .gather/test-logs/
#   TEST_EVENT_STREAM=<path>  有值时追加 swift test --event-stream-output-path
#                      （Swift Testing 事件流，供剖析/归档；默认不追加，行为不变）
#   TEST_PARALLEL=1    追加 --parallel（本地排障用；CI 不设，保持串行）
#   RUN_SWIFT_TESTS_DRY_RUN=1  只打印完整命令不执行（Linux 验证参数装配）
#   GATHER_TEST_RAM=0  关闭默认内存卷（默认整轮跑在一次性 APFS 内存盘里）
# <<< usage
set -euo pipefail

# test.sh 只加载此入口的批次执行函数。无日志/超时选项时继续直接输出，
# 指定选项时同一轮所有批次共用日志，首批截断旧内容，后续追加。
TEST_RUN_LOG=""
# 只校验本批次的输出。已实时显示整批输出时，无需重印基准和跳过项。
check_full_batch() {
    awk -v details="$1" '
        /^➜ (Test|Suite) .* skipped[.:]/ { skipped = 1; if (details) print }
        /Test run with [1-9][0-9]* tests? .*passed/ { passed = 1 }
        details && /^(PERF |REAL_PHOTO )/ { print }
        END {
            if (skipped || !passed) {
                print "::error::全量验证出现跳过项或缺少测试成功汇总"
                exit 1
            }
        }
    '
}

# awk 直接从管道读时可能缓冲进度。tee 即时转发，成功后再校验；
# 子 shell 的清理不覆盖外层并行包的 EXIT 处理。
run_full_batch_live() (
    local output
    output="$(mktemp "${TMPDIR:-/tmp}/.gather-tests.XXXXXX")"
    trap 'rm -f "$output"' EXIT
    "$@" 2>&1 | tee "$output" && check_full_batch 0 <"$output"
)

run_swift_batch() {
    local package="$1" arg timeout start wall test_s build prior_bytes=0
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
        if [ "${GATHER_FULL_TESTS:-0}" = 1 ]; then
            run_full_batch_live "${cmd[@]}"
        else
            "${cmd[@]}"
        fi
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
        # 同一文件追加多批时，前一批的摘要不能掩盖本批零测试或缺失的摘要。
        prior_bytes="$(wc -c <"$TEST_RUN_LOG")"
    fi
    local -a batch_log=(tail -c "+$((prior_bytes + 1))" "$TEST_RUN_LOG")
    echo "== ${package##*/} tests（日志：${TEST_RUN_LOG}；看门狗：${timeout}s）"
    start=$SECONDS
    if ! "${cmd[@]}" >>"$TEST_RUN_LOG" 2>&1; then
        echo "::error::${package##*/} tests failed or timed out（日志：${TEST_RUN_LOG}）"
        echo "=== failures ==="
        "${batch_log[@]}" | grep -nE '✘|recorded an issue|^error:' | head -40 || true
        echo "=== tail ==="
        "${batch_log[@]}" | tail -120
        exit 1
    fi
    # CI 每包只执行一个批次，wall 减去最后一条测试汇总的耗时可估算构建段。
    if [ "${BASH_SOURCE[0]}" = "$0" ]; then
        wall=$((SECONDS - start))
        test_s="$(grep -oE 'after [0-9.]+ seconds' "$TEST_RUN_LOG" | tail -1 | awk '{print $2}' || true)"
        build=$wall
        if [ -n "$test_s" ]; then build=$((wall - ${test_s%%.*})); fi
        [ "$build" -lt 0 ] && build=0
        # Swift 按编译单元重复输出诊断。按完整位置和消息去重，忽略源代码下方的重复提示。
        awk -v summary="== ${package##*/} 摘要：wall=${wall}s test=${test_s:-?}s build=${build}s" '
            /(^|: )warning: / && !seen[$0]++ {
                if (++count <= 20) first[count] = $0
            }
            END {
                print summary " warnings=" (count + 0)
                for (i = 1; i <= count && i <= 20; i++) print first[i]
            }
        ' "$TEST_RUN_LOG"
    fi
    "${batch_log[@]}" | tail -20
    if [ "${GATHER_FULL_TESTS:-0}" = 1 ]; then
        "${batch_log[@]}" | check_full_batch 1
    fi
}

if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    return
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 默认把本轮运行的一次性写入面搬进一次性内存卷（与 scripts/test.sh 同口径；参考 dsh-chamber）。
# --help / 只装配命令（RUN_SWIFT_TESTS_DRY_RUN=1）不建卷；GATHER_TEST_RAM=0 回退真实 $TMPDIR。
if [ "${GATHER_TEST_RAM_INHERITED:-0}" != "1" ] && [ "${GATHER_TEST_RAM:-1}" != "0" ] \
    && [ "${RUN_SWIFT_TESTS_DRY_RUN:-0}" != "1" ] \
    && [ "${1:-}" != "-h" ] && [ "${1:-}" != "--help" ]; then
    exec python3 "$ROOT/scripts/lib/test_ram.py" "$0" "$@"
fi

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
if [ "${RUN_SWIFT_TESTS_DRY_RUN:-0}" != "1" ]; then
    source "$ROOT/scripts/lib/swift-test-env.sh"
    if [ -z "${TEST_LOG:-}" ] && [ -n "${GATHER_TEST_RAM_ROOT:-}" ]; then
        # 一并保留全量校验失败（跳过 / 缺少汇总）时的现场。
        preserve_failure_log() {
            local status=$? dest
            if [ "$status" -ne 0 ] && [ -f "$TEST_RUN_LOG" ]; then
                dest="${RUNNER_TEMP:-$ROOT/.gather/test-logs}/gather-${TARGET}-tests.log"
                if [ -z "${RUNNER_TEMP:-}" ]; then dest="${dest%.log}-$$.log"; fi
                if mkdir -p "$(dirname "$dest")" && cp "$TEST_RUN_LOG" "$dest"; then
                    echo "失败日志：$dest"
                else
                    echo "无法保留失败日志：$dest" >&2
                fi
            fi
        }
        trap preserve_failure_log EXIT
    elif [ -z "${TEST_LOG:-}" ] && [ -n "${RUNNER_TEMP:-}" ]; then
        TEST_LOG="$RUNNER_TEMP/gather-${TARGET}-tests.log"
    fi
fi
if [ -n "${TEST_EVENT_STREAM:-}" ]; then
    set -- --event-stream-output-path "$TEST_EVENT_STREAM" "$@"
fi
if [ "${TEST_PARALLEL:-0}" = "1" ]; then
    run_swift_batch "$PKG" --parallel "$@"
else
    run_swift_batch "$PKG" --no-parallel "$@"
fi
