# Gather 测试体系评审（架构 / 内容 / 内存盘）

> 日期：2026-12-08　基于 worktree `tests` @ `9581b26c`（分支以 `git log -1` 为准）
> 范围：`desktop/native/gather-core`、`desktop/native/gather-app` 两个 SwiftPM 包及其 `scripts/` 运行器、CI 与门禁。
> 方法：静态普查（343 个测试文件逐文件扫描）+ 本机实测（内存盘/磁盘两套构建与全量测试）。只读评审，本文是唯一新增文件。
> 当前测试入口与缓存位置见 [开发文档](../DEVELOPMENT.md)，以下保留 2026-12-08 的评审记录。

## 0. 结论速览

1. **测试架构整体合理，但"测试分层"没有被显式建模。** 依赖方向由 `check-import-graph.sh`（扫 Sources+Tests）与 `check-layering.sh` 守住，hermetic 程度高（67.3% 文件零脏信号、默认 `:memory:` SQLite）；但两个包各只有一个测试 target、套件没有 tag/trait、目录平铺，导致"快速子集 / 集成子集 / 慢套件"无法被选择，只能靠 `gather-core` 里一条按文件名的串行批启发式兜进程级全局状态。
2. **内容层面覆盖广、重复集中在夹具与历史波次文件，真正的缺陷是"测试放错包"。** 3,229 用例 / 14,899 断言，**同名重复用例为 0**；重复在私有 `makeDB`(15)/`insertPhoto`(10)/临时目录(32 文件 114 处) 两套替身（app 内联 1,141 行 vs Support 2,126 行）与 C1 五个 Wave 文件的跨代断言。全仓唯一"零测试构造"的生产路径是 `OutputPresentationRepo`+`DatabaseOutputPresentationSource`(208 行)；另有 777 行 Print、564 行 WorkflowRegistry 等 core 源码只在 app 层被测。可合并/提取净删约 1,400–1,860 行（≈1.4–1.9%），另有约 7,300 行的结构搬移（净删 0）。
3. **内存盘可跑且已实测全绿；最终配置收敛为 256 MiB + 构建固定落盘。** 四入口（含手工验收入口）在本地默认把 `$TMPDIR`、clang module cache、`GATHER_TEMP_ROOT` 放进一次性 APFS 内存卷；模型编译缓存固定 `.build`（CI 见 §3.7）（256 MiB 足够：core 峰值 38–72 MiB=15–28%，app 2–34 MiB=1–14%），构建产物 `.build` 始终写磁盘；`GATHER_TEST_RAM=0` 可整轮回退。2026-12-08 补口：macOS Foundation 的 `temporaryDirectory` 不认 `TMPDIR`，因此新增 `GatherProtocol.TemporaryPaths` + `GATHER_TEMP_ROOT`（测试侧包 `testTempRoot()`，已迁移 152 处测试调用与 5 处生产运行时临时路径），`/var/folders` 下的临时写入也进卷。不可重定向的仍是 CoreML/Espresso 37 MB 图缓存（`~/Library/Caches/swiftpm-testing-helper`，一次性）、UserDefaults plist、AppKit 系统缓存——`NSHomeDirectory()` 不认 `HOME`。

4. **CPU / 耗时热点已定位到单点，且 CI 大头在构建。** core 串行 18.7 s 中 24% 是一个 12 MB 夹具用例（同一份数据做了 5 遍纯 Swift SHA-256）；并行墙钟 5.4 s 的 79% 也是它。app 串行 24.2 s 中 53–55% 是 300–650 ms 级轮询/负向等待。CI 实测（run 44492939050）单 job 83% 时间是构建——`check-warnings` 与 `swift test` flags 不同导致同一份代码全量重编两遍，详见 §4。
## 1. 架构与分层评估

### 1.1 现状盘点

| 维度 | gather-core | gather-app | 证据 |
| --- | --- | --- | --- |
| 源码 target | 6 个库 + 2 benchmark + schema/triage CLI | GatherUI(279) / GatherHost(53) / GatherPreviewData(7) / GatherApp(3) | `Package.swift` |
| 测试 target | 1 个（`GatherCoreTests`）+ 夹具库 `GatherTestSupport` | 1 个（`GatherAppTests`） | 同上 |
| 测试文件 / 行 | 203 / 62,435（夹具另 8 / 893） | 132 / 36,871 | `wc -l` |
| `@Test` / `@Suite` | 1,974 / 240 | 1,255 / 182 | `scripts/lib/swift-counts.py` 口径 |
| 顶层可分片单元 | 323（300 scope + 23 自由函数） | 185（183 + 2） | `scripts/test-shard.sh core/app 8 --dry-run` |
| 目录组织 | 17 个一级子目录（Services 78 文件最大） | **全部平铺**（117 文件在根，仅 `Support/`） | `find` |
| 测试依赖 | 链接全部 6 层（含 `GatherMetadataIO`、`CSQLite`） | 链接 core 5 个 product + `GatherTestSupport` | `Package.swift:testTarget` |
| `@testable` 使用 | 193/203 文件（Protocol 147、Persistence 112、Application 102） | 113/132 文件（UI 103、Host 73） | `grep -rh @testable` |

运行器与门禁：

| 组件 | 作用 | 关键事实 |
| --- | --- | --- |
| `scripts/test.sh` | 本地入口 | core 两批：并行主批 + 用 `grep -rlE 'GatherLogger|slowTransaction'` 推导出的 4 个进程级套件串行批；app 单批并行 |
| `scripts/run-swift-tests.sh` | CI 唯一入口 | 固定 `--no-parallel` + `perl alarm 1200` 看门狗 + 日志落盘 + 失败摘要 |
| `scripts/test-shard.sh` | 分片器 | 静态解析顶层单元生成 `--filter` 正则，自校验"任何 @Test 必须归属唯一单元"；**CI 未接入** |
| `scripts/profile-tests.sh` / `audit-test-costs.py` | 成本观测 | 前者事件流耗时剖析；后者 report-only 静态成本代理（score 5,521） |
| `check-test-catalog.sh --strict` | 测试目录门禁 | 头注释、skip 元数据/到期、`@Test/@Suite/断言/skip` ratchet（3,219/421/14,870/17） |
| `check-warnings.sh` | 告警门禁 | **只覆盖 Sources**，测试 target 不在门禁内 |
| `check-import-graph.sh --strict` | 依赖图 | 扫 `Sources/Tests` 的 import 与 target 依赖边，测试侧层级约束由它兜 |

### 1.2 分层的真实形态

实测分布（文件口径，按是否触达外部世界划分）：

| 层级 | core | app | 说明 |
| --- | ---: | ---: | --- |
| 纯单元（无 DB、无临时目录） | 96/203 | 61 个文件用 stub/fake 替身（多为 VM 测试） | 逻辑/解析/协议/校验 |
| 内存库集成（`makeTestDB`） | 75/203 | 7 个真实 `AppComposition` | 服务层跑真实 SQLite + 真实仓储 |
| 真实文件系统/外部进程 | 约 10（`Process()` 仅 3 处） | 6 个 `AppServices.live` | 备份包、proof 页脚本、导出落盘 |
| 重活（Vision/CoreML/ImageIO） | 20 文件 64 处 | 1 | 8 个模型用例由 `GATHER_MODEL_TESTS` 关闭 |

判定：这是**"宽底 + 厚中腰 + 无顶层"**的形状——服务层集成测试占比很高（core 53% 文件触达 DB 或文件系统），app 层以 ViewModel 契约测试为主、真实组合根只做少量冒烟。对"服务层才是真正风险面"的架构，这个比例是对的；缺的是 E2E/GUI 自动化（仓库明确排除，属手工验收）。

### 1.3 合理的部分（有证据）

1. **依赖方向有门禁兜底**：`check-import-graph.sh` 同时扫 Sources 与 Tests，未声明 import、target 级 SCC 环、基线外新增依赖边都会红；测试不能绕过 target 依赖声明去 import 未链接模块。
2. **默认 hermetic**：SQLite 默认 `:memory:`（`makeTestDB` 101 文件/232 次），真实文件库集中在 4 个文件；230/343 文件没有任何写盘/sleep/进程/重活/全局态信号（342 分母的普查快照为 67.3%，343 分母约 67.1%）。
3. **进程级状态有专门处置**：`TempHygiene.swift:41-86` 用 `atexit` + 进程启动时刻清扫，`test.sh:119-129` 用运行标记兜 Ctrl-C；实测跑完全部用例后系统临时目录 `gather-*` 恒为 0。
4. **测试目录有"元数据"门禁**：343/343 文件头注释齐全；17 处 skip 全部带 owner/到期/原因且无过期（`check-test-catalog.sh`）；ratchet 保证删除用例必须显式下调基线并记账。
5. **本地与 CI 共用同一执行器口径**：`run-swift-tests.sh` 与 `test.sh` 共用 flag 集合、日志格式、看门狗与失败摘要，杜绝"本地绿、CI 红"的参数漂移。
6. **成本与分片工具存在且有自校验**：`test-shard.sh` 自校验"不允许静默漏测"，`audit-test-costs.py` 提供 report-only 成本排序，两者都不接 CI（不会误伤）。

### 1.4 不合理 / 风险（按影响排序）

| # | 问题 | 证据 | 影响 |
| --- | --- | --- | --- |
| R1 | **分层不可表达**：没有 tag/trait，套件无法按"单元/集成/慢/进程级"选择 | 全仓无 `Tag.` 用法；唯一开关是 `IntegrationTestGate`（`GATHER_MODEL_TESTS`） | 无法做"PR 快跑 / nightly 全跑"，也无法一键验证某层 |
| R2 | **进程级串行靠文件名启发式** | `test.sh:131-147` 用 `grep -rlE 'GatherLogger|slowTransaction'` 推导串行名单 | 新增全局态测试（如改 `GatherEventCenter.shared`、`NSApp`、`UserDefaults`）若文件名不含关键词就会在并行主批里跑，成为顺序抖动/污染的来源；app 侧完全没有这层保护（5 文件触达 `GatherEventCenter.shared`） |
| R3 | **单测试 target + 全层 @testable** | core 193/203、app 113/132 文件 `@testable`；测试 target 依赖全部层 | 任一测试编译错误阻塞整包测试；测试可随意触达内部符号，模块边界只在 Sources 侧被守住 |
| R4 | **并行口径不一致** | 本地 `--parallel`，CI `--no-parallel`（`run-swift-tests.sh:53-57`，因 3–4 vCPU 上阻塞锁耗尽线程池） | 实测并行 5.65 s vs 串行 18.68 s（core 1,946 例）；并行度差异会掩盖顺序依赖，CI 又是唯一门禁 |
| R5 | **无覆盖率、无 flake 追踪、无单测超时** | 全仓无 `--enable-code-coverage`；无 `timeLimit`；只有 1200 s job 看门狗 | 高风险新代码可能无测试而不自知；挂死用例只能靠整轮超时暴露，定位靠日志尾部 |
| R6 | **测试代码不受 `-warnings-as-errors`** | `check-warnings.sh:2-3` 明确只构建 Sources；本次冷构建 core 测试 **80** 条警告、app 测试 **34** 条（合计 114：30 条"无抛出却用 `try`"、22 条未使用变量/常量、4 条多余 `#require`、4 条多余 `await`、4 条 `??` 右值恒不可达） | 测试代码腐化无门禁；`try` 无抛出、未使用变量这类噪声会掩盖真实告警 |
| R7 | **ratchet 只拦回落，不拦膨胀** | baseline `3,219/421/14,870/17` 落后实测 `3,229/422/14,899/17`；`check-module-size.sh` 对 Tests 只告警 | "测试越多越好"没有成本约束，容易被空壳用例填充；删 10 个用例仍绿 |
| R8 | **反馈回路只有"一包一 job"** | `ci.yml:143,193` 各 35 min、彼此并行；分片器未接入 | 当前套件在 18 核机器上 <20 s，35 min 上限富余；但没有耗时预算/回归检测，套件一旦变慢只能事后发现 |
| R9 | **core 被编译两次** | `gather-app` 以 path 依赖内联 core，`--build-tests` 会重新编译全部 core target | CI 两个 job 各自编译一遍 core；本地 `test.sh all` 亦然（`.build` 不共享） |

### 1.5 建议（按性价比排序）

| 优先级 | 动作 | 成本 | 预期收益 |
| --- | --- | --- | --- |
| P0 | 给 `@Suite` 加 `Tag`（`.unit` / `.integration` / `.process` / `.slow`），把 `test.sh` 与 CI 的串行批/快跑批改成**按 tag 过滤** | S（半天–1 天） | 取代 R2 的文件名启发式；解锁 R1/R8 的"分层可选" |
| P0 | 测试 target 纳入 `-warnings-as-errors`（先批量清理 114 条，再 pin 住） | S–M（1 天） | 关掉 R6；顺带清 `try`/未用变量噪声 |
| P1 | 覆盖率 report-only（`swift test --enable-code-coverage` + `llvm-cov` 出 `apps/` 文件级缺口，不进 CI 门禁） | M（1–2 天） | 补 R5 的"无覆盖"盲区，先当体检工具 |
| P1 | CI 接入 `test-shard.sh`（2–4 片）或 `TEST_PARALLEL=1` 冒烟 job | S–M | 缩短红灯反馈；顺带验证并行安全 |
| P2 | 全局态注入化（`GatherLogger.output`、`slowTransactionThresholdMilliseconds`），删掉 `test.sh:131-147` 的扫描 | M | 从根上解决 R2，删 4 套件捕获脚手架 |
| P2 | 拆测试 target 或按层拆目录（core 已有 17 个目录，app 需先按 `ViewModel/Host/API/C1/Support` 分层） | M–L | 缓解 R3/R9，但收益低于 P0 |

## 2. 测试内容与重复分析

> 口径注：本节 3,225 用例 / 14,882 断言为 2026-12-08 早段普查快照；本轮新增回归用例后
> 当前为 3,229 / 14,899（test-catalog ratchet 3,219 / 14,870）。差异均为新增用例，不是删测。

### 2.1 覆盖地图

core（测试文件按目录归到一个主模块，行/用例引自逐文件统计）：

| 模块 | 源码 文件/行 | 主测试目录（文件/用例/行） | 测试行 / 源码行 |
| --- | --- | --- | ---: |
| GatherProtocol | 112 / 17,574 | Protocol 27 / 129 / 2,860 | 16% |
| GatherPersistence | 134 / 26,384 | Database+Repositories+Persistence+Queries 43 / 384 / 12,088 | 46% |
| GatherApplication | 119 / 37,965 | Services+Maintenance+FileOps+Logging+Concurrent 86 / 1,123 / 37,117 | 98% |
| GatherDelivery | 22 / 7,124 | Delivery 7 / 39 / 1,221 | 17% |
| GatherAnalysis | 20 / 5,988 | Face+Similarity+Image+Reconciliation 26 / 190 / 6,093 | 102% |
| GatherMetadataIO | 12 / 4,364 | MetadataIO 12 / 104 / 3,075 | 70% |

app（117 个用例文件 / 34,368 行 / 1,255 用例；另 15 个 helper 2,474 行）：

| 分类 | 文件 | 行 | 用例 |
| --- | ---: | ---: | ---: |
| VM / Store / UI 服务 | 35 | 12,685 | 468 |
| Host Live API / 组合根 / 运行时 | 14 | 6,762 | 149 |
| C1 桥（Wave1–4b + parser/preflight） | 8 | 3,296 | 130 |
| 本地化与设计系统 | 18 | 4,061 | 155 |
| 其它（GatherUI 纯逻辑 / 外壳 / 管线） | 42 | 7,564 | 351 |

覆盖缺口（按严重度；均已核对 core 与 app 两侧）：

| # | 缺口 | 证据 | 判定 |
| --- | --- | --- | --- |
| G1 | `OutputPresentationRepo`(158) + `DatabaseOutputPresentationSource`(92) **全仓无测试构造** | 生产注入 `gather-app/Sources/GatherHost/Composition/Core.swift:233`；core `OutputServiceTests` 全走默认 `EmptyOutputPresentationSource` | P1：208 行 JOIN/降级语义裸奔 |
| G2 | app 4 个状态层类型零测试 | `CollectionViewModel`（Curation/CollectionView.swift:20）、`CrossWorkspaceDuplicateViewModel`（同文件 :342）、`TriageCalibrationViewModel`（Culling/TriageCalibration.swift:159）、`CullingGridLayoutCache`（Culling/CullingGrid.swift:224） | P2：`canApply` 门控与破坏性移除无回归 |
| G3 | core 源码只在 app 层被测（层级错位） | `PrintLayout` 437+`PrintDocumentRenderer` 340、`WorkflowRegistry` 564、`C1ImportJudgementService` 454+`C1PendingJudgementReplay` 145、`MetadataDispositionService` 477、`ExportPostCommandRunner` 329 | P1：core job 不覆盖这些不变量 |
| G4 | app Host 若干 Live 类型 0 引用 | `LiveMaintenanceAPI` / `LivePrintRenderer` / `WebDAVCredentials` / `RAWImageDecoder` | P2：经 VM 替身间接验证 |
| G5 | `SchemaShape.issues` 失败路径无直接断言 | 仅经 `Database.open` 间接覆盖 | P2 |

### 2.2 重复问题

**(a) core 私有 helper 拷贝**（应进 `GatherTestSupport`）：

| helper | 本地定义文件数 | 共享实现 | 动作 |
| --- | ---: | --- | --- |
| `makeDB` | 15（其中 6 份是 `makeTestDB` 的 3 行 wrapper） | `makeTestDB` | 删 wrapper |
| `insertPhoto` | 10 | `DatabaseTestSupport.insertPhoto` | 扩参数后删本地版 |
| `insertSession` | 7 | `DatabaseTestSupport.insertSession` | 同上 |
| `makeTempDir` | 6（另有 32 文件直接 `temporaryDirectory`，114 处，17 文件未 import support） | `makeTempDir` | 分批替换 |
| `insertAsset` | 3 | `DatabaseTestSupport.insertAsset` | 直接删 |
| `makeHarness` / `makeFixture` / `makeJPEG` | 9 / 10 / 5 | 无 | 按域提取 |
| `LockedFlag` | 3（各约 15 行） | `LockedBox` | 删 |

**(b) 替身双轨**：core 集中替身 33 个 1,642 行 + 内联 50 个 1,004 行，明确重叠有 `FakeWebDAVTransport`×2、S3 transport×2、`CullingWritebackPort`×2、`DeliveryModuleAdapter`×2、`XMPProvider`×2、`ExifProvider` 4–5、`FaceEmbeddingProvider`×4；app 是 `Support/` 7 组 1,988–2,126 行 + **内联 1,141 行/16 文件**（PhotoAPI×4、SessionAPI×4、CullingAPI×2、CaptureOneBridging×7、DashboardDataProvider×4），`CullingViewModel(` 构造 **约 62 次/16 文件**。缺的不是集中替身，而是"可配置 result/error/onCall"。

**(c) 用例层重复**：全仓 3,225 个用例**没有同名重复**（core 仅 1 条 display name 重复）——重复不在"一模一样的用例"，而在：

- core 5 组近重复：`FaceKeywordingServiceTests.swift:1236-1343` 的 PersonRepo 4 用例 vs `PersonRepoTests.swift`（约 108 行）；XMP 空值语义 ×2、写后校验 ×2、移动照片 ×2、未 ack 拒绝 confirm ×2。
- app C1 Wave 跨代 8 组：`selectedVariantsScript` 契约（Wave1:27 ↔ Wave4b:85）、pick keep-only（Wave3:59/484 ↔ Wave4:108）、importPlan（Wave3:572 ↔ Wave4:188）、畸形行（Wave2:99 ↔ Wave4b:102）、durable ack 门禁（Wave1:150 ↔ Wave3:196）等。
- app API ↔ VM 横切：`blankSession → INVALID_PARAM` 7 处、`#expect(ok)` 9 处。

**(d) 结构残留**：core 5 个 Wave 文件 1,649 行；app 5 个 `C1BridgeWave*` 文件 2,891 行——其中 Wave4b 装着 Wave5/6/7 的套件（:188/:333/:399/:498），Wave3 装着 Wave6（:669），**文件名已不描述内容**。

### 2.3 体积与结构

- 57 个文件 >500 行，承载 1,377/3,225 用例（43%）。
- core Top：`CullingServiceTests` 2,114 行/73 用例/**14 套件**；`FaceKeywordingServiceTests` 1,887/56/13；`IndexerServiceTests` 1,362/36/8；`DeliveryRepoTests` 1,344/40/**0 套件**（扁平巨类）；`DeliveryCoordinatorTests` 1,285/31/0；`OutputShareTests` 1,241/29。
- app Top：`CullingViewModelAPITests` 1,707/49/11 MARK/5 域；`APIExportMetadataTests` 1,237/22（2 个 API）；`ReviewFixTests` 1,096/51/15 MARK/7 域；`C1BridgeWave3Tests` 989/46（Wave3+Wave6 混装）。
- **60 个 core 文件没有 `@Suite`**，含 518 用例（26%）——分片与过滤只能按文件，不是按行为面。
- app 目录**全平铺**（117 个用例文件在根目录，仅 `Support/` 一层），建议按 `ViewModel/ Host/ C1/ L10n/ Support` 分层。
- 9 个 helper 文件（2,245 行）散落在业务目录（`Services/PortFakeSupport.swift` 937 行 0 用例），建议统一到 `Support/`。

### 2.4 断言质量

| 指标 | core | app |
| --- | ---: | ---: |
| `#expect` / `#require` | 8,805 / 593（约 4.8 条/用例） | 5,239 / 246（约 4.18 条/用例） |
| 空用例 | 0（14 个经 helper 间接断言） | 2 个无正向断言（`FolderTreeTests.swift:206` smoke、`C1BridgeWave3Tests.swift:970` expected-error） |
| 只断言抛错 | 92（其中 31 处 `(any Error).self` 未锁类型/码） | — |
| `!= nil` 断言 | 74 处（仅 2 个用例只靠它成立） | 17 个全 nil 用例（2 个偏弱） |
| 单断言用例 | 238（12%） | — |
| 裸 sleep | 2 处 `Thread.sleep` + 15 处 `Task.sleep` | 8 处；轮询 110 处/21 文件（默认上限 10s）+ 22 处负向窗口（≤650ms） |
| `try?` | 384（多清理路径，会吞 fixture 失败） | — |

判断：断言强度健康（平均 4–5 条/用例、空用例近乎为零）。最值得治理的是 **92 个只断言 throws 却不锁错误码**，以及 app 轮询"只锁终态"可能掩盖中间顺序（app §4.3）。

### 2.5 可合并 / 可提取（去重后 Top 10）

| # | 动作 | 预估净删 | 风险 |
| ---: | --- | ---: | --- |
| 1 | core：删 FaceKeywording 内 Person 套件 + 合并 3 组近重复 | −140 | 低 |
| 2 | core：DB fixture 收口（QueryTestSupport 183 + DeliveryTestSupport 135 + 6 个 wrapper + 本地 insert*） | −160 ~ −200 | 低-中 |
| 3 | core：临时目录统一 `makeTempDir`/`withTempDir`（32 文件 114 处） | −100 | 低 |
| 4 | core：内联 fake 可配置化（33 集中 + 50 内联） | −200 ~ −250 | 中 |
| 5 | app：替身收敛（PhotoAPI/CullingAPI/CaptureOneBridging + `makeCullingVM` 装配工厂） | −450 ~ −600 | 低-中 |
| 6 | app：C1 Wave 文件按 SUT 重组去重 | −120 ~ −180 | 中 |
| 7 | app：拆桶 + 小文件合并（ReviewFix / GlobalInfra / DuplicatesCC / APISession / Shell） | −80 ~ −140 | 低 |
| 8 | core+app：等待 helper 收敛（Gate / LockedFlag / AsyncWait） | −60 ~ −100 | 低 |
| 9 | 进程级全局注入化（`GatherLogger` / 慢事务阈值，顺带删 `test.sh:131-147`） | −100 ~ −150 | 中 |
| 10 | god-suite 拆分 / 错层搬移（Culling、Face、DeliveryRepo、DeliveryCoordinator、CollectionRepo） | 净删 0（搬约 7,300 行） | 低 |

合计净删 **约 1,410–1,860 行**（≈总行数 1.4–1.9%）；另有约 660 行 core 语义从 app 迁回 core（不计净删）。口径提醒：census §8 的 app stub 150–250 行与本节 #5 重叠，执行时按一份预算。

### 2.6 小结

- **覆盖**：服务层（测试行/源码行 98%）与元数据写盘（70%）扎实；缺口集中在"生产装配线"（G1）与"core 源码在 app 测"（G3），不是大面积空白。
- **重复**：没有重复用例，重复全在脚手架——这正是 `@Test` ratchet 拦不到的部分，只能靠夹具收敛这类手工治理。
- **性价比**：#1（删错层套件）、#2（DB 夹具）、#5（app 替身）先做；结构类（#7/#10）排后。


## 3. 内存盘可行性（已实测）

### 3.1 结论

**可以跑，且已跑通：**（2026-12-08 落地：`scripts/lib/test_ram.py` 督导全部测试入口，见 §3.6）core 1,974 例（1,946 并行 + 28 串行）+ app 1,255 例在 APFS 内存卷上全绿（core 并行批 1,946 例 1.2–1.6 s、串行批 28 例 0.25 s；app 1,255 例 4.7–5.7 s），系统临时目录 `gather-*` 计数**前后均为 0**。最终默认容量已压到 **256 MiB**；构建产物固定留磁盘（§3.5）。

### 3.2 实测数据（历史实验：手工 12 GiB 盘）

> 下表用于比较“内存盘 vs 磁盘”的构建/测试耗时；最终默认配置已收敛为 **256 MiB 仅测试 scratch、构建固定落盘**（见 §3.4/§3.6）。

| 场景 | 构建（冷 `.build`） | 测试 | 备注 |
| --- | ---: | ---: | --- |
| core @ 内存盘 | 36 s | 10 s（并行 5.65 s + 串行 0.24 s） | 12 GiB APFS，未预热 |
| core @ 内存盘（串行全量） | – | 18.68 s | 对照并行：约 3.3× 差异 |
| core @ 磁盘（对照） | ≈38 s | 5.49 s | 构建+运行合计 44 s，与内存盘 46 s 基本持平 |
| app @ 内存盘 | 37 s | 8 s（1,255 例） | 含 core 内联构建，493 个编译步骤 |
| 内存占用 | — | core `.build` 0.96 GB + app `.build` 1.0 GB | 构建产物在磁盘；内存卷只需容纳一次性写入面 |

**速度上没有收益**（本机 NVMe + APFS + 页缓存），内存盘的价值在"一次性写入面零落盘"：测试临时目录、clang module cache 进 RAM；模型编译缓存固定 `.build`（跨轮复用，避免每轮 CoreML e5rt 37 MB 重写）；构建产物始终写磁盘。

### 3.3 写盘来源与可重定向性

| # | 写盘路径 | 决定变量 | 可重定向 | 实测行为 |
| --- | --- | --- | --- | --- |
| 1 | `gather-*`（测试临时目录、临时 sqlite、跨进程锁/导出钩子/打印预览） | `GATHER_TEMP_ROOT`（`TemporaryPaths.directory()` / `testTempRoot()`） | 是 | 152 处测试调用 + 5 处生产路径已迁移；运行期间新建的 `gather-*` 出现在卷内 |
| 2 | `.build/`（1 GB 级） | `swift test --scratch-path` | 是 | 工作区无 `.build` |
| 3 | clang module cache | `CLANG_MODULE_CACHE_PATH` | 是 | 原默认落 `~/Library/Caches`，已搬到内存盘 |
| 4 | 模型编译产物 `SFace.mlmodelc` | `GATHER_MODEL_CACHE_DIR` | **否（2026-12-08 起不注入卷）** | 固定 `.build/gather-model-cache`，跨轮复用；注入卷会每轮冷编译并新增 ~37 MB e5rt |
| 5 | CoreML/Espresso 图缓存（37 MB） | 系统 confstr，**无环境变量** | **否** | 首次编译写 `~/Library/Caches/swiftpm-testing-helper/com.apple.e5rt.e5bundlecache`；重跑快照不变（一次性） |
| 6 | `DARWIN_USER_TEMP_DIR`（CoreML 编译临时） | 系统 confstr | **否** | `test.sh:36-39` 注释已记录；只能靠 `--clean-temp` 清理 |
| 7 | `~/Library/Preferences/<suite>.plist`（`UserDefaults(suiteName:)`，2 文件） | suite 名 | **否** | 实测前后计数不变（未落盘刷新） |
| 8 | `~/.swiftpm/security`、`~/Library/Caches/org.swift.swiftpm` | SwiftPM | 部分（`--cache-path`/`--config-path`） | 体量极小 |

关键不可搬事实：`NSHomeDirectory()` **不认 `HOME` 环境变量**（实测 `HOME=/Volumes/RAMDisk/home` 下仍返回 `/Users/<user>`，`FileManager.urls(for:.cachesDirectory)` 仍是 `~/Library/Caches`），所以不能用"假 HOME"把 `~/Library/Caches` 整体搬走。

### 3.4 配方（已验证可用；现已内建为默认）

> 2026-12-08 起 `test.sh` / `run-swift-tests.sh` / `test-shard.sh` / `profile-tests.sh` 默认执行下面这套流程（`scripts/lib/test_ram.py`）；下面的手工步骤是等价做法与回退参考。

```bash
# 1) 建 12 GiB 内存盘（ram:// 单位是 512B 扇区 → 12 GiB = 25165824）
DEV=$(hdiutil attach -nomount ram://25165824 | awk '{print $1}')
diskutil erasevolume APFS RAMDisk "$DEV"     # 或 HFS+
diskutil unmount "$DEV" && diskutil mount -mountpoint /Volumes/RAMDisk "$DEV"

# 2) 三个环境变量 + scratch path，然后照常用 test.sh（模型缓存故意留磁盘 .build）
export TMPDIR=/Volumes/RAMDisk/tmp
export CLANG_MODULE_CACHE_PATH=/Volumes/RAMDisk/caches/clang
export GATHER_TEMP_ROOT=/Volumes/RAMDisk/tmp
mkdir -p "$TMPDIR" "$CLANG_MODULE_CACHE_PATH"

# 构建与测试（把 --scratch-path 传给两条 swift 命令）
swift build --package-path desktop/native/gather-core --build-tests \
  --scratch-path /Volumes/RAMDisk/build-core --disable-sandbox
swift test  --package-path desktop/native/gather-core \
  --scratch-path /Volumes/RAMDisk/build-core --disable-sandbox --parallel \
  --explicit-target-dependency-import-check error

# 3) 收工：卸载即丢（先确认没有进程占用）
diskutil unmount force /Volumes/RAMDisk && hdiutil detach "$DEV"
```

最终边界（2026-12-08 收敛）：入口只搬一次性写入面（`$TMPDIR`/`TMP`/`TEMP` + `CLANG_MODULE_CACHE_PATH` + `GATHER_TEMP_ROOT`），**构建产物与模型编译缓存固定留磁盘**——不存在"把完整构建放进内存卷"的模式（256 MiB 装不下 1 GB 级构建；模型缓存固定 `.build` 才能跨轮复用，避免每轮 CoreML e5rt 37 MB 重写）。唯一回退开关：

```bash
GATHER_TEST_RAM=0 ./scripts/test.sh core           # 整轮回退真实 $TMPDIR
```

### 3.5 限制与建议

- **CI 默认关卷**：托管 macos-26 runner 磁盘一次性、内存卷收益≈0，且 `hdiutil` 权限/并发建卷未验证；workflow 的 gather-core/gather-app 已设 `GATHER_TEST_RAM=0`，本地仍默认开卷。需要 CI 复现内存卷时改回 `1`。
- **易失**：重启/卸载即丢，冷构建 36 s（core）/37 s（app）可接受；不必保留。
- **仍会写盘的三处**：CoreML e5rt 图缓存（首次编译 ~37 MB；模型缓存固定 `.build` 后不再每轮增长，详见 coreml-cache-analysis 报告）、`UserDefaults` plist、AppKit 系统缓存；想彻底零写盘只能换用户/沙箱容器，成本高于收益。
- **推荐用法**：本地默认即内存卷，构建缓存留磁盘；CI 的测试 job 默认 `GATHER_TEST_RAM=0`（见上）；`GATHER_TEST_RAM=0` 是唯一的整轮回退开关。

### 3.6 落地记录（2026-12-08）

| 项 | 实现 |
| --- | --- |
| 督导器 | `scripts/lib/test_ram.py`（Python 3，stdlib）：macOS `hdiutil attach -nomount -plist ram://…` → 校验整盘/虚拟/容量 → `diskutil eraseDisk APFS … GPT` → 校验挂载点与文件系统 → 写 `.metadata_never_index`；Linux tmpfs 分支（`GATHER_TEST_RAM_DIR`，带可执行探针） |
| 语义 | 子进程新会话（新进程组）；SIGINT/SIGTERM/SIGHUP 转发整组；detach 普通→`-force`→最多 5 次退避；失败消息带恢复命令 |
| 注入 | `TMPDIR`/`TMP`/`TEMP`、`CLANG_MODULE_CACHE_PATH`、`GATHER_TEMP_ROOT` 指向卷；**不注入 `GATHER_MODEL_CACHE_DIR`**（固定 `.build`，跨轮复用）；`GATHER_TEST_RAM_ROOT/TOKEN/INHERITED=1` + 卷根 `.gather-test-run` 防嵌套重复建卷 |
| 入口 | `test.sh`、`run-swift-tests.sh`、`test-shard.sh`、`profile-tests.sh`、`validation/run-v1-fixtures.sh` 顶部默认 re-exec；`--clean-temp`/`--help`/`--dry-run`/`--self-test` 不建卷 |
| 开关 | `GATHER_TEST_RAM=0` 回退；`GATHER_TEST_RAM_MIB` 容量（默认 256 MiB）；构建产物固定留磁盘，无"构建进卷"开关 |
| 自测 | `python3 scripts/lib/test_ram.py --self-test`（32 项断言：容量解析、卷名、设备解析、继承负样本、峰值百分比、信号退出码、采样线程停止、构建不注入卷、临时根注入、模型缓存不注入卷；不建卷；已在 Python 3.9.6 与 3.14.5 跑过） |
| 失败证据 | 卷随督导卸载：缺省日志改落 `$ROOT/.gather/{test-logs,shard-logs,profile-logs}/`（已 gitignore），失败后仍可复核 |

实测（本机 18 核 / 48 GB / macOS 27.2 / Swift 6.4.2）：

| 场景 | 结果 |
| --- | --- |
| `./scripts/test.sh core`（默认） | 1,946 + 28 例全绿；卷按预期创建/释放；系统 temp `gather-*` 前后为 0 |
| `./scripts/test.sh app`（默认） | 1,255 例全绿；卷释放 |
| `./scripts/run-swift-tests.sh core`（CI 口径） | 1,974 例全绿（串行）；卷释放 |
| `./scripts/profile-tests.sh core --filter …` | 75 例剖析通过；事件流写在卷内 |
| 构建产物落点 | `.build` 始终在磁盘；内存卷内无 `build/` 目录（完整构建不进 RAM） |
| `GATHER_TEST_RAM=0 ./scripts/test.sh core` | 回退真实 `$TMPDIR` 通过 |

已知边界：`test-shard.sh core 2` 会让 `TraceLoggingTests.jobApplicationStopLogsInterruptedTrace` 偶发失败（进程级日志捕获与分片内并行套件争用）。RAM 开启 3/3、关闭 2 次中至少 1 次都复现，确认与内存卷无关——属分片器对该套件**未做串行隔离**的预存在缺口（`test.sh` 已用第二遍串行批隔离），未在本次改动。

### 3.7 峰值容量实测（2026-12-08）

督导器现已内建用量采样（`[test-ram] peak X MiB / Y MiB（Z%）`，100 ms 粒度；`UsageSampler`）。最终默认容量 **256 MiB** 下的实测：

| 场景 | 卷容量 | 峰值 | 占比 | 结果 |
| --- | ---: | ---: | ---: | --- |
| `test.sh core`（并行主批 + 串行批） | 256 MiB | 38–72 MiB | 15–28% | 1,974 例全绿（1,946+28） |
| `test.sh app` | 256 MiB | 2–34 MiB | 1–14% | 1,255 例全绿 |
| `test.sh all` | 256 MiB | 13–70 MiB | 5–28% | 全绿（随 clang 缓存冷热波动） |
| `run-swift-tests.sh core`（CI 串行口径） | 256 MiB | 57–69 MiB | 22–27% | 1,974 例全绿 |
| `test-shard.sh core 2` | 256 MiB | 57–69 MiB | 22–27% | 分片 1 过；分片 2 已知偶发（见下） |

结论：

- 峰值 ≈70 MiB（core）/ 31 MiB（app），默认 256 MiB 下约 27% / 12%，仍有 3–4× 余量（早期在 256 MiB 卷上实测 27% 全绿）。
- 构建产物与模型编译缓存固定落盘：卷内只出现一次性写入面（临时目录、clang module cache），**没有** `--scratch-path`/整包构建进卷的模式；模型缓存固定 `.build` 以避免每轮 CoreML e5rt 重写。
- 峰值 ≥80% 时督导器打印扩容建议；失败且卷近满时打印 ENOSPC 提示。

期间观察到的两次失败均与内存卷无关：`JobServiceTests.waitForResultReturnsImmediatelyForCompletedButUntakenResult` 偶发一次（随后 3 次复跑全绿，时序敏感）；`test-shard.sh core 2` 的 `TraceLoggingTests` 偶发（RAM 关亦复现，属分片器预存在的隔离缺口）。

## 4. CPU / 耗时热点剖析（2026-12-08）

### 4.1 方法与口径

- 数据：`profile-tests.sh` 串行事件流（原始文件为优化前历史快照：core 1,972 / app 1,253 例）+ `/usr/bin/time -l`（real/user/sys/RSS）+ `/usr/bin/sample` 8 s CPU 采样 + 按套件 `--filter` 剖析；原始文件在 `.gather/profile-logs/20261208-191210-73492`（core）与 `20261208-191236-73937`（app），采样在 `.gather/test-review/logs/sample-core.txt`。
- 口径警告：`--parallel` 下 Swift Testing 的事件 duration 不可直接归因（core 并行 1,946 例 duration 合计 948 s，而墙钟 5.1 s）——下文耗时均为 **`--no-parallel`** 口径。

### 4.2 总览

| 指标 | core | app |
| --- | ---: | ---: |
| 测试本体串行 Σ | 18.39 s | 20.67 s |
| real / user / sys | 21.3 / 14.35 / 1.90 | 24.2 / 5.56 / 1.45 |
| CPU 占比（user/Σ） | 0.78（CPU 密集） | 0.27（等待为主） |
| 并行墙钟（实测） | 5.29–5.55 s | 4.88 s |
| 最长单测 | 4.38–4.42 s | 2.48 s |
| 并行 ideal-wall 占比 | ≈79% | ≈51%（膨胀 +70%） |
| top1% / 5% / 10% 用例耗时占比 | 59.6% / 79.4% / 84.2% | 63.6% / 92.5% / 96.1% |

### 4.3 core：一个用例吃掉近四分之一

| 套件 | 用例 | 耗时 | 占比 | 性质 |
| --- | ---: | ---: | ---: | --- |
| 内嵌写回会话（一次读） | 12 | 5.19 s | 28% | CPU：12 MB 纯 Swift SHA-256 ×5 遍 |
| JobServiceTests | 32 | 3.41 s | 19% | 等待：lease/心跳/停止宽限窗口 |
| Wave3 交付分享（S3/口令/到期） | 29 | 1.26 s | 7% | CPU：PBKDF2 100k ×4 ≈1.2 s |
| proof 页脚本（JS 级） | 1 | 0.53 s | 3% | 外部 node 进程 |
| B0 备份 / 恢复 | 15 | 0.50 s | 3% | 文件 IO |
| 照片可见性谓词门禁 | 1 | 0.41 s | 2% | 全 Sources 扫描 |
| FSEvents 目录监听 | 2 | 0.34 s | 2% | 真实等待 |
| RAWDecoder / DeliveryCoordinator | 18 / 31 | 0.25 / 0.25 s | 1.3% | ImageIO / DB |

**首要热点（双证据闭环）**：`EmbeddedRewriteSessionTests.swift:168` 的 12 MB 合成 JPEG——同一份数据做了 **5 遍纯 Swift SHA-256**（`scanDigest` 3 次 + `contentFingerprint` 2 次，共 60 MB）→ 4.42 s（core 串行 24%，并行墙钟 79%）。`sample` 采样窗口 87% 样本落在这条栈：`MetadataFingerprint.contentFingerprint` → `Sources/GatherPersistence/Database/SHA256.swift`（`[UInt8](data)` 整块复制、带界下标、`rotateRight` 未内联）；叶子帧 `SHA256.rotateRight` 427、`Array._checkSubscript` 196、`subscript` 188、`IndexingIterator` 162。

**产能不对称（同一仓库内）**：`FileHasher.sha256File` 已走 CryptoKit 4 MB 流式（注释实测 342 → 3220 MiB/s，9.4×），`JPEGSegments.scanDigest` 与 `S3SigV4` 在 HEAD 上也已是 CryptoKit；唯一大输入纯 Swift 路径是 `MetadataFingerprint.contentFingerprint`（`:20-21`，整块 `Data(contentsOf:)` + 纯 Swift 哈希）。该用例的 5 遍哈希里 3 遍 scanDigest 本就快、2 遍 contentFingerprint 是 4.42 s 的来源，所以修一处即可回收全部耗时。另：`NavigationService`/`ExportService+Plan`/`ProofFeedbackService.batchId` 是行级大载荷，仍走纯 Swift（已记入 backlog §11）。

### 4.4 app：等待为主，确定性等待地板占一半

- **等待地板 ≈10.9–11.35 s（53–55%）**：5 个 `setVisible` 轮询用例 8.33 s（`awaitStableCount` 22 次 × 300 ms = 6.6 s）、C1 `reloadMetadata` 的生产 `Task.sleep(500 ms)` ×4 = 2.02 s（`CaptureOneBridge+Execution.swift:74`）、导出钩子 `/bin/sleep 30` 超时 1.01 s。
- 并行膨胀 +70%：最长单测 2.48 s vs 并行墙钟 4.88 s（6P 核 CPU 争抢 + MainActor 串行）。

### 4.5 优化清单（按性价比，收益为预估）

| # | 动作 | 预估收益 | 风险 |
| ---: | --- | --- | --- |
| 1 | SHA-256 大输入改 CryptoKit（MetadataFingerprint 走 FileHasher.sha256Hex；scanDigest/S3 已是 CryptoKit，仅补注释）；新增 `sha256Hex` 直接向量/跨实现用例 | core 串行 −6.4 s（18.68→12.25）；并行 5.05→1.19 s；峰值 67.9→38.3 MiB（core-only） | 低（输出逐字节等价 + 新增 17 长度组用例） |
| 2 | `awaitStableCount` 改为可观察/可取消的完成事件（退路 20–30 ms ×2） | app 串行 −4.6~6.0 s；并行 −1.5~2.0 s | 中（5 个 VM 取消路径需回归） |
| 3 | C1 reload settle delay 注入（测试 0 ms，生产默认 500 ms） | app −2.0 s | 低 |
| 4 | JobService 注入时钟/tick hook，替换 13 个负向窗口 | core −1.8~2.4 s | 中 |
| 5 | PBKDF2 iterations 注入（保留 1 条 100k 向量） | core −1.1 s | 低-中 |
| 6 | 三条全仓静态门禁合并一次 walk（Visibility/Localization/ButtonStyle） | −1.3 s | 低 |
| 7 | proof.js 合并/外移、ExportPost 超时 30→2 s、API 去重 hook | 合计 −2.3 s | 低-中 |
| 8 | FSEvents/Watcher 300 ms 窗口改 expectation | −0.4 s | 低 |

**收尾判断**：core 的最大杠杆是「最长单测」（并行墙钟 = 单测 4.4 s），其次是 JobService 等待型窗口；app 的最大杠杆是「把 300–650 ms 的轮询/负向窗口换成事件驱动」。构建仍是端到端最大头（冷构建 core 31.9 s / app 35.5 s，见 §4.6）。

### 4.6 构建 / CI 流水线（CI 实测 run 44492939050，macos-26 / 3–4 vCPU）

| 指标 | core | app |
| --- | ---: | ---: |
| 冷构建（本机 / CI job 内） | 31.9–34.2 s / **452 s（83% job）** | 35.5–37 s / **314 s（83%）** |
| 纯测试 串行（本机 / CI） | 18.7 s / 55 s | 24.2 s / 41 s |
| 纯测试 并行（本机） | 5.4–5.65 s（+串行批 0.24 s） | 4.9 s |
| CI job 总计 | **543 s** | **379 s** |

- 整体 CI **9 m 08 s**，其中构建占 83%。根因：`scripts/check-warnings.sh`（Sources + `-warnings-as-errors`）与 `scripts/run-swift-tests.sh` 的 `swift test` 使用不同 flags，SwiftPM 视为不同构建配置 → **同一份代码全量重编两遍**（失败 run 日志 `Build complete! (202.13s/198.81s)` 可证）。
- 缓存现状：`.github/workflows/ci.yml:156-164`（core）与 `:204-213`（app）缓存 `.build` + SwiftPM cache，但 key 只含 `Package.swift`；warnings 编译的 scratch 不在缓存里 → 精确命中仍 9 m 03 s。`CLANG_MODULE_CACHE_PATH` 未缓存（督导器把它指进内存卷，CI 每次冷）。
- 双包重复：`gather-app/Package.swift:81-83` 以 path 依赖 core；app `.build` 915 个对象中 428 个是 core（46.8%，8 个 core target），本机折算 16–21 s，CI app job 约 60–100 s。
- 分片不划算：每片独立 `swift test` 会带来 2× 构建，墙钟仅省约 1 min（CI 串行本身不是瓶颈）。

| # | 动作 | 类型 | 预估 CI 收益 |
| ---: | --- | --- | --- |
| 1 | warnings 拆独立 job（或让 warnings 与 tests 共享同一 scratch/flags） | 只改 CI | core 543→≈300 s 冷 / 90–150 s 热；关键路径 9 m→≈5 m |
| 2 | cache key 加 `github.sha` + 缓存 warnings scratch | 只改 CI | 热 job ≈120–180 s，关键路径 ≈2–3 m |
| 3 | 清掉 114 条测试警告后统一 `swift test -warnings-as-errors` | 脚本 + 测试代码 | 省掉一轮 warnings 编译（≈4.5 runner-min） |
| 4 | 合并 core/app 为单包（或共享 core 构建产物） | 代码 | −60~100 s（去重复编译） |
| 5 | 修阻塞锁后 CI 开 `--parallel` | 代码 | 测试段 −25~35 s |

**结论**：测试热点（§4.5）只影响「测试段」（CI 55 s / 41 s），而 CI 的 83% 在构建——两条优化应分开排期：先做 CI-only 的 ①②（收益最大、风险最低），再做测试热点 ①–⑤（主要收益在本地回路与并行墙钟）。

### 4.7 优化落地与前后对比（2026-12-08）

| 项 | 改动 | 前 → 后（本机） | 证据/备注 |
| --- | --- | --- | --- |
| SHA-256 大输入 | `MetadataFingerprint` 两处改走 `FileHasher.sha256Hex`（macOS CryptoKit，Linux 回退纯 Swift）；新增 `sha256Hex` 的 NIST 向量 / padding 边界（17 组长度）/ 1 MiB / 与 `sha256File` 同输出用例；S3 官方向量补 body 哈希断言 | core 并行 **5.05→1.19–1.34 s**；core 串行 **18.68→12.25 s**（user 14.35→8.35）；core-only 峰值 **67.9→38.3 MiB** | 5 遍哈希里 3 遍 scanDigest 本就 CryptoKit（HEAD 事实），2 遍 contentFingerprint 是 4.42 s 来源 |
| C1 reload settle | 改注入 `reloadSettleDelay`（默认 500 ms；测试桥一律 `.zero`，新增默认值/注入断言与 settle→ack 顺序回归） | app 串行 **20.67→18.57 s**；app 1,255 例 4.7 s 绿 | 生产装配不传 runner 恒走 500 ms；顺序仍是脚本→settle→ack |
| 临时目录 RAM 化 | `GATHER_TEMP_ROOT` + `GatherProtocol.TemporaryPaths`（测试 `testTempRoot()`）；迁移 152 处测试 + 5 处生产运行时路径 | `/var/folders` 下的测试/运行时临时写入也进卷 | 生产未设置环境变量时行为不变；仍不可重定向 CoreML/UserDefaults |
| 本地 `all` 并行 | `test.sh all` 默认 core ∥ app（各自 `.build`，互不共享写面）；并行时 `TempHygiene` 只清本进程登记项 | `all` 墙钟 **14.2–14.4→11.4–11.7 s**（3 连跑全绿） | 回退 `GATHER_TEST_SERIAL_PACKAGES=1`；CI 本就是两个并行 job |
| PBKDF2 | 表内派生/校验改 1k（RFC 1/2 次向量保留）；保留 `defaultIterations==100_000` 与 share.json 值断言 | core ≈−0.9 s（Wave3 口令派生用例 1.24→0.36 s） | S3 发布仍走生产 100k（端到端覆盖未丢） |
| 失败分类 | `infer(fromReason:)` 先按生产者前缀（LOCAL_IO/NETWORK/VALIDATION）分类 | 消除 UUID 含 401 的偶发假红 | 预存在缺陷；+1 回归用例（core 1,946） |
| CI | warnings 拆独立 job（独立 cache key，修 cache key 里的 GHA 模板双括号）；测试 job 只构建一次；release needs 加 warnings | 预计关键路径 9 m→≈5 m 冷 / 4–5.5 m 热（再加源感知 cache key 才到 2–3 m） | 托管 runner 实测待核实；门禁 `check-docs-facts` 已允许 warnings job |

**延后（已写 docs/cleanup-backlog.md §11）**：app 轮询地板（`awaitStableCount` 22×300 ms≈6.6 s）、JobService 13 个负向窗口≈2.75 s、三条全仓静态门禁≈1.3 s、proof.js/ExportPost，以及三处纯 Swift 行级大载荷（`NavigationService`/`ExportService+Plan`/`ProofFeedbackService.batchId`）。

## 5. 证据与复现

- 普查明细（规模/门禁/hermetic/成本/运行器/写盘清单/复现命令）：`.gather/test-review/census.md`（390 行，只读产物）。
- 内存盘实测原始日志：`.gather/test-review/logs/`（`build-core-ramdisk.log`、`ram-run-batch{1,2}.log`、`app-run-ramdisk.log`、`serial-run-core.log`、`disk-control.txt` 等）。
- 热点分析报告：`.gather/test-review/hotspot-static.md`（静态）、`hotspot-dynamic.md`（事件流/分布）、`pipeline-cost.md`（构建/CI）。
- 事件流与 CPU 采样：`.gather/profile-logs/20261208-191210-73492`（core）、`…-191236-73937`（app）、`.gather/test-review/logs/sample-core.txt`。
- 复测入口：`./scripts/profile-tests.sh core|app --top 40`（串行、事件流）、`./scripts/test.sh core|app`（默认 256 MiB 卷）、`python3 scripts/lib/test_ram.py --self-test`。
- 关键命令：

```bash
# 规模与门禁口径（只读）
python3 scripts/lib/swift-counts.py --self-test
./scripts/test-shard.sh core 8 --dry-run
python3 scripts/audit-test-costs.py --top 20
# 串行名单（与 test.sh:134 同一条 grep）
grep -rlE 'GatherLogger|slowTransaction' desktop/native/gather-core/Tests/GatherCoreTests \
  --include='*.swift' | sed 's#.*/##; s#\.swift$##' | sort -u | paste -sd'|' -
```

---

附：本文所有"实测"均在 2026-12-08 本机（18 核 / 48 GB / macOS 27.2 / Swift 6.4.2）完成；CI（macos-26 runner，3–4 vCPU）上的绝对耗时不同，结论以"口径差异"为准。
