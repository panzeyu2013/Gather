#!/usr/bin/env bash
# 统一测试入口（本地与 CI 同口径；CI 单包走 scripts/run-swift-tests.sh）。
# 分层：core 多数用例 hermetic 并行；Logger/TraceLogging/LogFileSink/ReadPool
# 改进程级 GatherLogger/慢事务阈值，自动扫描后单独串行第二遍（--skip-build 复用）。
# app 并行稳定（2026-10-29 SIGSEGV 已修）；CI 固定串行 + 1200s 看门狗。
# TEST_TIMEOUT/TEST_LOG 有值时本地也走同款 perl alarm + 日志 + 失败摘要。
#
# >>> usage
#   ./scripts/test.sh core|app|all [额外 swift test 参数]
#   ./scripts/test.sh --clean-temp [--apply]   # 统计/清理 >1 天测试残留
#   SWIFT_TEST_FLAGS="--disable-sandbox" ./scripts/test.sh core
#   TEST_TIMEOUT=1200 TEST_LOG=/tmp/g.log ./scripts/test.sh --no-parallel app
#   GATHER_TEST_RAM=0 关闭默认内存卷（默认整轮跑在一次性 APFS 内存盘里，见 docs/DEVELOPMENT.md）
#   GATHER_TEST_SERIAL_PACKAGES=1 ./scripts/test.sh all   # 退回 core→app 串行（默认两包并行）
# <<< usage
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CORE="$ROOT/desktop/native/gather-core"
APP="$ROOT/desktop/native/gather-app"
# 默认把本轮运行的一次性写入面（$TMPDIR / CLANG module cache / 模型编译缓存）搬进一次性内存卷，
# 避免 SSD 写放大（参考 dsh-chamber 的 scripts/lib/test-ram.mjs）。--clean-temp / --help 只做清理
# 或打印，不建卷；GATHER_TEST_RAM=0 让整轮回退真实 $TMPDIR。构建产物默认仍留磁盘（增量构建）。
if [ "${GATHER_TEST_RAM_INHERITED:-0}" != "1" ] && [ "${GATHER_TEST_RAM:-1}" != "0" ]; then
    case " $* " in
        *" --clean-temp "*|*" -h "*|*" --help "*) ;;
        *) exec python3 "$ROOT/scripts/lib/test_ram.py" "$0" "$@" ;;
    esac
fi
# 模型编译缓存：默认位置是 ~/Library/Caches（沙箱/CI 里可能只读，也不该让测试污染
# 用户缓存），这里落到仓库 .build/（跨运行复用，同一份权重只编译一次）。故意不注入
# 内存卷：CoreML 编译会把 ~37 MB e5rt 图缓存写到 ~/Library/Caches/swiftpm-testing-helper
# （卷外），卷内缓存每轮冷 = 每轮重编译 + 37 MB 盘写；固定 .build 后只写一次。
export GATHER_MODEL_CACHE_DIR="${GATHER_MODEL_CACHE_DIR:-$ROOT/.build/gather-model-cache}"
# SWIFT_TEST_FLAGS 是「按空白拆分」的一组默认 flag（不是单个带空格参数）：
# read -a 只做 IFS 拆分不做 glob；多行先归一为空格；set -u 下必须给默认值，
# 否则不带该变量的文档化入口会直接 unbound variable（T1）。
_normalized_flags="${SWIFT_TEST_FLAGS:-}"
_normalized_flags="${_normalized_flags//$'\n'/ }"
IFS=$' \t\n' read -r -a FLAGS <<< "$_normalized_flags"

usage() {
    # 标记行定界（>>> usage/<<< usage），不依赖固定 sed 行号（T15）。
    sed -n '/^# >>> usage$/,/^# <<< usage$/p' "$0" \
        | sed -e '1d' -e '$d' -e 's/^# //' -e 's/^#$//'
}

# --clean-temp：统计/清理两个 temp root 里 >1 天的 Gather 残留（原
# scripts/clean-test-temp.sh 已并入，T11）。只统计除非 --apply；gather-models-*
# 是历史下载器残留（ModelInstaller 已于 2026-11-23 删除，仅保留清理规则），不动；CoreML 不认 $TMPDIR，
# 始终写 DARWIN_USER_TEMP_DIR，所以两个 root 都要看。
clean_temp_summary() {
    local label="$1" root="$2" count size
    if [ ! -d "$root" ]; then
        echo "  $label: 0 项 / 0 MB"
        return 0
    fi
    count="$(find "$root" -maxdepth 1 \( -name 'gather-*' -o -name 'SFace_*' \) \
        ! -name 'gather-models-*' -mmin +1440 2>/dev/null | wc -l | tr -d ' ')"
    if [ "$count" -eq 0 ]; then
        echo "  $label: 0 项 / 0 MB"
        return 0
    fi
    size="$(find "$root" -maxdepth 1 \( -name 'gather-*' -o -name 'SFace_*' \) \
        ! -name 'gather-models-*' -mmin +1440 -print0 2>/dev/null \
        | xargs -0 du -sk 2>/dev/null | awk '{s+=$1} END {printf "%.1f", s/1024}')"
    echo "  $label: ${count} 项 / ${size:-0} MB"
}

clean_toolchain_summary() {
    local darwin_tmp="$1" count size
    count="$(find "$darwin_tmp" -maxdepth 1 \( -name 'TemporaryDirectory.*' -o -name 'swift-generated-sources' \) -mmin +1440 2>/dev/null | wc -l | tr -d ' ')"
    if [ "$count" -eq 0 ]; then
        echo "  工具链 scratch: 0 项 / 0 MB"
        return 0
    fi
    size="$(find "$darwin_tmp" -maxdepth 1 \( -name 'TemporaryDirectory.*' -o -name 'swift-generated-sources' \) -mmin +1440 -print0 2>/dev/null | xargs -0 du -sk 2>/dev/null | awk '{s+=$1} END {printf "%.1f", s/1024}')"
    echo "  工具链 scratch: ${count} 项 / ${size:-0} MB（>1 天，TMPDIR 管不到）"
}

clean_plist_summary() {
    local prefs="$HOME/Library/Preferences" count size
    count="$(find "$prefs" -maxdepth 1 \( -name 'CullingViewStateStoreTests-*.plist' -o -name 'culling-viewstate-*.plist' \) -mmin +1440 2>/dev/null | wc -l | tr -d ' ')"
    if [ "$count" -eq 0 ]; then
        echo "  测试 UserDefaults 残留: 0 项 / 0 MB"
        return 0
    fi
    size="$(find "$prefs" -maxdepth 1 \( -name 'CullingViewStateStoreTests-*.plist' -o -name 'culling-viewstate-*.plist' \) -mmin +1440 -print0 2>/dev/null | xargs -0 du -sk 2>/dev/null | awk '{s+=$1} END {printf "%.1f", s/1024}')"
    echo "  测试 UserDefaults 残留: ${count} 项 / ${size:-0} MB（~/.Library/Preferences）"
}

clean_e5rt_summary() {
    local root="$HOME/Library/Caches/swiftpm-testing-helper/com.apple.e5rt.e5bundlecache" count size
    if [ ! -d "$root" ]; then
        echo "  CoreML e5rt 图缓存: 0 组 / 0 MB"
        return 0
    fi
    count="$(find "$root" -mindepth 2 -maxdepth 2 -type d -mmin +1440 2>/dev/null | wc -l | tr -d ' ')"
    if [ "$count" -eq 0 ]; then
        echo "  CoreML e5rt 图缓存: 0 组 / 0 MB"
        return 0
    fi
    size="$(find "$root" -mindepth 2 -maxdepth 2 -type d -mmin +1440 -print0 2>/dev/null | xargs -0 du -sk 2>/dev/null | awk '{s+=$1} END {printf "%.1f", s/1024}')"
    echo "  CoreML e5rt 图缓存: ${count} 组 / ${size:-0} MB（>1 天，swiftpm-testing-helper）"
}

clean_temp() {
    local tmp_root darwin_tmp root
    tmp_root="${TMPDIR:-/tmp}"
    darwin_tmp="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || echo "$tmp_root")"
    echo "临时目录残留统计（仅统计，未删除）："
    clean_temp_summary "TMPDIR   ($tmp_root)" "$tmp_root"
    clean_temp_summary "CoreML   ($darwin_tmp)" "$darwin_tmp"
    clean_toolchain_summary "$darwin_tmp"
    clean_plist_summary
    clean_e5rt_summary
    if [ "$APPLY" != "1" ]; then
        echo
        echo "确认无误后执行：$0 --clean-temp --apply   （只删 1 天前的条目）"
        return 0
    fi
    for root in "$tmp_root" "$darwin_tmp"; do
        [ -d "$root" ] || continue
        find "$root" -maxdepth 1 -mmin +1440 \( -name 'gather-*' -o -name 'SFace_*' \) \
            ! -name 'gather-models-*' -print0 2>/dev/null \
            | xargs -0 rm -rf 2>/dev/null || true
    done
    # 工具链 scratch（SwiftPM 的 TemporaryDirectory.* / 宏生成源码）：TMPDIR 管不到，
    # 只能按年龄清理；这些目录由工具链自建，>1 天未用即安全。
    find "$darwin_tmp" -maxdepth 1 \( -name 'TemporaryDirectory.*' -o -name 'swift-generated-sources' \) \
        -mmin +1440 -print0 2>/dev/null | xargs -0 rm -rf 2>/dev/null || true
    # 测试 UserDefaults suite（UUID 命名，removePersistentDomain 不删文件）：
    # 仅匹配本仓测试专用前缀，>1 天清理；生产不用这些 suite。
    while IFS= read -r plist; do
        [ -n "$plist" ] || continue
        defaults delete "$(basename "$plist" .plist)" >/dev/null 2>&1 || true
        rm -f "$plist"
    done < <(find "$HOME/Library/Preferences" -maxdepth 1 \
        \( -name 'CullingViewStateStoreTests-*.plist' -o -name 'culling-viewstate-*.plist' \) \
        -mmin +1440 2>/dev/null)
    # CoreML e5rt 图缓存：每个 <OSBuild>/<hash> 是一次模型编译产物（~37 MB/组）；
    # >1 天未用即安全删除（仅影响下次冷编译，不影响模型源文件）。
    e5rt_root="$HOME/Library/Caches/swiftpm-testing-helper/com.apple.e5rt.e5bundlecache"
    if [ -d "$e5rt_root" ]; then
        find "$e5rt_root" -mindepth 2 -maxdepth 2 -type d -mmin +1440 -print0 2>/dev/null \
            | xargs -0 rm -rf 2>/dev/null || true
    fi
    echo
    echo "已删除 1 天前的残留。剩余："
    clean_temp_summary "TMPDIR   ($tmp_root)" "$tmp_root"
    clean_temp_summary "CoreML   ($darwin_tmp)" "$darwin_tmp"
    clean_toolchain_summary "$darwin_tmp"
    clean_plist_summary
    clean_e5rt_summary
}

# 参数面：前置开关（--no-parallel / --clean-temp [--apply] / -h），首个非开关参数
# 是目标（core|app|all，缺省 all），其余原样透传给每条 swift test。
NO_PARALLEL=0
CLEAN_TEMP=0
APPLY=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --no-parallel) NO_PARALLEL=1; shift ;;
        --clean-temp) CLEAN_TEMP=1; shift ;;
        --apply) APPLY=1; shift ;;
        -h|--help) usage; exit 0 ;;
        --) shift; break ;;
        -*) echo "test.sh: 未知选项 $1（--help 查看用法）" >&2; exit 2 ;;
        *) break ;;
    esac
done
# 文档兼容：TEST_SERIAL=1 等同 --no-parallel。
if [ "${TEST_SERIAL:-0}" = "1" ]; then
    NO_PARALLEL=1
fi
if [ "$APPLY" = 1 ] && [ "$CLEAN_TEMP" != 1 ]; then
    echo "test.sh: --apply 只能与 --clean-temp 一起用" >&2
    exit 2
fi
if [ "$CLEAN_TEMP" = 1 ]; then
    if [ "$#" -gt 0 ]; then
        echo "test.sh: --clean-temp 不接受目标或额外参数" >&2
        exit 2
    fi
    clean_temp
    exit 0
fi

# 进程级兜底（2026-10-30）：TempHygiene(atexit) 覆盖不到 SIGKILL / Ctrl-C，且个别
# 跨进程 rendezvous（gather-replay-*.lock）不保证删。这里用「运行开始标记 + mtime」
# 在退出时清掉本次运行新增的临时条目；gather-models-* 是已删除下载器的历史残留。
TEST_TEMP_MARK="$(mktemp "${TMPDIR:-/tmp}/.gather-test-run.XXXXXX")"
cleanup_test_temp() {
    local root
    # 只有督导模式（GATHER_TEMP_ROOT 指向一次性卷）才做本进程兜底清理；卷随督导
    # 卸载，删不到别的 run。裸跑（GATHER_TEST_RAM=0）时测试进程的 TempHygiene
    # 已清同进程新建的 gather-*，这里不再扫共享系统 temp（否则并发 run 会互删；
    # 2026-12-08 审计 P1-3）。SIGKILL 残留交给 --clean-temp。
    if [ -z "${GATHER_TEMP_ROOT:-}" ]; then
        rm -f "$TEST_TEMP_MARK"
        return 0
    fi
    local roots=("$GATHER_TEMP_ROOT")
    for root in "${roots[@]}"; do
        [[ -n "$root" && -d "$root" ]] || continue
        find "$root" -maxdepth 1 \( -name 'gather-*' -o -name 'SFace_*' \) \
            -not -name 'gather-models-*' -newer "$TEST_TEMP_MARK" -print0 2>/dev/null \
            | xargs -0 rm -rf 2>/dev/null || true
    done
    # 测试 UserDefaults suite（UUID 命名）：removePersistentDomain 不删 42 B 空 plist，
    # 按本轮标记清理本次新建的测试专用前缀文件，避免每轮 +12 个无限累积。
    local prefs="$HOME/Library/Preferences" f
    for f in "$prefs"/CullingViewStateStoreTests-*.plist "$prefs"/culling-viewstate-*.plist; do
        [ -e "$f" ] || continue
        [ "$f" -nt "$TEST_TEMP_MARK" ] || continue
        defaults delete "$(basename "$f" .plist)" >/dev/null 2>&1 || true
        rm -f "$f"
    done
    rm -f "$TEST_TEMP_MARK"
}
trap cleanup_test_temp EXIT

# 进程级状态的套件：只能串行，且与主批分开进程执行。
# P3-7：不再手工维护名单——扫描 core 测试里直接触碰进程级日志/慢事务阈值的
# 文件，按文件名生成 filter，新增同类套件自动进入串行批。
CORE_SERIAL_FILTER="$(grep -rlE 'GatherLogger|slowTransaction' \
    "$CORE/Tests/GatherCoreTests" --include='*.swift' 2>/dev/null \
    | sed 's#.*/##; s#\.swift$##' | sort -u | paste -sd'|' -)"
if [ -z "$CORE_SERIAL_FILTER" ]; then
    echo "test.sh: FAIL 未发现进程级状态套件（GatherLogger/slowTransaction），名单推导失效" >&2
    exit 1
fi
# 文件名必须真的声明同名 suite/type，否则 --filter 会静默 0 命中。
for name in ${CORE_SERIAL_FILTER//|/ }; do
    if ! grep -rqE "(struct|final class|class) ${name}([ :{]|$)" "$CORE/Tests/GatherCoreTests"; then
        echo "test.sh: FAIL 串行名单 ${name} 在测试目录找不到同名类型" >&2
        exit 1
    fi
done

# TEST_TIMEOUT/TEST_LOG 任一有值时，走与 scripts/run-swift-tests.sh 相同的
# 「perl alarm 看门狗 + 输出落盘 + 失败摘要」；两者都没设时原样直跑（历史行为）。
# TEST_LOG 给定时 core 两批共用一份日志（第二批前空行分隔），失败摘要看整份。
TEST_LOG_STARTED=0
run_swift_test() {
    local log timeout
    if [ -z "${TEST_TIMEOUT:-}" ] && [ -z "${TEST_LOG:-}" ]; then
        "$@"
        return $?
    fi
    timeout="${TEST_TIMEOUT:-1200}"
    case "$timeout" in
        ''|*[!0-9]*)
            echo "test.sh: TEST_TIMEOUT 必须是正整数秒（当前 '$timeout'）" >&2
            exit 2
            ;;
    esac
    log="${TEST_LOG:-}"
    # all 并行时每个包独立日志：显式 TEST_LOG 也派生 -core/-app，避免两包互截。
    if [ -n "$log" ] && [ -n "${GATHER_TEST_LOG_SUFFIX:-}" ]; then
        log="${TEST_LOG%.log}${GATHER_TEST_LOG_SUFFIX}.log"
    fi
    if [ -z "$log" ] && [ -n "${GATHER_TEST_RAM_ROOT:-}" ]; then
        # 内存卷随督导卸载：默认日志落 .gather/（gitignored）；两批共用一份并加分隔行。
        mkdir -p "$ROOT/.gather/test-logs"
        log="$ROOT/.gather/test-logs/gather-test-$$${GATHER_TEST_LOG_SUFFIX:-}.log"
    fi
    if [ -z "$log" ]; then
        log="$(mktemp "${TMPDIR:-/tmp}/gather-test.XXXXXX")"
    elif [ "$TEST_LOG_STARTED" = 1 ]; then
        printf '\n===== 下一批 =====\n' >>"$log"
    else
        : >"$log"
        TEST_LOG_STARTED=1
    fi
    perl -e 'alarm shift; exec @ARGV' "$timeout" "$@" >>"$log" 2>&1
    local rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "::error::tests failed or timed out（看门狗 ${timeout}s，日志：${log}）"
        echo "=== failures ==="
        grep -nE '✘|recorded an issue|^error:' "$log" | head -40 || true
        echo "=== tail ==="
        tail -120 "$log"
        return "$rc"
    fi
    tail -20 "$log"
}

# macOS 自带 bash 3.2：空数组在 set -u 下展开 "${arr[@]}" 会报 unbound variable
#（bash 3.2 的历史缺陷，CI 的 /bin/bash 正是 3.2）。只在非空时展开。
# 目标之后的 --no-parallel 同样识别（文档示例 `test.sh core --no-parallel`），其余
# 参数原样透传；TEST_SERIAL=1 与 --no-parallel 等价（文档兼容别名）。
TARGET="${1:-all}"
if [ "$#" -gt 0 ]; then
    shift
fi
SWIFT_ARGS=()
for arg in "$@"; do
    case "$arg" in
        --no-parallel) NO_PARALLEL=1 ;;
        *) SWIFT_ARGS=("${SWIFT_ARGS[@]+"${SWIFT_ARGS[@]}"}" "$arg") ;;
    esac
done
# --no-parallel 时主批/app 显式传 --no-parallel（与 CI 同口径）；串行批本来就是串行。
CONCURRENCY_FLAG=(--parallel)
if [ "$NO_PARALLEL" = 1 ]; then
    CONCURRENCY_FLAG=(--no-parallel)
fi

run_core() {
    if [ "$NO_PARALLEL" = 1 ]; then
        echo "== gather-core：串行主批（--no-parallel，跳过全局状态套件）"
    else
        echo "== gather-core：并行主批（跳过全局状态套件）"
    fi
    run_swift_test swift test --package-path "$CORE" \
        ${CONCURRENCY_FLAG[@]+"${CONCURRENCY_FLAG[@]}"} \
        --explicit-target-dependency-import-check error \
        --skip "$CORE_SERIAL_FILTER" ${FLAGS[@]+"${FLAGS[@]}"} "$@" || return $?
    echo "== gather-core：全局状态套件串行批"
    run_swift_test swift test --package-path "$CORE" --no-parallel --skip-build \
        --explicit-target-dependency-import-check error \
        --filter "$CORE_SERIAL_FILTER" ${FLAGS[@]+"${FLAGS[@]}"} "$@" || return $?
}

run_app() {
    if [ "$NO_PARALLEL" = 1 ]; then
        echo "== gather-app：串行（--no-parallel）"
    else
        echo "== gather-app：并行（AppKit 窗口生命周期 SIGSEGV 已修复）"
    fi
    run_swift_test swift test --package-path "$APP" \
        ${CONCURRENCY_FLAG[@]+"${CONCURRENCY_FLAG[@]}"} \
        --explicit-target-dependency-import-check error ${FLAGS[@]+"${FLAGS[@]}"} "$@" || return $?
}

# core 与 app 是两个独立 SwiftPM 包（各自 .build，app 以 path 依赖 core），本地默认
# 并行跑：总墙钟从 core+app 降到 max(core, app)。两边共享本轮内存卷的 TMPDIR/模块缓存，
# 测试临时目录带随机名，互不冲突；CI 不用 all（两个 job 天然并行），--no-parallel 或
# GATHER_TEST_SERIAL_PACKAGES=1 可退回串行（排障/低配机器）。
# 非督导并行（GATHER_TEST_RAM=0）：TempHygiene 只清本进程登记项，未登记的 gather-*
# 与测试 plist 需要父进程在两包都退出后兜一次（同机并发非督导 run 仍可能互删，
# 文档已注明这种用法不推荐）。
cleanup_shared_temp_once() {
    local root
    for root in "${TMPDIR:-/tmp}" "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)"; do
        [ -n "$root" ] && [ -d "$root" ] || continue
        find "$root" -maxdepth 1 \( -name 'gather-*' -o -name 'SFace_*' \) \
            -not -name 'gather-models-*' -newer "$TEST_TEMP_MARK" -print0 2>/dev/null \
            | xargs -0 rm -rf 2>/dev/null || true
    done
    local prefs="$HOME/Library/Preferences" f
    for f in "$prefs"/CullingViewStateStoreTests-*.plist "$prefs"/culling-viewstate-*.plist; do
        [ -e "$f" ] || continue
        [ "$f" -nt "$TEST_TEMP_MARK" ] || continue
        defaults delete "$(basename "$f" .plist)" >/dev/null 2>&1 || true
        rm -f "$f" 2>/dev/null || true
    done
}

run_packages_parallel() {
    local logs_dir core_log app_log core_rc app_rc
    logs_dir="$ROOT/.gather/test-logs"
    mkdir -p "$logs_dir"
    core_log="$logs_dir/all-core-$$.log"
    app_log="$logs_dir/all-app-$$.log"
    echo "== 并行包：gather-core ∥ gather-app（日志在两包结束后按序打印）"
    # macOS 的 Foundation 不认 TMPDIR：FileManager.default.temporaryDirectory 恒为
    # /var/folders/.../T（两包共享）。TempHygiene 退出时按"本进程启动后新增的
    # gather-*"扫该目录，先退出的 core 会删掉 app 正在用的临时目录（实测 C1 session
    # 目录被删而假红）。并行模式下置 GATHER_TEST_TEMP_MULTIPROCESS=1 让 sweep 跳过
    # 未登记条目（只删各自登记的），残留由本脚本 EXIT 的 cleanup_test_temp 统一清。
    ( set +e; GATHER_TEST_TEMP_MULTIPROCESS=1 GATHER_TEST_LOG_SUFFIX=-core run_core ${SWIFT_ARGS[@]+"${SWIFT_ARGS[@]}"} >"$core_log" 2>&1; rc=$?; echo "$rc" >"$core_log.rc"; exit "$rc" ) &
    local core_pid=$!
    ( set +e; GATHER_TEST_TEMP_MULTIPROCESS=1 GATHER_TEST_LOG_SUFFIX=-app run_app ${SWIFT_ARGS[@]+"${SWIFT_ARGS[@]}"} >"$app_log" 2>&1; rc=$?; echo "$rc" >"$app_log.rc"; exit "$rc" ) &
    local app_pid=$!
    wait "$core_pid" || true
    wait "$app_pid" || true
    core_rc="$(cat "$core_log.rc" 2>/dev/null || echo 1)"
    app_rc="$(cat "$app_log.rc" 2>/dev/null || echo 1)"
    echo "== gather-core（并行包，exit ${core_rc}）"
    sed 's/^/[core] /' "$core_log"
    echo "== gather-app（并行包，exit ${app_rc}）"
    sed 's/^/[app] /' "$app_log"
    rm -f "$core_log" "$app_log" "$core_log.rc" "$app_log.rc"
    if [ -z "${GATHER_TEMP_ROOT:-}" ]; then
        cleanup_shared_temp_once
    fi
    if [ "$core_rc" != 0 ] || [ "$app_rc" != 0 ]; then
        echo "::error::并行包失败（core=$core_rc app=${app_rc}）"
        if [ "$core_rc" != 0 ]; then exit "$core_rc"; fi
        exit "$app_rc"
    fi
}

case "$TARGET" in
    core) run_core ${SWIFT_ARGS[@]+"${SWIFT_ARGS[@]}"} ;;
    app) run_app ${SWIFT_ARGS[@]+"${SWIFT_ARGS[@]}"} ;;
    all)
        if [ "$NO_PARALLEL" = 1 ] || [ "${GATHER_TEST_SERIAL_PACKAGES:-0}" = "1" ]; then
            run_core ${SWIFT_ARGS[@]+"${SWIFT_ARGS[@]}"}
            run_app ${SWIFT_ARGS[@]+"${SWIFT_ARGS[@]}"}
        else
            run_packages_parallel
        fi
        ;;
    *) echo "test.sh: 未知目标 ${TARGET}（core|app|all）" >&2; exit 2 ;;
esac
