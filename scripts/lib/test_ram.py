#!/usr/bin/env python3
r"""测试 RAM 督导：把一次测试入口整体放进一次性内存卷（参考 dsh-chamber 的 scripts/lib/test-ram.mjs）。

背景（2026-12-08 测试体系评审实测，见 docs/design/test-architecture-review-2026-12-08.md）：
一次 swift test 会往 $TMPDIR 写大量一次性文件（临时目录、临时 sqlite、日志、模型编译产物），
macOS 的 $TMPDIR 落在整盘 SSD 上；并行套件会把这类小文件写放大到 GB 级。把「本轮运行会丢掉
的东西」放进内存卷，既不占 SSD，也不需要事后清理。

设计边界（与 dsh-chamber 同口径）：
  · 只搬一次性的写入面：TMPDIR / TMP / TEMP、CLANG_MODULE_CACHE_PATH、GATHER_TEMP_ROOT；
    模型编译缓存 GATHER_MODEL_CACHE_DIR 故意固定 .build（跨轮复用，避免每轮 CoreML e5rt ~37 MB 重写）；
  · 构建产物（两个包的 .build）**固定留在磁盘**：完整构建不占内存卷——督导器只搬一次性写入面，
    不提供把整包构建放进内存的模式（256 MiB 也装不下 1 GB 级构建；增量构建的写入远小于全量重建）；
  · 卷的生命周期由本进程独占：SIGINT/SIGTERM/SIGHUP 先转发给子进程组，再带重试地 detach；
    正常退出只打印一行 released，异常退出把恢复命令写进错误消息。

继承（防止嵌套入口重复建卷）：
  · 督导进程向子进程注入 GATHER_TEST_RAM_ROOT / GATHER_TEST_RAM_TOKEN / GATHER_TEST_RAM_INHERITED=1，
    并在卷根写 .gather-test-run（内容 = token）；
  · 子入口再次调用本脚本时，inherits_test_ram() 为真 → 直接 exec，不再建卷。

环境变量：
  GATHER_TEST_RAM=0          关闭督导，退回真实 $TMPDIR（一次运行的回退开关）
  GATHER_TEST_RAM_MIB=N      卷容量（默认 256 MiB；必须为正整数且小于物理内存）
  GATHER_TEST_RAM_DIR=PATH   Linux 下 tmpfs 父目录（默认 /dev/shm）
  GATHER_TEST_RAM_ROOT       仅内部：当前卷根
  GATHER_TEST_RAM_TOKEN      仅内部：本轮 token

用法：
  python3 scripts/lib/test_ram.py [--] <command> [args...]   # 督导一次命令
  python3 scripts/lib/test_ram.py --self-test                # 纯静态自测（不建卷）
  python3 scripts/lib/test_ram.py --help

平台：macOS 用 hdiutil attach -nomount ram://... + diskutil eraseDisk APFS（APFS 内存盘）；
Linux 用 tmpfs（Gather 的 swift 测试只在 macOS 跑，Linux 分支只为脚本自恰）。
非 macOS/Linux 平台直接 exec，不阻断。
"""

import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

MARKER_FILE = '.gather-test-run'
DEFAULT_MIB = 256
VOLUME_PREFIX = 'GatherTests'
HDIUTIL = '/usr/bin/hdiutil'
DISKUTIL = '/usr/sbin/diskutil'
SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)

RAM_ROOT_ENV = 'GATHER_TEST_RAM_ROOT'
RAM_TOKEN_ENV = 'GATHER_TEST_RAM_TOKEN'
RAM_INHERITED_ENV = 'GATHER_TEST_RAM_INHERITED'
RAM_MIB_ENV = 'GATHER_TEST_RAM_MIB'
RAM_DIR_ENV = 'GATHER_TEST_RAM_DIR'
RAM_OFF_ENV = 'GATHER_TEST_RAM'

DEVICE_PATTERN = re.compile(
    r'<key>dev-entry</key>\s*<string>(?:/dev/)?(disk\d+)</string>'
)
NAME_PATTERN = re.compile(r'^GatherTests[0-9a-f]{12}$')


class TestRamError(RuntimeError):
    """督导器可诊断的失败（消息面向人，带恢复命令或具体原因）。"""


def log(message):
    """督导器自己的诊断只走 stderr，不污染测试 stdout。"""
    sys.stderr.write('[test-ram] ' + message + '\n')
    sys.stderr.flush()


def run_tool(command, timeout=120):
    """同步执行一个系统命令；失败时抛带 stderr 摘要的 TestRamError。"""
    try:
        result = subprocess.run(
            # 系统工具自带新会话：终端的 Ctrl-C 只交给督导器的 handler，
            # 不会把 attach/erase 打到一半（P1-2）。
            command, capture_output=True, text=True, timeout=timeout,
            start_new_session=True,
        )
    except (OSError, subprocess.SubprocessError) as error:
        raise TestRamError('%s 无法执行：%s' % (command[0], error)) from error
    if result.returncode != 0:
        detail = (result.stderr or result.stdout or '').strip()
        raise TestRamError(
            '%s 失败：%s' % (' '.join(command), detail or 'exit %d' % result.returncode)
        )
    return result.stdout


def total_memory_bytes():
    """物理内存字节数；拿不到时返回 0（表示跳过上限检查）。"""
    try:
        pages = os.sysconf('SC_PHYS_PAGES')
        page_size = os.sysconf('SC_PAGE_SIZE')
    except (AttributeError, ValueError, OSError):
        return 0
    if pages <= 0 or page_size <= 0:
        return 0
    return int(pages) * int(page_size)


def parse_mib(raw, physical_bytes):
    """解析卷容量（MiB）：空 = 默认；必须正整数且小于物理内存。"""
    text = (raw or '').strip()
    if text == '':
        text = str(DEFAULT_MIB)
    if not text.isdigit() or int(text) <= 0:
        raise TestRamError(
            '%s 必须是正整数 MiB（当前 %r）' % (RAM_MIB_ENV, raw)
        )
    mib = int(text)
    capacity = mib * 1024 * 1024
    if physical_bytes and capacity >= physical_bytes:
        raise TestRamError(
            '%s=%d MiB 不小于物理内存 %d MiB'
            % (RAM_MIB_ENV, mib, physical_bytes // (1024 * 1024))
        )
    return mib


def ram_sectors(mib):
    """ram:// 以 512 字节扇区计数。"""
    return mib * 1024 * 1024 // 512


def volume_name():
    """随机卷名：避免与上次崩溃残留的 /Volumes/GatherTests* 抢挂载点。"""
    return VOLUME_PREFIX + os.urandom(6).hex()


def device_from_attachment(text):
    """从 hdiutil attach -plist 的原始 XML 里取唯一整盘设备。

    用正则而不是 plistlib：plist 解析失败时仍然拿得到设备，才能把刚 attach 的镜像 detach 掉。
    """
    devices = ['/dev/' + match for match in DEVICE_PATTERN.findall(text or '')]
    if len(devices) != 1:
        raise TestRamError('RAM 镜像 attach 未返回唯一整盘设备（实际 %r）' % (devices,))
    return devices[0]


def disk_info(target):
    """diskutil info -plist 的解析结果（校验设备/挂载点是同一份真相）。"""
    text = run_tool([DISKUTIL, 'info', '-plist', target])
    try:
        import plistlib
        return plistlib.loads(text.encode('utf-8'))
    except (ValueError, ImportError) as error:
        raise TestRamError('无法解析 diskutil info -plist %s：%s' % (target, error)) from error


def verify_virtual_disk(device, capacity):
    """eraseDisk 之前确认这确实是本轮 attach 的虚拟整盘、容量对得上。"""
    info = disk_info(device)
    if info.get('DeviceNode') != device or info.get('WholeDisk') is not True:
        raise TestRamError('RAM 镜像不是整盘：%s' % device)
    if info.get('VirtualOrPhysical') != 'Virtual' or info.get('BusProtocol') != 'Disk Image':
        raise TestRamError('RAM 镜像设备属性不符（期望 Virtual/Disk Image）：%s' % device)
    total = int(info.get('TotalSize') or 0)
    if total != capacity:
        raise TestRamError(
            'RAM 镜像容量不符：期望 %d 字节，实际 %d 字节' % (capacity, total)
        )


def verify_mount(mount):
    """确认卷真的以 APFS 挂在预期路径（而不是同名旧卷/重名后缀）。"""
    info = disk_info(mount)
    if info.get('MountPoint') != mount:
        raise TestRamError('卷未挂在预期路径：%s' % mount)
    if str(info.get('FilesystemType', '')).lower() != 'apfs':
        raise TestRamError('卷不是 APFS：%s' % mount)


class Volume(object):
    """一次性内存卷：root 是测试进程的 $TMPDIR 根；close() 幂等。"""

    def __init__(self, root, backing, mib, release):
        self.root = root
        self.backing = backing
        self.mib = mib
        self.token = os.urandom(16).hex()
        self._release = release
        self._closed = False

    def close(self):
        if self._closed:
            return
        self._closed = True
        self._release()


def detach_with_retries(device):
    """释放整盘设备：普通 detach → -force → 退避重试。

    测试进程被强杀时，卷内可能还有残留挂载点；直接失败会把一次绿盘变成红盘。
    """
    last = None
    for attempt in range(5):
        for extra in ((), ('-force',)):
            try:
                run_tool([HDIUTIL, 'detach'] + list(extra) + [device], timeout=60)
                return
            except TestRamError as error:
                last = error
        time.sleep(0.5 * (attempt + 1))
    raise TestRamError(
        'RAM 镜像 detach 失败：%s —— %s（恢复：hdiutil info 找 /Volumes/GatherTests* 对应设备后 '
        'hdiutil detach <dev> -force）' % (device, last)
    )


def open_mac_volume(raw_mib):
    """建 APFS 内存盘并挂到 /Volumes/GatherTests<hex>，返回 Volume。"""
    mib = parse_mib(raw_mib, total_memory_bytes())
    capacity = mib * 1024 * 1024
    name = volume_name()
    mount = os.path.join('/Volumes', name)
    if os.path.exists(mount):
        raise TestRamError('挂载点已被占用：%s' % mount)
    attachment = run_tool(
        [HDIUTIL, 'attach', '-nomount', '-plist', 'ram://%d' % ram_sectors(mib)]
    )
    device = device_from_attachment(attachment)

    def release():
        detach_with_retries(device)

    try:
        verify_virtual_disk(device, capacity)
        run_tool([DISKUTIL, 'eraseDisk', 'APFS', name, 'GPT', device], timeout=180)
        verify_mount(mount)
        try:
            with open(os.path.join(mount, '.metadata_never_index'), 'w', encoding='utf-8'):
                pass
        except OSError:
            pass
        root = os.path.join(mount, 't')
        os.makedirs(root, mode=0o700, exist_ok=True)
        os.chmod(root, 0o700)
        return Volume(root, 'APFS RAM disk', mib, release)
    except BaseException as error:
        try:
            release()
        except TestRamError as cleanup_error:
            raise TestRamError('%s；清理也失败：%s' % (error, cleanup_error)) from error
        raise


def is_tmpfs(path):
    """Linux：确认父目录是 tmpfs（否则会被当成普通磁盘目录，违背本意）。"""
    target = os.path.realpath(path)
    best = None
    try:
        with open('/proc/mounts', encoding='utf-8') as handle:
            for line in handle:
                fields = line.split()
                if len(fields) < 3:
                    continue
                point = fields[1].replace('\\040', ' ')
                if target == point or target.startswith(point.rstrip('/') + '/'):
                    if best is None or len(point) > len(best[0]):
                        best = (point, fields[2])
    except OSError:
        return False
    return best is not None and best[1] == 'tmpfs'


def open_linux_volume(raw_mib):
    """Linux：在 tmpfs 下建临时根（Gather 的 swift 测试不在 Linux 跑，只为脚本自恰）。"""
    mib = parse_mib(raw_mib, total_memory_bytes())
    parent = os.path.realpath(os.environ.get(RAM_DIR_ENV) or '/dev/shm')
    if not os.path.isdir(parent):
        raise TestRamError('%s 指向的目录不存在：%s' % (RAM_DIR_ENV, parent))
    if not is_tmpfs(parent):
        raise TestRamError(
            '%s 不是 tmpfs（当前 %s）；请指到一个可执行的 tmpfs，或用 %s=0 回退真实目录'
            % (RAM_DIR_ENV, parent, RAM_OFF_ENV)
        )
    root = tempfile.mkdtemp(prefix='gather-test-ram-', dir=parent)
    probe = os.path.join(root, '.exec-probe')
    try:
        with open(probe, 'w', encoding='utf-8') as handle:
            handle.write('#!/bin/sh\nexit 0\n')
        os.chmod(probe, 0o700)
        if subprocess.run([probe], capture_output=True).returncode != 0:
            raise TestRamError('%s 不允许执行测试夹具' % parent)
        os.unlink(probe)
    except BaseException:
        shutil.rmtree(root, ignore_errors=True)
        raise

    def release():
        shutil.rmtree(root, ignore_errors=False)

    return Volume(root, 'tmpfs', mib, release)


def open_volume():
    """按平台开卷；不支持的平台返回 None（调用方直接 exec）。"""
    raw_mib = os.environ.get(RAM_MIB_ENV)
    if sys.platform == 'darwin':
        return open_mac_volume(raw_mib)
    if sys.platform.startswith('linux'):
        return open_linux_volume(raw_mib)
    return None


def inherits_test_ram(env=None):
    """判断当前进程是否已经在本轮督导卷内（嵌套入口不重复建卷）。"""
    env = os.environ if env is None else env
    root = env.get(RAM_ROOT_ENV) or ''
    token = env.get(RAM_TOKEN_ENV) or ''
    tmp = env.get('TMPDIR') or ''
    if not root or not token or not tmp:
        return False
    location = os.path.realpath(tmp)
    root_real = os.path.realpath(root)
    if location != root_real and not location.startswith(root_real + os.sep):
        return False
    try:
        with open(os.path.join(root_real, MARKER_FILE), encoding='utf-8') as handle:
            return handle.read() == token
    except OSError:
        return False


def child_environment(volume):
    """子进程环境：一次性写入面全部指向卷；显式配置的变量一律尊重。"""
    env = dict(os.environ)
    env['TMPDIR'] = volume.root + '/'
    env['TMP'] = volume.root
    env['TEMP'] = volume.root
    # macOS Foundation 的 temporaryDirectory 不读 TMPDIR：生产/测试统一走
    # TemporaryPaths.directory()（GatherProtocol），由这里把根指进卷，/var/folders
    # 下的运行时写入（跨进程锁/导出钩子/打印预览/测试临时目录）也进内存。
    env['GATHER_TEMP_ROOT'] = volume.root
    env[RAM_ROOT_ENV] = volume.root
    env[RAM_TOKEN_ENV] = volume.token
    env[RAM_INHERITED_ENV] = '1'
    # 只搬 clang 模块缓存；模型编译缓存（GATHER_MODEL_CACHE_DIR）故意不注入卷：
    # CoreML 每次 compileModel 都会把 ~37 MB e5rt 图缓存写进
    # ~/Library/Caches/swiftpm-testing-helper（卷外），卷内缓存每轮冷会导致每轮重编译；
    # 固定到仓库 .build/gather-model-cache（test.sh 默认）后跨轮复用，e5rt 只写一次。
    caches = (
        ('CLANG_MODULE_CACHE_PATH', 'clang-module-cache'),
    )
    for name, subdir in caches:
        if env.get(name):
            continue
        path = os.path.join(volume.root, subdir)
        os.makedirs(path, mode=0o700, exist_ok=True)
        env[name] = path
    return env


def exit_status(status, interrupted):
    if interrupted:
        return 128 + interrupted[0]
    if status < 0:
        return 128 + (-status)
    return status


class UsageSampler(threading.Thread):
    """后台采样卷的已用字节，记录峰值：容量规划的唯一真相（默认容量是否有余量看这条）。"""

    def __init__(self, root, interval=0.1):
        super().__init__(daemon=True)
        self.root = root
        self.interval = interval
        self.peak = 0
        # 不能叫 _stop：Python <=3.11 的 Thread.join() 会调 self._stop()，
        # 覆盖成 Event 后 TypeError，cleanup 被跳过、卷泄漏（P0-1）。
        self._halt = threading.Event()

    def run(self):
        while not self._halt.is_set():
            try:
                used = shutil.disk_usage(self.root).used
            except OSError:
                used = 0
            if used > self.peak:
                self.peak = used
            self._halt.wait(self.interval)

    def stop(self):
        self._halt.set()
        self.join(timeout=2)


def peak_percent(peak_bytes, mib):
    """峰值占容量百分比（向上取整、封顶 100；容量非正时返回 0）。"""
    capacity = mib * 1024 * 1024
    if capacity <= 0 or peak_bytes <= 0:
        return 0
    return min(100, (peak_bytes * 100 + capacity - 1) // capacity)


def run_supervised(command, env, state, interrupt):
    """起子进程（新会话 = 新进程组），等它退出；信号由 main 的 handler 统一转发。"""
    try:
        child = subprocess.Popen(command, env=env, start_new_session=True)
    except OSError as error:
        raise TestRamError('无法启动被测命令 %s：%s' % (command[0], error)) from error
    state['child'] = child
    if interrupt:
        # 起进程期间已经收到信号：按收到的信号立刻转发给新进程组。
        try:
            os.killpg(child.pid, interrupt[0])
        except OSError:
            pass
    try:
        while True:
            try:
                status = child.wait()
                break
            except KeyboardInterrupt:
                continue
    finally:
        state['child'] = None
    return exit_status(status, interrupt)


def run_plain(command):
    """不做督导：原样 exec（GATHER_TEST_RAM=0 或已在本轮卷内）。"""
    try:
        return subprocess.call(command)
    except OSError as error:
        raise TestRamError('无法启动 %s：%s' % (command[0], error)) from error


def usage(stream=sys.stdout):
    body = __doc__.split('用法：', 1)[1].split('平台：', 1)[0].strip()
    stream.write(body + '\n')
    stream.write('\n完整说明见本文件头注释。\n')


def _self_check(condition, message, checks, failures):
    checks.append(message)
    if not condition:
        failures.append(message)


def self_test():
    """纯静态自测：不建卷、不动系统盘；解析/校验/继承逻辑的负样本。"""
    checks = []
    failures = []
    memory = 64 * 1024 * 1024 * 1024

    _self_check(parse_mib('', memory) == DEFAULT_MIB, '默认容量 %d MiB' % DEFAULT_MIB, checks, failures)
    _self_check(DEFAULT_MIB == 256, '默认容量压到 256 MiB', checks, failures)
    _self_check(parse_mib('1024', memory) == 1024, '显式容量生效', checks, failures)
    for bad in ('0', '-1', 'abc', '1.5'):
        rejected = False
        try:
            parse_mib(bad, memory)
        except TestRamError:
            rejected = True
        _self_check(rejected, '拒绝非法容量 %r' % bad, checks, failures)
    too_big = False
    try:
        parse_mib('2048', 1024 * 1024 * 1024)
    except TestRamError:
        too_big = True
    _self_check(too_big, '容量不得大于物理内存', checks, failures)
    _self_check(parse_mib('  ', memory) == DEFAULT_MIB, '纯空白容量按默认处理', checks, failures)
    _self_check(ram_sectors(512) == 1048576, 'ram:// 按 512 字节扇区', checks, failures)
    _self_check(exit_status(0, []) == 0, '正常退出码透传', checks, failures)
    _self_check(exit_status(0, [signal.SIGINT]) == 130, 'SIGINT 返回 128+2', checks, failures)
    _self_check(exit_status(-15, []) == 143, '子进程被 TERM 杀返回 143', checks, failures)
    _self_check(exit_status(1, [signal.SIGHUP]) == 129, 'SIGHUP 返回 128+1', checks, failures)

    name = volume_name()
    _self_check(NAME_PATTERN.match(name) is not None, '卷名形态 %r' % name, checks, failures)
    _self_check(peak_percent(0, 512) == 0, '峰值 0%', checks, failures)
    _self_check(peak_percent(256 * 1024 * 1024, 512) == 50, '峰值 50%', checks, failures)
    _self_check(peak_percent(600 * 1024 * 1024, 512) == 100, '峰值封顶 100%', checks, failures)
    _self_check(peak_percent(1024, 0) == 0, '容量非正返回 0', checks, failures)
    _self_check(len({volume_name() for _ in range(64)}) == 64, '卷名不重复', checks, failures)

    import plistlib
    good = plistlib.dumps({'system-entities': [{'dev-entry': '/dev/disk9'}]}).decode('utf-8')
    _self_check(device_from_attachment(good) == '/dev/disk9', '解析 attach 设备', checks, failures)
    empty = plistlib.dumps({'system-entities': []}).decode('utf-8')
    rejected = False
    try:
        device_from_attachment(empty)
    except TestRamError:
        rejected = True
    _self_check(rejected, '空 system-entities 被拒绝', checks, failures)

    work = tempfile.mkdtemp(prefix='test-ram-self-')
    try:
        token = 'token-abc'
        with open(os.path.join(work, MARKER_FILE), 'w', encoding='utf-8') as handle:
            handle.write(token)
        inside = os.path.join(work, 'run')
        os.makedirs(inside)
        env = {RAM_ROOT_ENV: work, RAM_TOKEN_ENV: token, 'TMPDIR': inside}
        _self_check(inherits_test_ram(env), '继承标记被识别', checks, failures)
        outside = dict(env)
        outside['TMPDIR'] = '/tmp'
        _self_check(not inherits_test_ram(outside), 'TMPDIR 不在卷内不继承', checks, failures)
        wrong = dict(env)
        wrong[RAM_TOKEN_ENV] = 'other'
        _self_check(not inherits_test_ram(wrong), 'token 不符不继承', checks, failures)
        env_missing = {RAM_ROOT_ENV: work, 'TMPDIR': inside}
        _self_check(not inherits_test_ram(env_missing), '缺 token 不继承', checks, failures)
        volume = Volume(work, 'selftest', DEFAULT_MIB, lambda: None)
        # 外部环境可能已设 GATHER_MODEL_CACHE_DIR；自测验证的是本函数默认行为，先隔离。
        saved_model_cache = os.environ.pop('GATHER_MODEL_CACHE_DIR', None)
        try:
            child = child_environment(volume)
        finally:
            if saved_model_cache is not None:
                os.environ['GATHER_MODEL_CACHE_DIR'] = saved_model_cache
        _self_check(child.get('TMPDIR') == work + '/', '子进程 TMPDIR 指向卷根', checks, failures)
        _self_check('GATHER_TEST_SCRATCH_ROOT' not in child,
                    '不注入构建 scratch（完整构建固定落盘）', checks, failures)
        _self_check(child.get('GATHER_TEMP_ROOT') == work,
                    '子进程临时根指向卷根（覆盖 /var/folders 写入）', checks, failures)
        _self_check('GATHER_MODEL_CACHE_DIR' not in child,
                    '模型编译缓存不注入卷（跨轮复用，避免每轮 CoreML 重编译）', checks, failures)
        sampler = UsageSampler(work, interval=0.05)
        sampler.start()
        time.sleep(0.12)
        sampler_stopped = True
        try:
            sampler.stop()
        except Exception:
            sampler_stopped = False
        _self_check(sampler_stopped, '采样线程可正常停止（不覆盖 Thread._stop）', checks, failures)
        _self_check(sampler.peak >= 0, '采样峰值可读', checks, failures)
    finally:
        shutil.rmtree(work, ignore_errors=True)

    if failures:
        sys.stderr.write('test_ram.py self-test FAILED（%d/%d）：\n' % (len(failures), len(checks)))
        for failure in failures:
            sys.stderr.write('  - ' + failure + '\n')
        return 1
    print('test_ram.py self-test: OK（%d 项断言）' % len(checks))
    return 0


def main(argv):
    if not argv:
        usage(sys.stderr)
        return 2
    if argv[0] in ('-h', '--help'):
        usage()
        return 0
    if argv[0] == '--self-test':
        return self_test()
    if argv[0] == '--':
        argv = argv[1:]
    if not argv:
        usage(sys.stderr)
        return 2

    command = argv
    if os.environ.get(RAM_OFF_ENV, '1') == '0' or inherits_test_ram():
        return run_plain(command)

    # 信号 handler 从建卷之前就装上（P1-2/P1-3）：建卷窗口内 Ctrl-C 不会把
    # hdiutil/diskutil 打到一半，cleanup 期间重复信号被忽略、不会打断 detach。
    interrupt = []
    state = {'child': None}

    def forward(signum, _frame):
        if interrupt:
            return
        interrupt.append(signum)
        child = state.get('child')
        if child is not None:
            try:
                os.killpg(child.pid, signum)
            except OSError:
                pass

    previous = {}
    for number in SIGNALS:
        try:
            previous[number] = signal.signal(number, forward)
        except (OSError, ValueError):
            pass
    try:
        volume = open_volume()
        if volume is None:
            return run_plain(command)
        if interrupt:
            try:
                volume.close()
                log('released ' + volume.root)
            except Exception as error:
                log('释放失败：' + str(error))
            return 128 + interrupt[0]

        with open(os.path.join(volume.root, MARKER_FILE), 'w', encoding='utf-8') as handle:
            handle.write(volume.token)

        log('%s %s（%d MiB）' % (volume.backing, volume.root, volume.mib))
        env = child_environment(volume)
        failure = None
        status = 1
        sampler = UsageSampler(volume.root)
        sampler.start()
        try:
            status = run_supervised(command, env, state, interrupt)
        except TestRamError as error:
            failure = error
            status = 1
        finally:
            try:
                sampler.stop()
            except Exception as error:
                log('采样线程停止失败（忽略，不阻断释放）：' + str(error))
            peak = sampler.peak
            percent = peak_percent(peak, volume.mib)
            log('peak %.1f MiB / %d MiB（%d%%）'
                % (peak / (1024.0 * 1024.0), volume.mib, percent))
            if percent >= 80:
                suggested = max(1024, ((peak * 3 // 2) // (256 * 1024 * 1024) + 1) * 256)
                log('卷峰值 %d%% 接近容量；建议 %s=%d' % (percent, RAM_MIB_ENV, suggested))
            try:
                used = shutil.disk_usage(volume.root)
                full = used.free * 100 < used.total * 5
            except OSError:
                full = False
            if full and status != 0:
                log(
                    '卷容量可能不足（%d MiB 已用满）；用 %s=8192 扩容后重试'
                    % (volume.mib, RAM_MIB_ENV)
                )
            try:
                volume.close()
                log('released ' + volume.root)
            except Exception as error:
                # 释放失败不能让原始测试结果被吞掉：只升级为失败并记录原因。
                log('释放失败：' + str(error))
                if failure is None:
                    failure = error
                if status == 0:
                    status = 1
        if failure is not None:
            log(str(failure))
            if status == 0:
                status = 1
        return status
    finally:
        for number, handler in previous.items():
            try:
                signal.signal(number, handler)
            except (OSError, ValueError):
                pass


if __name__ == '__main__':
    try:
        sys.exit(main(sys.argv[1:]))
    except TestRamError as error:
        sys.stderr.write('[test-ram] ' + str(error) + '\n')
        sys.exit(1)
    except KeyboardInterrupt:
        sys.exit(130)
