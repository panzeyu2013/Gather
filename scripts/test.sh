#!/usr/bin/env bash
# 统一测试入口（本地与 CI 同口径；CI 单包走 scripts/run-swift-tests.sh）。
# 分层：core 多数用例 hermetic 并行；Logger/TraceLogging/LogFileSink/ReadPool
# 改进程级 GatherLogger/慢事务阈值，自动扫描后单独串行第二遍（--skip-build 复用）。
# core 指定 --filter 或 --no-parallel 时与 CI 一样只跑一轮串行。app 默认并行。
# TEST_TIMEOUT/TEST_LOG 有值时本地也走同款进程组看门狗 + 日志 + 失败摘要。
#
# >>> usage
#   ./scripts/test.sh core|app|all [额外 swift test 参数]
#   ./scripts/test.sh core --filter ReadPoolTests   # 指定范围只跑一轮串行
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
# 默认把本轮一次性写入搬进内存卷。--clean-temp / --help 不建卷。
if [ "${RUN_SWIFT_TESTS_DRY_RUN:-0}" != 1 ] && [ "${GATHER_TEST_RAM_INHERITED:-0}" != "1" ] && [ "${GATHER_TEST_RAM:-1}" != "0" ]; then
    case " $* " in
        *" --clean-temp "*|*" -h "*|*" --help "*) ;;
        *) exec python3 "$ROOT/scripts/lib/test_ram.py" "$0" "$@" ;;
    esac
fi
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

# 只回收 TempHygiene 创建、且所属进程已经退出的整轮测试目录。
# 旧的无标记目录、日志、模型缓存及其它同名前缀的用户文件一律保留。
clean_temp() {
    python3 - "$APPLY" "${TMPDIR:-/tmp}" "$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)" <<'PY_CLEAN'
import os
from pathlib import Path
import re
import shutil
import stat
import sys
import time

apply = sys.argv[1] == "1"
cutoff = time.time() - 86400
name = re.compile(r"gather-repo-tests-[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", re.I)


def output_ids(value):
    # 保留日志路径经过的每个目录，包括中途再次指向目录外的符号链接。
    pending = list(reversed((Path.cwd() / value).parts))
    node = Path("/")
    links = 0
    while pending:
        part = pending.pop()
        node = node.parent if part == ".." else node / part
        try:
            info = node.lstat()
        except FileNotFoundError:
            continue
        yield (info.st_dev, info.st_ino)
        if stat.S_ISLNK(info.st_mode):
            links += 1
            if links > 40:
                raise SystemExit(f"无法核实输出路径 {value}，已停止清理")
            pending.extend(reversed(Path(os.readlink(node)).parts))
            node = node.parent


protected = {item for key in ("TEST_LOG", "TEST_EVENT_STREAM") if os.environ.get(key)
             for item in output_ids(os.environ[key])}


def abandoned(path):
    if not name.fullmatch(path.name):
        return False
    marker = path / ".gather-temp-owner"
    try:
        folder = path.lstat()
        if (folder.st_dev, folder.st_ino) in protected:
            return False
        if not stat.S_ISDIR(folder.st_mode) or folder.st_uid != os.getuid() or folder.st_mtime >= cutoff:
            return False
        owner = marker.lstat()
        if not stat.S_ISREG(owner.st_mode) or owner.st_uid != os.getuid() or owner.st_mtime >= cutoff:
            return False
        if owner.st_size > 11:
            return False
        pid = marker.read_bytes()
        if not re.fullmatch(rb"[1-9][0-9]{0,9}\n", pid):
            return False
        os.kill(int(pid), 0)
    except ProcessLookupError:
        return True
    except (OSError, OverflowError):
        pass  # 归属无法核实，保留。
    return False


for root in sorted({Path(p).resolve() for p in sys.argv[2:] if p}):
    if root.is_dir():
        count = 0
        for path in root.iterdir():
            if abandoned(path):
                if apply:
                    shutil.rmtree(path)
                count += 1
        print(f"{root}  {count} 个超过 24 小时的中断测试目录（{'已删除' if apply else '未删除'}）")
PY_CLEAN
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

# 测试临时文件由 GatherTestSupport 显式登记清理。退出时按名称或 mtime
# 扫描共享临时目录会误删用户日志、另一路测试和其他进程的文件。
# shellcheck source=run-swift-tests.sh
source "$ROOT/scripts/run-swift-tests.sh"
if [ "${RUN_SWIFT_TESTS_DRY_RUN:-0}" != "1" ]; then
    source "$ROOT/scripts/lib/swift-test-env.sh"
    if [ -n "${TEST_TIMEOUT:-}" ] && [ -z "${TEST_LOG:-}" ] && [ -n "${GATHER_TEST_RAM_ROOT:-}" ]; then
        mkdir -p "$ROOT/.gather/test-logs"
        TEST_LOG="$ROOT/.gather/test-logs/gather-test-$$.log"
    fi
fi

# 仅 core 并行主批需要分组。命中进程级状态的文件须声明同名套件，
# 直接在该文件校验，避免为每个套件重新遍历整个测试目录。
core_serial_filter() {
    local files file name
    if ! files="$(grep -rlE --include='*.swift' 'GatherLogger|slowTransaction' "$CORE/Tests/GatherCoreTests")"; then
        echo "test.sh: FAIL 未发现进程级状态套件（GatherLogger/slowTransaction），名单推导失效" >&2
        return 1
    fi
    while IFS= read -r file; do
        name="${file##*/}"
        name="${name%.swift}"
        if ! grep -qE "(struct|class) ${name}([ :{]|$)" "$file"; then
            echo "test.sh: FAIL 串行名单 ${name} 在 $file 找不到同名类型" >&2
            return 1
        fi
        printf '%s\n' "$name"
    done <<< "$files" | sort -u | paste -sd'|' -
}

run_swift_test() {
    run_swift_batch "$@" ${SWIFT_ARGS[@]+"${SWIFT_ARGS[@]}"}
}

# 合并环境变量和命令行再分批。由脚本为每批设置并发参数，避免调用方
# 的 --parallel 覆盖全局套件的串行保护。bash 3.2 + set -u 需守卫空数组。
TARGET="${1:-all}"
if [ "$#" -gt 0 ]; then
    shift
fi
set -- ${FLAGS[@]+"${FLAGS[@]}"} "$@"
SWIFT_ARGS=()
PARALLEL_ARGS=(--parallel)
FILTERED=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        --no-parallel) NO_PARALLEL=1 ;;
        --parallel) ;;  # 已是并行批默认值
        --num-workers)
            if [ "$#" -lt 2 ]; then
                echo "test.sh: --num-workers 需要参数" >&2
                exit 2
            fi
            PARALLEL_ARGS+=("$1" "$2")
            shift ;;
        --num-workers=*) PARALLEL_ARGS+=("$1") ;;
        --filter|--filter=*) FILTERED=1; SWIFT_ARGS+=("$1") ;;
        *) SWIFT_ARGS+=("$1") ;;
    esac
    shift
done

run_core() {
    # Swift Testing 取多条 --filter 的并集。定向执行若再追加全局套件
    # 过滤器，会重复跑选中的测试并带上无关套件。串行单批由 Swift 自行匹配。
    if [ "$NO_PARALLEL" = 1 ] || [ "$FILTERED" = 1 ]; then
        echo "== gather-core：串行（单批）"
        run_swift_test "$CORE" --no-parallel
        return
    fi
    local serial_filter
    serial_filter="$(core_serial_filter)"
    echo "== gather-core：并行主批（跳过全局状态套件）"
    run_swift_test "$CORE" "${PARALLEL_ARGS[@]}" --skip "$serial_filter"
    echo "== gather-core：全局状态套件串行批"
    run_swift_test "$CORE" --no-parallel --skip-build --filter "$serial_filter"
}

run_app() {
    if [ "$NO_PARALLEL" = 1 ]; then
        echo "== gather-app：串行"
        run_swift_test "$APP" --no-parallel
    else
        echo "== gather-app：并行"
        run_swift_test "$APP" "${PARALLEL_ARGS[@]}"
    fi
}

# 两包独立记录退出状态和日志。即使其中一个失败，也等另一包退出再卸载卷。
run_packages_parallel() {
    local core_pid app_pid core_rc=0 app_rc=0
    PACKAGE_OUTPUT="$(mktemp -d "${TMPDIR:-/tmp}/.gather-packages.XXXXXX")"
    trap 'rm -f "$PACKAGE_OUTPUT/core" "$PACKAGE_OUTPUT/app"; rmdir "$PACKAGE_OUTPUT"' EXIT
    (
        if [ -n "${TEST_LOG:-}" ]; then TEST_LOG="${TEST_LOG%.log}-core.log"; fi
        run_core
    ) >"$PACKAGE_OUTPUT/core" 2>&1 &
    core_pid=$!
    (
        if [ -n "${TEST_LOG:-}" ]; then TEST_LOG="${TEST_LOG%.log}-app.log"; fi
        run_app
    ) >"$PACKAGE_OUTPUT/app" 2>&1 &
    app_pid=$!
    wait "$core_pid" || core_rc=$?
    wait "$app_pid" || app_rc=$?
    cat "$PACKAGE_OUTPUT/core" "$PACKAGE_OUTPUT/app"
    if [ "$core_rc" != 0 ]; then return "$core_rc"; fi
    return "$app_rc"
}

case "$TARGET" in
    core) run_core ;;
    app) run_app ;;
    all)
        if [ "$NO_PARALLEL" = 1 ] || [ "${GATHER_TEST_SERIAL_PACKAGES:-0}" = 1 ]; then
            run_core
            run_app
        else
            run_packages_parallel
        fi
        ;;
    *) echo "test.sh: 未知目标 ${TARGET}（core|app|all）" >&2; exit 2 ;;
esac
