# Gather 开发与贡献指南

Gather 是 macOS 26+ 的 Swift/SwiftUI 原生桌面应用。业务能力位于
`desktop/native/gather-core`，界面与应用生命周期位于 `desktop/native/gather-app`；
仓库不依赖 Node.js、Electron、浏览器渲染层或本地 HTTP 服务。

本文合并原 `TEST.md` 与 `IPC_CONTRACT.md` 的精华，测试与契约细节以本文为准；
迁移记录见 git 历史与 [ADR.md](ADR.md)。

## 环境要求

- macOS 26+、Xcode 26+（macOS 26 SDK）、Swift 6.2+；两个包均为
  `swift-tools-version: 6.2` 且显式 `.swiftLanguageMode(.v6)`。
- Capture One 仅在验证插件/导入联动时需要。
- 真实人脸推理质量、代码签名/公证/安装升级和商业性能不属于代码验收范围。

### Swift 6 并发约定（新增代码）

- 含可变状态的类由具名锁保护；跨隔离域传递标 `@unchecked Sendable`，紧贴声明写明
  「被保护字段 + 锁字段」理由（参考 `JobService`、`WalkChannel`、`DBConnection`）。
- 全 `let` 类型可直接 `Sendable` / `@unchecked Sendable`（注明「零可变」）。
- 禁止在 `async` 上下文直接 `NSLock.lock()/unlock()`：把临界区抽进
  `private func xxxLocked(...)` 同步辅助方法。
- 禁止用 `@preconcurrency import` / `nonisolated(unsafe)` 掩盖诊断；全局可变状态改为
  「锁盒子 + 计算属性」（参考 `GatherLocalization.appLanguage`、`CaptureOneBridge.shared`）。
- 有界并发统一走 `batchAsync`（`GatherPersistence/Support/BatchRunner.swift`），共享收集状态收进锁盒子
  （参考 `MetadataCollector`、`PhaseOneCollector`）。

## 目录结构

```text
desktop/native/
├── gather-core/                     # 6 个库 target + GatherTestSupport 夹具
│   ├── Sources/GatherProtocol/      # 值类型、16 个域 API 协议、GatherErrorCode、路径策略
│   ├── Sources/GatherPersistence/   # SchemaCurrent、Database、Repositories
│   ├── Sources/GatherDelivery/      # DeliveryCoordinator、写回、XMP 文件锁
│   ├── Sources/GatherAnalysis/      # Face/Image/Concurrent/Similarity
│   ├── Sources/GatherApplication/   # Services 编排、JobService、WorkflowRegistry
│   ├── Sources/GatherMetadataIO/    # XMP/JPEG/IPTC 写盘（#1 从 Host 抽出）
│   ├── Sources/GatherSchema/        # schema 导出可执行
│   ├── Sources/GatherCoreBenchmarks/ + GatherFaceBenchmarks/
│   ├── Tests/GatherTestSupport/     # makeTestDB 等共享夹具
│   └── Tests/GatherCoreTests/
├── gather-app/                      # 4 个源码 target（+ GatherAppTests 测试 target）
│   ├── Sources/GatherUI/            # 页面/状态层/本地化资源（en/zh-Hans lproj）
│   ├── Sources/GatherPreviewData/   # DEBUG-only 预览数据与 API 替身（#13 从 GatherUI 拆出）
│   ├── Sources/GatherHost/          # AppComposition、AppRuntime、Live*API、RootView、菜单
│   ├── Sources/GatherApp/           # @main
│   └── Tests/GatherAppTests/
docs/                                # 当前文档（历史快照已清理，见 git 历史）
```

## 本地开发

### 测试

```bash
# 本地入口：core 并行主批 + 进程级状态套件串行批；app 并行
./scripts/test.sh core
./scripts/test.sh app
./scripts/test.sh all

# 排障/串行：--no-parallel；超时与日志：TEST_TIMEOUT / TEST_LOG
./scripts/test.sh core --no-parallel
TEST_TIMEOUT=1800 TEST_LOG=/tmp/gather-tests.log ./scripts/test.sh app
# 清理 >1 天的测试残留：gather-*/SFace_*、工具链 scratch、测试 UserDefaults plist（只统计，--apply 才删）
./scripts/test.sh --clean-temp [--apply]
```

- `scripts/test.sh` 只做编排：core 中 `LoggerTests` / `TraceLoggingTests` /
  `LogFileSinkTests` / `ReadPoolTests` 改动进程级日志或慢事务阈值，脚本自动扫描后放进
  第二遍串行跑（`--skip-build`）；其余并行，app 也并行。`scripts/test.sh` 与 CI 共用
  `scripts/run-swift-tests.sh` 的参数/日志/看门狗口径（拒绝本地绿、CI 红）。
- `test.sh all` **默认两个包并行**（core ∥ app，各自 `.build`；总墙钟 ≈ max(core, app) + 督导开销，
  实测 14.2–14.4 s → 11.4–11.7 s）。回退串行：`GATHER_TEST_SERIAL_PACKAGES=1`（或 `--no-parallel`）。
  两包同时在跑时 `GATHER_TEST_TEMP_MULTIPROCESS=1` 会让 `TempHygiene` 的退出清理只删本进程登记项，
  避免先退出的包误删另一包正在用的临时目录；未登记残留由 `test.sh` 的 EXIT trap 兜底。
- 单例或共享状态排障用 `./scripts/test.sh <core|app> --no-parallel`（或 `TEST_SERIAL=1`），不必记两套命令。
- **默认跑在一次性内存卷里**（2026-12-08 起，参考 dsh-chamber 的 `scripts/lib/test-ram.mjs`）：
  `scripts/test.sh` / `scripts/run-swift-tests.sh` / `scripts/test-shard.sh` / `scripts/profile-tests.sh`
  （手工验收入口 `scripts/validation/run-v1-fixtures.sh` 同口径）先把入口整体交给 `scripts/lib/test_ram.py` 督导——macOS 上建一块 APFS 内存盘（默认 256 MiB），把
  `$TMPDIR` / `TMP` / `TEMP`、`CLANG_MODULE_CACHE_PATH` 与 `GATHER_TEMP_ROOT` 指进去；正常退出与
  Ctrl-C 都会强制 detach（最多重试 5 次），因此本轮**一次性写入面**
  （clang 模块缓存、测试临时目录、跨进程锁/导出钩子/打印预览等运行时临时文件）零落盘、零残留。
  模型编译缓存**固定落 `.build/gather-model-cache`**（跨轮复用）：CoreML 每编译一次会把约 37 MB
  e5rt 图缓存写到 `~/Library/Caches/swiftpm-testing-helper`（卷外），卷内缓存每轮冷 = 每轮重编译；
  固定磁盘后只写一次（详见 docs/design/coreml-cache-analysis-2026-12-08.md）。
  `GATHER_TEMP_ROOT` 是 2026-12-08 补的口子：macOS Foundation 的 `FileManager.default.temporaryDirectory`
  不读 `TMPDIR`（恒为 `/var/folders/.../T`），所以生产与测试统一走 `GatherProtocol.TemporaryPaths.directory()`
  （测试侧再包一层 `GatherTestSupport.testTempRoot()`；已迁移 152 处测试调用与 5 处生产临时路径），
  `/var/folders` 下的写入因此也进卷。仍不可重定向的：CoreML/Espresso 图缓存
  （`~/Library/Caches/swiftpm-testing-helper`）、UserDefaults plist、AppKit 系统缓存。Gather 受控的
  临时路径（测试临时目录 + `TemporaryPaths`）零落盘；工具链 scratch 与 CoreML 仍会写系统盘。
  CI 的 gather-core/gather-app 默认设 `GATHER_TEST_RAM=0`（runner 磁盘一次性、收益≈0，且 hosted
  runner 的 hdiutil 权限未验证）；本地默认开卷，CI 需要复现内存卷时改回 `1`。细则：
  - 回退：`GATHER_TEST_RAM=0 ./scripts/test.sh core`（整轮走真实 `$TMPDIR`）。
  - 扩容：`GATHER_TEST_RAM_MIB=1024 ./scripts/test.sh core`（必须为正整数且小于物理内存；并行套件
    报 ENOSPC 时调大）。
  - 构建产物（两个包的 `.build`）**固定留磁盘**：完整构建/全量重建永不进内存卷（256 MiB 也装不下
    1 GB 级构建；增量构建的写入远小于全量重建）。督导器只搬一次性写入面。
  - 只打印/只清理不建卷：`--clean-temp`、`--help`、`--dry-run`、`--self-test`。
  - 自测：`python3 scripts/lib/test_ram.py --self-test`（32 项断言：解析/校验/继承负样本/信号退出码/采样线程/构建不注入卷/临时根注入/模型缓存不注入卷；不建卷；已在 Python 3.9.6 与 3.14.5 验证）。
  - 峰值：督导器每次退出打印 `[test-ram] peak X MiB / Y MiB（Z%）`。实测（2026-12-08，18 核
    M 系列）：core 全量 38–72 MiB、app 2–34 MiB、`test.sh all` 13–70 MiB——默认 256 MiB 下约
    15–28% / 1–14% / 5–28%，仍有 3–4× 余量；峰值 ≥80% 时督导器自动提示扩容。
  - 失败日志：内存卷会随督导卸载，缺省日志（`test.sh` 的 TEST_LOG 缺省、`run-swift-tests.sh` 无
    `RUNNER_TEMP`、`test-shard.sh` 失败保留、`profile-tests.sh` 保留现场）统一落
    `$ROOT/.gather/{test-logs,shard-logs,profile-logs}/`（已 gitignore），失败后仍可复核。
    `test.sh all` 并行时显式 `TEST_LOG` 会派生 `<name>-core.log` / `<name>-app.log`；
    非督导（`GATHER_TEST_RAM=0`）并行会在两包退出后兜底一次系统 temp/plist 清理；该兜底会扫
    共享系统 temp，同机并发非督导 run 不推荐（可能互删，需串行或改用内存卷）。
  - 残留恢复（SIGKILL 等无法清理时）：`hdiutil info | grep GatherTests` 找设备后
    `hdiutil detach <device> -force`。
- **CI 与本地共用同一个测试执行器**：CI 两步只调 `scripts/run-swift-tests.sh core|app`（固定串行 +
  `--explicit-target-dependency-import-check error` + 日志落盘 + 20 分钟看门狗 + 失败摘要）；
  `scripts/test.sh` 复用同一套 env 口径。CI 串行的原因：macOS runner 只有 3–4 vCPU，进程内
  并行 + 阻塞型锁会耗尽协作线程池（2026-10-29 复盘见 ci.yml Core tests 步骤注释）。`warnings`
  （Sources `-warnings-as-errors`，2026-12-08 从测试 job 拆出）、gather-core / gather-app 三个 job
  并行执行（无依赖），release 依赖 gates + warnings + 两个测试 job。拆出的原因：warnings 与
  `swift test` 编译 flags 不同，同 job 串跑会让 SwiftPM 全量重编两遍（实测 core job 543 s 中 452 s 是构建）。
- 默认套件只验证正确性；CoreML/Vision 模型推理/真实照片与质量基线是手动 opt-in：
  `GATHER_MODEL_TESTS=1`、`GATHER_FACE_FIXTURE`、`GATHER_TEST_MATRIX_STEPS=200`；
  例外：`FaceKwService.analyze` 集成测试默认会跑，首次经 `.build/gather-model-cache` 编译一次 SFace
  （不再每轮重编译；见 docs/design/coreml-cache-analysis-2026-12-08.md）；
  benchmark 用 `gather-core-benchmarks --quality/--margin/--smoke/--incremental`
  （内置阈值，退出码即结论）。
- `swift test` 的 `N tests passed` 包含 skip；报告口径写成「声明 N / skip S / 有效执行
  N−S」。skip 元数据（owner/到期/原因）由 `check-test-catalog.sh --strict` 校验。
- 测试期间不出现可见窗口或系统面板：真实挂载用例的宿主 NSWindow 置 `alphaValue = 0`
  （`WorkspaceVisibilityTests` 守卫）；`NSOpenPanel`/`NSSavePanel`/`NSAlert` 只由手工
  验收触发。
- **性能剖析（macOS）**：`scripts/profile-tests.sh core|app [--parallel] [--top N]` 跑一次
  `swift test`，同时采集 `/usr/bin/time -l`（real/user/sys/max RSS）与 Swift Testing 事件流，
  输出每测试耗时 Top N、按 suite 聚合耗时与总耗时/RSS；`PROFILE_KEEP=1` 保留现场。
  分片：`scripts/test-shard.sh core|app <N>` 按顶层 @Suite/@Test 单元轮转生成 `--filter`，
  每片串行执行并汇总耗时（用于大套件拆分与 CI 并行评估）。两个工具在 Linux 只支持
  `--dry-run/--self-test`（参数装配与解析器/分片器负样本自测），真实剖析需 macOS。
  CI 通过 `TEST_EVENT_STREAM=<path>` 可让 `scripts/run-swift-tests.sh` 产出事件流（默认关闭）；
  `scripts/audit-test-costs.py`（report-only，非门禁）静态扫描测试成本代理（真实库打开/临时
  IO/固定 sleep/Process/Vision/大图像），`--json` 可做优化前后对比；其 score 仅用于排序，
  不代表真实耗时。
- 测试/编译成功只证明链路可构建可执行；真实照片、人脸推理质量、签名公证、商业性能
  与 GUI 行为（窗口生命周期、面板焦点、C1 联动）是明确排除的外部证据，不能用自动化
  绿灯替代。

### 构建与发布

日常不组装 `.app`；完整 bundle 只在发布/打包时执行：

```bash
./desktop/native/build.sh        # 产物 release/Gather.app（OUTPUT_DIR 可覆盖）
```

- 脚本只构建 GatherApp（gather-core 经 path 依赖在 app 的 `.build` 内联构建；旧的独立 core 包构建已删除，
  每次发布省 1–3 分钟），并在存在 Capture One SDK 时按 `GATHER_ARCHS`
  逐切片构建 `GatherLink.coplugin`；组装前断言内置 `FaceModels/SFace.mlpackage` +
  `manifest.json` 与两套非空 `Localizable.strings`。
- 默认不签名；`CODESIGN_IDENTITY` 存在时才签（hardened runtime +
  `desktop/native/Gather.entitlements`，签后复核 entitlement 进入签名）。

| 变量 | 语义 |
|---|---|
| `GATHER_ARCHS` | `universal` / `arm64` / `x86_64`；不设 = SwiftPM 主机默认。universal 用 `lipo -archs` 断言双切片。 |
| `GATHER_VERSION` | 未设回退 `git describe --tags --abbrev=0`，再回退 Info.plist 的 `3.0.0`；写入 `CFBundleShortVersionString`。 |
| `GATHER_BUILD_NUMBER` | 未设用 `git rev-list --count HEAD`；写入 `CFBundleVersion`（只允许数字与点）。 |
| `CODESIGN_IDENTITY` | Developer ID Application 身份；先签嵌套项再签主 bundle，`--timestamp` 是公证硬要求。 |
| `GATHER_NOTARIZE=1` | `ditto` → `notarytool submit --wait` → `stapler` → `spctl`；凭据取 `GATHER_NOTARY_PROFILE` 或 Apple ID 三件套，缺省时本地 skip。 |
| `GATHER_RELEASE=1` | 发布门：版本、universal、Developer ID、公证凭据、插件任一缺失即 exit 1。 |
| `GATHER_SWIFT_FLAGS` | 追加给 `swift build` 的额外参数（默认空）。外层已有沙箱时（CI runner / 容器 / 受限桌面）需要 `--disable-sandbox`，否则 SwiftPM 自带的 `sandbox-exec` 会报 `sandbox_apply: Operation not permitted`。 |
| `GATHER_SKIP_APPINTENTS_METADATA=1` | 跳过 App Intents 元数据提取（只用于本地排障；产物缺 `Metadata.appintents`，Shortcuts 看不到动作，发布模式不应使用）。 |

- `release/Gather.app/Contents/Resources/build-info.json` 记录 version / build /
  commit / dirty / archs / plugin / minos / sdk 等固定键序字段，不含时间戳。
- 发布产物是 universal + 签名 + 公证。CI release job 只在 `v*` tag 或
  `workflow_dispatch` 时运行（`needs: [gates, warnings, gather-core, gather-app]`，要求 macOS 26 SDK）。
  授权 SDK 不在仓库内；release job 先跑 `Preflight licensed Capture One SDK`（缺 SDK/Makefile
  直接 fail-fast 并指向 self-hosted runner），真实签名、公证与 Gatekeeper 验收只能在具备
  条件的机器或 release runner 上完成。release job 的实际运行环境需 self-hosted macOS 26 +
  Xcode 26+ + 授权 C1 Plugin SDK（hosted `macos-26` 会在 preflight fail-fast），签名/公证凭据
  通过 secrets 注入。
- 最终产物由 CI 的 `Verify release zip` 步骤解包验收（`scripts/verify-release-bundle.sh`）：
  sha256、包布局、版本/部署目标/图标、app 与插件的双切片/minos/SDK、`Metadata.appintents`
  （唯一实现，复用 `check-appintents.sh`）、build-info 语义、`codesign --verify --deep --strict`
  + Developer ID/hardened runtime/timestamp/entitlements、`stapler`/`spctl`；任一步失败即拒绝发布。
  `scripts/verify-release-bundle.sh --self-test` 可在 Linux 上跑（伪造 bundle 的 fail-closed 负样本，
  已接入 CI gates job）。
- `desktop/native/Gather.entitlements` 只声明
  `com.apple.security.automation.apple-events`（Capture One 桥接）。**不开启 App
  Sandbox**：当前签名/运行模型没有沙盒容器，沙盒化需要单独的容器迁移与
  `files.*` entitlement。

#### App Intents / Shortcuts 元数据（Wave3 收尾）

SwiftPM 不会执行 Xcode 的 `ExtractAppIntentsMetadata` 构建步骤，裸 `swift build`
组装的 `.app` 因此没有 `Contents/Resources/Metadata.appintents`，Shortcuts.app 也就
看不到 Gather 的 6 个动作。`desktop/native/build.sh` 在 app 组装完成、签名之前补这一步：

- 实现：`scripts/build-appintents-metadata.sh`（不是产品运行时逻辑）
  1. 找出 `Sources/GatherApp` 里含 `AppIntent`/`AppShortcutsProvider` 的源文件；
  2. 逐个用 `swiftc -Xfrontend -emit-const-values-path` 生成 `.swiftconstvalues`
     （等价 Xcode 的 `SWIFT_ENABLE_EMIT_CONST_VALUES`）；
  3. 调 `xcrun appintentsmetadataprocessor --compile-time-extraction`，输出
     `<app>/Contents/Resources/Metadata.appintents/`。
- 依赖：Xcode 14+（`xcrun --find appintentsmetadataprocessor`）。缺工具、缺 SDK、
  缺 SwiftPM Modules、const-values 为空、processor 无产物都会打印具名原因；
  `GATHER_RELEASE=1` 下直接 exit 1，本地构建只告警并继续（Shortcuts 不可发现）。
- 自检（需要已组装的 app，不是门禁脚本）：

  ```bash
  ./desktop/native/build.sh
  ./scripts/check-appintents.sh                    # 默认检查 release/Gather.app
  ./scripts/check-appintents.sh --app /path/Gather.app
  ```

  输出会列出 `Metadata.appintents` 的 version、actions 标识与 autoShortcuts 数；
  默认强制校验全部 6 个 intent（`CreateWorkspaceAndImportIntent`/`ExportWorkspaceIntent`/
  `WritebackWorkspaceMetadataIntent`/`WorkspaceStatusIntent`/`QueryPhotosIntent`/
  `RatePhotosIntent`）齐全（缺一即 exit 1）；`build-appintents-metadata.sh` 的自检已改为直接调用
  该脚本，不再维护第二份 intent 清单。

Shortcuts.app 端到端验收步骤：

1. 构建并确认 `release/Gather.app/Contents/Resources/Metadata.appintents/extract.actionsdata`
   与 `version.json` 存在；
2. `./scripts/check-appintents.sh` 通过（列出 intent 标识，默认强制校验全部 6 个）；
3. `open -n release/Gather.app`，等待应用完成启动（首次可配合
   `--data-dir`/`GATHER_APPLICATION_SUPPORT_DIR` 使用隔离库）；
4. 打开 Shortcuts.app → 新建快捷指令 → 搜索 "Gather"：应能看到「新建工作区并导入」
   「按工作区导出」「按工作区写回元数据」「查询工作区状态」「查询照片」「设置照片评级/标记」
   6 个动作（App 快捷指令短语里也应出现，如「用 Gather 新建工作区」「用 Gather 查询照片」）；
5. 跑一次「查询工作区状态」（填已有工作区 ID）：应返回名称/照片数/XMP 队列；
   若 Gather 未启动，动作应报「Gather 尚未完成启动」而不是静默失败。

> 只索引已安装 `.app` 的 Metadata.appintents：裸 `swift build` 产物、未组装的目录、
> 被替换前的旧 bundle 都不会出现在 Shortcuts 里。替换 app 后若列表未刷新，可重启
> Shortcuts.app（或 `killall Shortcuts`）再试。Shortcuts 优先索引标准位置的应用；
> `release/Gather.app` 没出现在列表时，把 app 拷到 `/Applications`（或
> `~/Applications`）后重新打开 Shortcuts 再验收。

### 隔离数据目录（QA/实机验收）

默认数据目录是 `~/Library/Application Support/Gather`。实机验收建议用独立目录，
避免旧库 fail-closed 或污染真实数据：

```bash
defaults write com.gather.desktop.native GatherApplicationSupportDirectory /tmp/gather-acceptance
open -n release/Gather.app
defaults delete com.gather.desktop.native GatherApplicationSupportDirectory
```

也可用 `--data-dir <path>` 或 `GATHER_APPLICATION_SUPPORT_DIR`；三者都只在显式设置时
生效，生产默认路径不变。

## 架构约定

```text
SwiftUI（GatherUI：页面 / ViewModel / LanguageStore）
  ↓ AppServices（16 个域 API / 195 个类型化方法，同进程直连）
GatherHost（AppComposition 组合根、AppRuntime、Live*API）
  ↓
GatherApplication（服务编排；交付在 GatherDelivery）
  ├── GatherPersistence：SQLite WAL + SchemaCurrent
  │     （57 表 / 461 列 / 87 索引 / 84 外键，user_version=1）
  ├── GatherAnalysis：图像读取、Vision 人脸、RAW/ImageIO 解码
  ├── GatherMetadataIO：XMP/JPEG/IPTC 写盘（#1 从 Host 抽出，只被宿主装配）
  ├── WorkflowRegistry：8 条 job workflow（#3 从 Host 回迁）
  ├── JobService（可恢复任务：executor + checkpoint + dedupeKey）
  └── DeliveryCoordinator：deliveries 写回（重试 / 冲突 / 重启恢复）
```

### 页面与路由

- `RootView`（`GatherUI/Shell/RootView.swift`）只保留依赖、`@State` 与 modifier 接线；
  导航/侧栏/工具栏/详情/通知由 `RootShell*.swift` 拆分承载。页面按目的地**条件构建**，
  `NavigationSplitView` 负责侧栏材质与选中语义。
- 会话页由 `GatherUI/Shell/SessionPageHost.swift` 按 `SessionPage` 分发 ViewModel；
  session 切换用 `.id("session-page-\(sessionId)-\(page.rawValue)")` 保留身份。
- 页面生命周期（`setVisible` / `shutdown`）走 `SessionWorkspace` 的
  `SessionPage → SessionPageModel` 注册表（`Support/SessionPageModel.swift`）：
  会话级隐藏、页面级隐藏、close 三处扇出都是迭代，新增页面只需在
  `SessionWorkspace.init` 登记一次；漏登记由 debug `assert` +
  `WorkspaceVisibilityTests` 的注册表用例兜住。视图构造与标题仍是穷尽 switch。
- 工作区状态由 `SessionStore`/`SessionWorkspace` 持有（每会话一套 + LRU），入口意图经
  `WorkspaceIntent` 取用即清。
- Jobs、Settings、Face Keywording、Duplicates、Culling、Export、Control Center 均为
  SwiftUI 原生页面。

### 数据与任务

- SQLite 用 WAL；唯一建库入口是 `Database.open(at:)`：新库按
  `SchemaCurrent.createSQL` 单事务建库并写 `PRAGMA user_version = 1`。只有空库与当前
  版本可直接使用；旧版本、版本更高、版本 0 有表、形态不符、非 SQLite 文件默认 fail
  closed。开发重置策略才把 db/-wal/-shm 改名为 `<db>.incompatible-<ts>` 后重建
  （ADR-005/006）。
- 导入创建 session、写入照片资产后提交 `metadata.scan`。全树、指定路径和工作区
  扫描各有独立标识，目录监听还携带事件代次。新扫描独立排队，显式重试沿用原任务的
  请求。同一会话一次只执行一个索引任务，目录游标在任务持久化后推进。
- 元数据写回经 `DeliveryCoordinator` + `deliveries/delivery_sessions/delivery_items/
  delivery_intents`，支持失败重试、冲突处理和重启后恢复。
- Capture One 按写盘照片快照分批重载，复读可核对的评分和色标。全部目标通过且交付
  修订仍一致时写入回执。XMP 附属文件和内嵌 XMP 共用整数星级编码。升级时清理待
  确认交付的旧回执，新链接的共享交付需要当前会话重新重载。
- 文件操作必须使用数据库中已授权的资产路径；删除、移动和覆盖类操作需要显式确认。
- 重复资产按逻辑资产处理，避免 RAW/JPEG 配对造成重复分析或重复写回。

### 原生边界

- 应用不包含 WKWebView、JavaScriptCore、React、TypeScript IPC 或 Electron 主进程。
- 类型化 API 只接受明确输入；非法/未知输入返回可诊断错误，不应静默成功。
- UI 不直接持有数据库连接或执行任意文件路径操作；服务层负责授权和事务边界。

## 本地化

- `L10n`（`Support/L10n.swift`）：**key 即中文文案**；渲染期携带 `language`，经
  `Bundle.module` 的 `.lproj` 查表，未命中回退 key。`L10nStringCache` 按
  (language, key) 缓存查表结果。
- 新增文案调 `l10n("中文文案")` 并补 `en.lproj/Localizable.strings`；禁止新增
  `GatherLocalization.l(` 调用（Cut 4 已 codemod 到 0）。
- 错误码一律以 `GatherErrorCode` 从服务层抛出，UI 经 `errorText` / `message(for:)`
  映射，不直接展示 rawValue；错误码与 `errorMessages` 表逐项对齐，缺失即测试红。
- 语言持久化：`settings.ui_language` 是唯一真相源；`LanguageStore` 更新内存并广播
  `languageChanged`。菜单单轨（只有 SwiftUI `.commands`），标准菜单项跟随系统语言。
- 孤儿键：`LocalizationParityTests` 断言 en 表无代码未引用键（allowlist 仅测试构造）。
- **中文表只有占位**：`zh-Hans.lproj` 是 9 条占位键（中文即 key，运行时直接回退），
  `en.lproj` 才是唯一翻译表。因此"中文覆盖率"不在门禁范围；新增文案必须补 en，
  否则英文界面回落中文（parity 用例会红）。

## HIG 约定

- 语义字号：`.largeTitle`（页头）、`.title3.weight(.semibold)`（区块）、
  `.headline`/`.callout`/`.caption`（正文与辅助）；数值用 `tabular-nums`。
- 主操作走系统 `Button` + 根视图 `.tint(GatherTheme.primary)`；破坏性操作用
  `role: .destructive` + `confirmationDialog` 双确认，高频确认由 `Confirmed<T>` 承担。
- 常驻隐藏页 `.accessibilityHidden(!isVisible)`；图标按钮补 `.accessibilityLabel`；
  动画跟随 `accessibilityReduceMotion` 降级。
- 颜色/圆角/间距统一取 `GatherUI/DesignSystem/Tokens/GatherTheme.swift`，卡片统一 `gatherCard()`，
  禁止内联色值字面量。

## 性能

- **性能反模式 ratchet（门禁清单中的 `check-perf-ratchet.sh`；当前门禁 24 道）**：`scripts/check-perf-ratchet.sh` 统计
  `desktop/native/*/Sources/**/*.swift`（Tests 不计）的 9 类「一次性昂贵构造/内联链」行数：
  `raw_date_formatter` / `raw_iso_formatter` / `raw_json_encoder` / `raw_json_decoder` /
  `raw_json_encode_chain` / `raw_json_decode_chain` / `raw_regex_compile` /
  `raw_byte_formatter` / `blocking_sleep`（两条 chain 统计 `JSONEncoder()`/`JSONDecoder()`
  后立即 `.encode/.decode` 的内联回潮形态；`blocking_sleep` 已归零 = 零容忍）。基线在
  `docs/baselines/perf-baseline.json`，只降不升；指标回落时用 `--write-baseline` 收紧（确需扩张必须
  `--allow-growth` 并在 `docs/cleanup-backlog.md` 记账）；`./scripts/report-baseline.sh` 的性能段同步输出
  这 9 项 current/baseline/status。**新增热点代码必须复用既有共享缓存**：
  `DisplayDateFormatters`（GatherUI/Support/DateFormatting.swift）、`JSONValueCoding`、
  `RepoJSONCoding`、`RepositoryDateFormatters`，以及 `Synchronization.Mutex` 锁盒子内的
  `NSRegularExpression` 缓存；不要新造裸构造点。
- **SQLite 基准（开发工具，非门禁、不进 CI）**：`python3 scripts/perf-sqlite-bench.py
  [--rows 20000] [--compare] [--repeats 31]` 从 `SchemaCurrent` 的真实 DDL 建内存库
  （校验 57 表 / 87 索引 / 84 外键），固定 seed 合成数据后跑热点查询（warm + median）与
  `EXPLAIN QUERY PLAN`；`--compare` 输出旧/新 SQL 的 A/B 与加速比。只依赖 python3 标准库，
  Linux / macOS 均可跑；数字受机器与 IO 影响，只用于相对比较。
- **SQLite 默认 PRAGMA（round-4）**：文件库连接（读写连接、只读池、备份校验连接）默认
  `PRAGMA mmap_size=256MB`（单连接映射上限，不是预分配；`:memory:` 跳过，设置失败 warn 后
  保留 SQLite 自身值；运行期间请勿原地截断/改写数据库文件——mmap 映射下外部截断有 SIGBUS
  风险，仓库内 restore/reset 均先 close 再换文件）。~~`Database.close()` 在最终关闭前 best-effort 执行 `PRAGMA optimize`~~
  （2026-11-18 独立评审 CORE-02 后移除：写 ANALYZE 破坏只读 CLI 语义、耗时无上界、收益接近零；
  如需刷新统计可在维护流程显式执行，当前无自动任务）。
- **启动阶段计时**：每次冷启动成功/失败各一行日志（7 阶段、0.1ms 精度），格式
  `startup phases: total=<ms> firstScene=<ms> restore=… dbOpen=… composition=… languageSeed=…
  runtimeStart=… embeddingPrep=… wire=…`。`firstScene` = 启动入口 → scene 首次发布的墙钟上界；
  其余为阶段自耗时（`languageSeed` 与 `runtimeStart` 并行、各自计时），无逐帧成本，是 macOS
  启动实测的数据入口。
- **测量口径**：绝对耗时/帧率/内存须在 macOS 上用 Instruments（Time Profiler、SwiftUI、
  Allocations）与 `./scripts/test.sh core|app` 复测；Linux 侧 A/B 探针（独立 Swift 探针、
  `perf-sqlite-bench.py`）只作相对指标与语义对拍，不能当作 macOS 运行时证据。

## 门禁

CI 的 `boundary` / `gates` / `warnings` / 两个测试 job 执行以下命令（本地手动跑同一组；
`check-warnings` 在独立的 warnings job 内，与两个测试 job 并行）：

```bash
./scripts/check-no-legacy.sh             # 无 Legacy/兼容层、WebKit/JS、Electron；app 无 JSONSerialization
./scripts/check-cleanup-ratchet.sh       # 9 个清理指标不超 docs/baselines/cleanup-baseline.json（新增 try_bang/as_bang/fatal_error 零基线、nonisolated_unsafe ≤4）
./scripts/check-layering.sh              # 依赖方向（UI 不 import Persistence/Domain/Analysis/Delivery/Host）
./scripts/check-domain-events.sh         # 域事件：通道名只在 2 个文件、发布点与域字面量在登记表内（#11）
./scripts/check-domain-writes.sh         # 写路径必发域：叶子写函数必须发域 / 显式 none + 理由（#11 R3）
./scripts/check-protocol-surface.sh --strict
./scripts/check-duplicate-symbols.sh --strict
./scripts/check-test-catalog.sh --strict # 测试文件头注释 / skip 元数据
./scripts/check-select-star.sh --strict
./scripts/check-preview-surface.sh --strict
./scripts/check-coded-errors.sh
./scripts/check-backlog-evidence.sh
./scripts/check-design-system.sh
./scripts/check-repo-hygiene.sh          # 仓库层卫生 8 节：bash -n/执行位/CRLF、.editorconfig、Markdown 链接、本地化表、无缓存产物、shellcheck（-S warning，缺失即 FAIL，需预装）、本地化用法守卫、SwiftPM 包集合（恰为 2 个）
./scripts/check-docs-facts.sh            # 文档事实：README/docs 的基线数字须与源码计算一致（targets/域 API/schema/en key/门禁数）
./scripts/check-perf-ratchet.sh          # 性能反模式构造点只降不升（9 指标；基线 docs/baselines/perf-baseline.json，--write-baseline 收紧）
./scripts/check-lock-order.sh --strict    # G0 锁序：GatherDelivery 的 transaction 块内禁止 XMPFileLock/文件端口（DB→XMP 反向锁序零容忍，基线 0 违规）
./scripts/check-import-graph.sh --strict  # G1 target 依赖边/import 图：未声明 import + target 级 SCC 环 + 基线外新增 target/依赖边
./scripts/check-module-size.sh --strict   # G2 模块规模：Sources LOC/最大文件 LOC 只降不升（--allow-growth 需记账）；Tests 规模与文件数上涨只告警
./scripts/check-concurrency-whitelist.sh --strict # G3 并发标注白名单：@unchecked Sendable/nonisolated(unsafe) 的 file:type 位置只减不增（当前 60/4）
./scripts/check-layer-symbols.sh --strict # G4 Application 符号级越界：DBConnection/Database(/SQLite3/CSQLite 白名单（MaintenanceService 的 VACUUM 按 ADR-035 登记例外，其余新增即红）
./scripts/check-public-surface-app.sh --strict # G5 app public 面：四 target 的 public 类型数（含缩进/嵌套与属性前缀声明）/声明行 + API protocol requirement 行只降不升
./scripts/check-port-row-surface.sh --strict # G6 端口/行类型表面：Persistence 端口与 requirement 方法数（增长需 --allow-growth）、无**有效** fake 端口数（fake 需被测试引用）/ public 行类型数 / Application 对 Persistence 行类型引用数只降不升、DBRow 外溢必须 0；台账 docs/baselines/port-row-surface-baseline.json
./scripts/check-warnings.sh core        # core Sources -warnings-as-errors（CI 的 warnings job）
./scripts/check-warnings.sh app         # app Sources -warnings-as-errors（CI 的 warnings job）
```

push 前本地预检（与上面同一套门禁，本机 18 核实测约 45–65s；macOS 自带 bash 3.2 也可跑）：

```bash
./scripts/preflight.sh                  # 23 道静态门禁 + 15 个 self-test + hook 语法，顺序与 CI 一致
./scripts/preflight.sh --with-warnings  # 追加 check-warnings core/app（需要本机构建）
git config core.hooksPath .githooks     # 启用 pre-push 自动跑（git push --no-verify 可绕过）
```

本机没装 shellcheck 时，preflight 自动把 gitignored 的 `.gather/shellcheck` 前置到 `PATH`；
CI 侧用 ubuntu-latest 预装的 shellcheck。命名刻意不用 `check-*.sh`：`check-docs-facts.sh`
会把 `scripts/check-*.sh` 计成门禁脚本数，新增 check-all.sh 会让「24 道门禁」失配。

门禁与扫描以当前工作树为准；未暂存的删除仍会被 `git ls-files` 列出，不能据此判断
文件仍然存在。

文档基线数字用只读事实报告取（**不是门禁**、不接入 CI；口径与各门禁一致）：

```bash
./scripts/report-baseline.sh  # 只读事实报告（非门禁）：targets / API / 测试声明 / 本地化 / schema / protocol / cleanup / 性能 ratchet（9 指标）基线
```

### 门禁基线布局（2026-11-18 精简：12 → 7 文件）

所有 ratchet 门禁的冻结快照集中在 `docs/baselines/`（不再散落在 `docs/` 根目录）；它们是**机器输入而非文档**，不要手工编辑，统一用对应门禁的 `--write-baseline`（默认拒涨；确需扩张加 `--allow-growth` 并在 `docs/cleanup-backlog.md` 记账）。统一 schema=2，不再写 `generated_at`（减少重钉 diff 噪声）。

| 文件 | 读取者 | 内容 |
| --- | --- | --- |
| `structure-baseline.json` | G0–G5（`check-structural-gates.py` 共享实现） | `gates.lock-order` / `gates.import-graph` / `gates.module-size` / `gates.concurrency-whitelist` / `gates.layer-symbols` / `gates.public-surface-app` 六个 section，语义与旧独立文件一致 |
| `surface-baseline.json` | `check-protocol-surface.sh` | `gates.protocol-surface`（Protocol 公开面总量）+ `gates.protocol-surface-modules`（5 模块公开面） |
| `cleanup-baseline.json` | `check-cleanup-ratchet.sh` | 9 个清理指标（try?/try!/as!/fatalError/unchecked Sendable/nonisolated unsafe 等） |
| `perf-baseline.json` | `check-perf-ratchet.sh` | 9 个性能反模式构造点 |
| `design-system-baseline.json` | `check-design-system.sh` | 8 个 design token 指标 |
| `port-row-surface-baseline.json` | `check-port-row-surface.sh` | G6 指标 + 44 条端口准入台账 |
| `test-catalog-baseline.json` | `check-test-catalog.sh` | 测试目录 ratchet：@Test/@Suite/断言声明数 + skip 站点数（4 指标，删除用例走 `--write-baseline`） |
## 类型化 API 契约

- 16 个域协议 / 195 个方法（`GatherProtocol/API/*API.swift`）。旧 118 条字符串命令已
  删除，历史映射见 git 历史。
- **破坏性操作**只接收 `Confirmed<T>`：类型层面禁止裸 Bool；UI 必须在真实确认弹窗
  分支构造。
- 输入类型在 `init`/`decode` 完成非空、长度、枚举、范围与数量上限校验；非法输入抛
  `GatherError.invalidParameter`（字段名进 params）。
- 路径授权由 `PhotoPathPolicy.requireKnown/filterKnown` 承担；未授权路径抛
  `PHOTO_NOT_FOUND`，不得退化为任意文件读取。
- 分页：`CullingAPI.page` 按**逻辑资产**分组（`COALESCE(asset_id, id)`），
  `afterRowId`/`nextRowId` 是不透明 keyset 游标，`total` 按逻辑资产计数。
- 事件：`GatherEventCenter.shared.wire(jobService:)` 推送 `jobs:progress`、
  `culling:sync-status`、`gather:notification`、`languageChanged`、`importCompleted`；
  轮询兜底（Dashboard 活跃 2s/空闲 30s、控制中心 3s/15s、C1 胶囊 12s）。
- 长任务由 JobService executor 承载：`metadata.scan`、`checksum.backfill`、
  `sim.analyze`、`face.analyze`、`duplicate.scan`、`quality.score`、`output.run`、
  `thumbnail.build` 与 recluster。
- 相似度结果可存多档（主档 + 预计算邻居阈值）；"最新结果"判定必须排除
  `precomputed` 行（不变量由 `reuse-and-tiers` 测试强制）。
- 增量聚类见 [ADR.md](ADR.md) 的 ADR-027；schema 只有当前版本，旧库默认 fail closed，
  显式重置才归档重建。

## 提交与 Pull Request

- 提交信息按 Conventional Commits，例如 `refactor(native): 完成原生任务中心路由`。
- PR 说明：变更涉及的页面/服务/数据边界；如已运行测试，附命令与结果（发布/打包变更
  再列 `build.sh` 与产物）；未验证或明确排除的外部条件；是否涉及迁移、写回、删除或
  恢复行为。
- 不要把构建产物、个人照片、模型文件或本地数据库提交到仓库。
  例外：`desktop/native/gather-core/Sources/GatherAnalysis/FaceModels/SFace.mlpackage`
  （`weight.bin` 约 38.5MB，Apache-2.0）是构建必需资产；替换/新增模型需在 PR 说明
  来源、许可与体积，并优先评估 LFS。

## 常见问题

- **构建报 Clang module cache 错误**：把 `CLANG_MODULE_CACHE_PATH` 指向
  `/private/tmp` 下可写目录后重试。
- **为什么没有 npm 命令**：Node/Electron 运行时已随原生迁移移除；开发、测试和打包
  入口统一为 Swift Package 与 `desktop/native/build.sh`。
- **为什么生成的 `.app` 未签名**：这是源码构建的默认边界；需要签名时由发布环境提供
  `CODESIGN_IDENTITY`。签名、公证和安装验证属独立发布活动，不属于代码验收。

## 相关文档

- [项目总览](README.md)
- [路线图](ROADMAP.md)
- [架构决策记录](ADR.md)
- [设计系统与页面配方](design/appearance-interaction.md)
