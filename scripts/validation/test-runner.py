#!/usr/bin/env python3
"""隔离执行两个测试入口，校验批次、日志、错误传递和临时目录归属，无需 Swift。"""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import uuid


def expect(condition, detail):
    if not condition:
        raise AssertionError(detail)


with tempfile.TemporaryDirectory() as work:
    root = Path(work).resolve()
    scripts = root / "scripts"
    scripts.mkdir()
    source = Path(__file__).resolve().parents[1]
    runner = shutil.copy(source / "test.sh", scripts)
    ci = shutil.copy(source / "run-swift-tests.sh", scripts)
    (scripts / "lib").mkdir()
    for name in ("swift-test-env.sh", "test_ram.py"):
        shutil.copy(source / "lib" / name, scripts / "lib")
    (scripts / "validation").mkdir()
    shutil.copy(source / "validation/test-watchdog.py", scripts / "validation")
    # 拦截 getconf，确保清理测试不触碰 macOS 的真实临时目录。
    swift = """printf swift; printf '\\t%s' "$@"; echo
if [ "${FAIL:-0}" = 1 ]; then echo 'error: deliberate failure' >&2; exit 3; fi
if [ -n "${SUMMARY:-}" ]; then printf '%s\\n' "$SUMMARY"; fi
if [ -n "${LATE_WRITE:-}" ]; then
    (trap '' TERM; sleep 1.6; echo orphan > "$LATE_WRITE") &
    wait
fi
"""
    for name, body in [("getconf", "exit 1"), ("swift", swift)]:
        stub = root / name
        stub.write_text(f"#!/bin/sh\n{body}\n")
        stub.chmod(0o755)

    def run(*args, script=runner, status=0, **env):
        result = subprocess.run([script, *args], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                encoding="utf-8", timeout=10, env={
            "PATH": f"{root}:{os.environ['PATH']}", "TMPDIR": str(root), "LC_ALL": "C",
            **({} if env.get("GATHER_BACKUP_PERF") else {"GATHER_TEST_RAM": "0"}), **env,
        })
        expect(result.returncode == status, (args, result.returncode, result.stdout))
        return result.stdout

    def calls(output):
        return [line.split("\t")[1:] for line in output.splitlines() if line.startswith("swift\t")]

    def check(expected, *args, **env):
        actual = calls(run(*args, **env))
        expect(actual == expected, (args, expected, actual))

    native = root / "desktop/native"
    imports = ["--explicit-target-dependency-import-check", "error"]
    core = ["test", "--package-path", str(native / "gather-core"), *imports]
    app = ["test", "--package-path", str(native / "gather-app"), *imports, "--parallel"]
    serial = core + ["--no-parallel"]
    # 这些调用不依赖 core 源码扫描。多个过滤条件按用户顺序传入，每个包只跑一次。
    check([app], "app")
    output = run("app", RUN_SWIFT_TESTS_DRY_RUN="1", FAIL="1")
    expect("swift test" in output and not calls(output), output)
    check([serial], "core", "--no-parallel")
    check([serial], "core", TEST_SERIAL="1")
    filters = ["--filter", "Alpha|Beta", "--filter", "LoggerTests", "--skip", "slow test"]
    check([serial + filters, app + filters], "all", *filters)
    check([serial + ["--filter", "Beta", "--skip", "slow"]],
          "core", "--skip=slow", SWIFT_TEST_FLAGS="--parallel --filter=Beta")

    tests = native / "gather-core/Tests/GatherCoreTests"
    tests.mkdir(parents=True)
    (tests / "LogTests.swift").write_text("struct LogTests { /* GatherLogger */ }\n")
    (tests / "PoolTests.swift").write_text("class PoolTests { /* slowTransaction */ }\n")
    suites = "LogTests|PoolTests"
    parallel = core + ["--parallel", "--skip", suites]
    single = serial + ["--skip-build", "--filter", suites]
    check([parallel, single], "core")
    workers = ["--parallel", "--num-workers", "2"]
    check([core + workers + ["--skip", suites], single], "core", *workers)

    log = root / "gather-tests.log"
    log.write_text("stale\n")
    run("all", TEST_LOG=log)
    expect(calls((root / "gather-tests-core.log").read_text()) == [parallel, single], "core log")
    expect(calls((root / "gather-tests-app.log").read_text()) == [app], "app log")
    expect(log.read_text() == "stale\n", "parallel packages should use independent logs")
    run("all", TEST_LOG=log, GATHER_TEST_SERIAL_PACKAGES="1")
    expect(calls(log.read_text()) == [parallel, single, app] and "stale" not in log.read_text(), log)
    run("all", TEST_LOG=log, FAIL="1", status=1)
    expect(calls((root / "gather-tests-core.log").read_text()) == [parallel], "failed batch continued")
    # 即使卷卸载，失败现场也须保留。备份基准默认绕过内存卷（容量参数故意无效）。
    run("app", script=ci, FAIL="1", RUNNER_TEMP=root, GATHER_TEST_RAM_ROOT=root, status=1)
    expect("deliberate failure" in (root / "gather-app-tests.log").read_text(), "RAM failure log")
    check([serial], "core", "--no-parallel", GATHER_BACKUP_PERF="1",
          GATHER_TEST_RAM_MIB="invalid")
    output = run("core", script=ci, FAIL="1", RUNNER_TEMP=root, status=1)
    expect("error: deliberate failure" in output and "=== failures ===" in output, output)
    expect("error: deliberate failure" in (root / "gather-core-tests.log").read_text(), output)
    event = str(root / "events file")
    check([serial + ["--event-stream-output-path", event, "--filter", "Beta"]],
          "core", "--filter=Beta", script=ci, TEST_EVENT_STREAM=event)
    for script in (ci, runner):
        run("app", script=script, TEST_TIMEOUT="0", status=2)
    summary = "✔ Test run with 10 tests in 1 suite passed after 1 second."
    run("core", script=ci, GATHER_FULL_TESTS="1", SUMMARY=summary)
    warning = "Fixture.swift:10:4: warning: unused value\n    |    `- warning: unused value\n"
    output = run("app", script=ci, SUMMARY=warning * 4 + warning.replace(":10:", ":11:") + summary)
    expect("warnings=2" in output, output)
    for incomplete in ("", "➜ Test fixture() skipped.\n" + summary):
        run("core", script=ci, GATHER_FULL_TESTS="1", SUMMARY=incomplete, status=1)

    # 超时需让整组退出，包含忽略 TERM 的后台写入者。
    late = root / "late"
    output = run("app", script=ci, TEST_TIMEOUT="1", LATE_WRITE=late, status=1)
    expect("error: test timeout after 1s" in output, output)
    time.sleep(0.55)
    expect(not late.exists(), "child survived the test timeout")

    # 启动失败必须让命令失败，即使没有产生任何测试输出。
    tools = root / "without-swift"
    tools.mkdir()
    for name in ("bash", "dirname", "python3", "grep", "head", "tail", "mkdir"):
        (tools / name).symlink_to(shutil.which(name))
    output = run("app", script=ci, PATH=tools, RUNNER_TEMP=root, status=1)
    expect("error: exec swift" in output, output)

    # 实际启动并回收一个进程，得到已退出的 PID。只允许清理标记完整、已过期的目录。
    child = subprocess.Popen(["true"])
    child.wait()

    def fixture(pid=child.pid, *, fresh=False, linked=False):
        folder = root / f"gather-repo-tests-{uuid.uuid4()}"
        folder.mkdir()
        owner = folder / ".gather-temp-owner"
        if linked:
            owner.symlink_to(expired / owner.name)
        elif pid is not None:
            owner.write_text(f"{pid}\n")
            if not fresh:
                os.utime(owner, (1, 1))
        if not fresh:
            os.utime(folder, (1, 1))
        return folder

    expired = fixture()
    protected = fixture()
    linked = fixture()
    (linked / "stream").symlink_to(log)
    os.utime(linked, (1, 1))
    stream = root / "events"
    stream.symlink_to(linked / "stream")
    retained = [fixture(None), fixture(os.getpid()), fixture(fresh=True), fixture(linked=True),
                fixture("invalid"), protected, linked, stream, log]
    run("--clean-temp")
    expect(expired.exists(), "preview must not delete")
    run("--clean-temp", "--apply", TEST_LOG=protected / "report.log", TEST_EVENT_STREAM=stream)
    expect(not expired.exists() and all(p.exists() for p in retained), "cleanup ownership")
    print("test runner checks passed")
