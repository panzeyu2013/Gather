# 清理欠账清单（Cut 0 盘点）

> 2026-10-30：`check-docs.sh` 与 `docs/archive/` 已移除；文中历史路径仅作记录。
> 依据：原 refactor 设计文档 §1 / §8 / §9（已清理，见 git 历史）。
> 盘点日期：2026-10-21。仓库：`~/Gather`。
> 本文件只做**盘点**，不删除任何代码；删除动作在对应 Cut 内执行，且必须与本文件的验收命令一一对应。
> 标记约定：**【已确认】** = 有源码/命令证据；**【疑似】** = 静态扫描结论，需运行期或人工确认；**【需验证】** = 需 `EXPLAIN QUERY PLAN` / 基准 / 手工操作确认。

## 0. 证据口径与复现

- 引用计数：把 Swift **字符串字面量**（含 `"""..."""`）作为 SQL 文本提取，统计表名/列名出现次数；注释与普通标识符不计。core 源计数**排除** `Schema.swift` 与 `Migrations.swift`（DDL/迁移单独列出）。
- public 符号：正则提取 `public (final|nonisolated|@attr)* (struct|class|enum|protocol|actor|func|var|let|typealias|init)`；"零引用" = 自身文件外 core Sources 计数为 0 且 app Sources 计数为 0。
- 行号会随并行修改漂移；引用前重新 `read` 核对。本文件所有行号来自 2026-10-21 扫描。
- 复现命令见 §9。
- `docs/baselines/cleanup-baseline.json`（并行 Cut 0 产出）与本文 §5 数字口径不同处已注明；ratchet 以此 JSON 为准。

## 1. 摘要数字（Cut 0 冻结基线）

| 指标 | 数值 |
| --- | --- |
| Swift 文件 / 总行数 | 257 / 102,938（含 core `Package.swift` 77 行） |
| core Sources / Tests | 93 文件 / 37,604 行；88 文件 / 28,441 行 |
| app Sources / Tests | 46 文件 / 29,083 行；29 文件 / 7,733 行 |
| public 声明 | 2,298（type/func 1,012；var/let 1,286）；public 行 3,178 |
| 表 / 列 / 索引 / 外键 | 44 / 391 / 62 / 63 |
| 命令面 | 118（sync 82 + async 36） |
| 测试 | `@Test` core 994、app 301 |
| 删除面 | CL-01 已删 7 文件 / 4,052 行（118 命令）；CL-02/11 待删 Migrations 1,628 + MigrationTests 169 行 + 快照 |

## 2. §8.2 CL-01..CL-20 可执行清单

> 每条：位置 / 规模 / 处置 / 目标 Cut / 验收 / 风险。状态规则见 §7。

### CL-01 Router / JSON 命令面 / 生成器 —— status: done（2026-10-22，B8.4/B8.5）
- **历史位置（已删除）**：`SessionCommandRouter.swift`（3,258 行）、`Host/CommandRouter.swift`（51 行）、`Support/NativeCommandClient.swift`（77 行）；app 侧实测 14 个文件共 79 处 `.execute(`、74 条命令字面量。
- **实际删除**：7 文件 / 4,052 行（`git show HEAD:<path> | wc -l`）：SessionCommandRouter 3,258、CommandRouter 51、NativeCommandClient 77、CommandSurfaceRuntimeTests 296、NativeCommandClientTests 223、StubCommandRouter 38、check-command-surface.sh 109；另删除工作区测试支撑 AppCompositionTestSupport（约 73 行，按 D-080 差额推算，未进 HEAD）。118 命令 → 16 协议 / 110 方法。
- **验收结果**：`execute(`/`executeAsync(`/`enqueue(` 字面量 0；`SessionCommandRouter|CommandRouter|NativeCommandClient|WebResponse|StubCommandRouter` 源文件引用 0；check-no-legacy 的 R5 全部 enforced 0；app 455/55、core 1080/149 绿。
- **风险**：已由 API 输入类型/`Confirmed<T>`/`PhotoPathPolicy` 承接；行为覆盖见 cut1-completion-report（已清理）。

### CL-02 迁移链 / 旧 Schema / 快照 —— status: done（2026-10-22，S5c-2b-3b-2b-3）
- **结果**：删除 `Migrations.swift`（1,628 行）与 `SchemaV1Transition.swift`（121 行）；`Schema.swift` 649→14（仅 `activeAnalysisJobStatusSQLList` + check-docs 版本镜像）。`MigrationTests` 改写为 fresh-only（43 表 / user_version=1 / 无 legacy 表列）。
- **现状**：`SchemaV1.swift` 是唯一 DDL 真相源；生产 `Database.open(at:)` 建库/重置（不兼容库含 -wal/-shm 整体改名）；旧 schema 快照（schema 35）仅作历史，不参与门禁。
- **验收**：`MigrationRunner`/`SchemaV1Transition` 引用 = 0；fresh 库经 `SchemaV1.sql` 与 `Database.open` 两条路径同形。

### CL-03 outbox + writeback 双状态机 —— status: done（2026-10-22，S5c-2b-3b-2b-3）
- **结果**：删除 `MetadataOutboxRepo`(897)/`WritebackRepo`(205)/`MetadataSyncCoordinator`(1230) 与 4 个测试文件（1,983 行）；`metadata_outbox`/`metadata_outbox_sessions`/`writeback_items` 与 sessions 3 列随 SchemaV1 不再建表。
- **现状**：四域 confirm/cleanup/finalize/replay 全走 `DeliveryCoordinator` + `deliveries/delivery_sessions/delivery_items/delivery_intents`；`MetadataMutationService` 手动队列落 `delivery_items`（module=.metadata）；`MetadataSyncError` 收敛为 `DeliveryError` 的四个稳定码。
- **验收**：三旧表/3 列在 Sources/Tests 引用 = 0；`DeliveryCoordinatorTests`/`DeliveryRepoTests`/`DeliveryIntentRepoTests` 覆盖 confirm 单事务、cleanup 崩溃回放与外改冲突。

### CL-04 4 套 stale 守卫 —— status: deferred（2026-10-22，post-refactor r8 P1-3）
- **位置**【已确认】：Gallery `Gallery/GalleryViewModel.swift:241`（`fetchGeneration`，使用 :455/513/725-754）；Library `Library/LibraryViewModel.swift:334`（`latestRequestID`，:665-691）；Similarity `Similarity/SimilarityViewModel.swift:319`（`tierRequestID`，:472-482）；Culling `Culling/CullingViewModel.swift:211`（`pageVersion`，增点 `CullingViewModel+Actions.swift`；用处 `CullingViewModel+Load.swift:42`、`CullingGrid.swift:322`、`CullingViewModel+Keywords.swift:44`）。（原记 `CullingView.swift:133`，该文件现仅 192 行，行号已失效）
- **未完成原因（r8 P1-3）**：`Support/RequestGate.swift` 自 4a-0 起就是零生产调用点（仅 `RequestGateTests` 引用）；`Support/ViewState.swift` 同样零生产调用点（R4 P2-8）。4 套私有代次从未迁移，本轮又不能改 Gallery/Library/Similarity/Culling 的业务 VM，无法给出“统一实现 + 对等测试 + 旧代码删除”的 done 证据。
- **处置（2026-10-22）**：不保留“以后可能用”的类型储备，删除 `Support/RequestGate.swift`（34 行）、`Support/ViewState.swift`（49 行）及 `Tests/GatherAppTests/RequestGateTests.swift`（4 例/58 行）、`ViewStateTests.swift`（8 例/98 行），共 **4 文件 / 239 行 / 12 例**；4 个 VM 的私有代次原样保留。
- **验收偏差**：原验收 `grep -rnE 'fetchGeneration|latestRequestID|tierRequestID|pageVersion' gather-app --include='*.swift'` = 0 **未达成**；实测仍 **37 行**（fetchGeneration 16 / latestRequestID 5 / tierRequestID 7 / pageVersion 11，其中 2 行双命中）。`RequestGate` 在生产与测试中的引用均为 0。
- **解除条件**：真正决定统一时，先按 4 个 VM 的代次语义（Library 同时比较 generation + requestID、分页与刷新共用一个计数）重新设计，再新建类型并补乱序/取消/重入测试；不得只建类型不接线。
- **残余**：`GatherUI/Support/LoadPhase.swift:9/18` 注释经 2026-10-22 16:48 复核已无 `ViewState` 引用（并行工作区已修；本轮按白名单未改 Sources）；`scripts/check-duplicate-symbols.sh` 的 RequestGate 规则与“Cut 4 落地”文案已于最终清理移除（原记录 final-cleanup-docs.md 已清理）。
- **风险**：守卫语义差异（Library 同时比较 generation + requestID）合并时丢条件；分页与刷新共用 generation 的副作用。

### CL-05 度门控 BFS + 双聚类 —— status: done（2026-10-22，5b-1 / 5b-2a）
- **历史位置（已删除）**【当时已确认，共 5 份 BFS + 1 回退】：`Similarity/ClusterEngine.swift` 的 `waveBfsOverFilteredRows`/`recomputedBfs`/`waveBfsOverRows`（3 份）；`Similarity/IncrementalClusterer.swift` 的 `groupComponent`/`groupComponentScanning`（2 份）；回退路径 `Services/SimilarityService.swift` 增量失败后的全量 buildState。双聚类 = ClusterEngine（753 行）+ IncrementalClusterer（748 行）。
- **实际删除（5b-2a，同一 PR）= 1,161 行**：ClusterEngine.swift **753**（整文件删除）+ IncrementalClusterer **748 → 340（−408）**；`buildState`/`ParsedHashes`/`ComponentGraph`/`connectedComponents` 随实现消失。BFS 由 **6 份 → 2 形态**（`DegreeGatedBFS.components` / `groups`，D-149 口径；盘点时按 5 份 + 1 回退记）。
- **现状**：唯一实现 = `ClusterGraph.swift`（784 → 943 行，迁入 HashEntry/ClusterResult/ClusterGraphError/defaultMaxBitsetEntries/runSequential/runTiers）+ `ClusterGraphPipeline.run/runTiers` 单趟产 result+state；Duplicate/AppComposition/Similarity 三个注入点同一实现。5b-1 另把多档 4 位图并成 1 份（32k 档 537MB → 134MB）。
- **验收结果**：`grep -rnE 'func .*[Bb]fs|groupComponent' GatherAnalysis/Similarity GatherDomain/Services` = **0 代码**（仅 2 行注释记述已删实现）；golden `cluster-fixtures.json` 17 例锁 pipeline（global + sequential）；增量 200 次随机 × 3 参数与全量 state 逐位一致；core 1060/152 绿。
- **残余**：>32768 streaming 组内序仍为 wave（旧 stack 未复刻，划分/种子/state 已逐位对账）；10k/100k 基准档位归 5d-2。

### CL-06 HNSW 死代码 —— status: done（2026-10-22，5b-2a + 5d-1）
- **历史位置（已删除）**【当时已确认】：`Face/VectorIndex.swift` 的 HnswConfig/HnswHits/CosineHnswIndex；`GatherCoreBenchmarks/main.swift` 的 benchHnsw；测试 `Reconciliation/VectorIndexReconciliationTests.swift` 的 HNSW 对账段。
- **实际删除（5b-2a）= 548 行**：`VectorIndex.swift` **866 → 370（−496：CosineHnswIndex 471 + FaceVector + HnswConfig/HnswHits + 3 个 error case）**，bench `main.swift` **333 → 281（−52：benchHnsw + bruteForceTopK）**；测试 323 → 213 行、5 → 3 例（−2：hnswTopK / rejectsDimensionMismatches），并取消 `GATHER_RECONCILIATION_VECTOR` gate（改默认运行）。
- **5d-1 收尾 = 2,418 + 453 行**：fixture `Tests/GatherCoreTests/Reconciliation/Fixtures/vector-fixtures.json` 删 `hnsw` 段 **2,418 行**（143,273 → 140,855 行，3.66MB → 3.63MB，`hnsw` 键消失）；生成器 `scripts/reconciliation/generate-vector-fixtures.mjs` 重写为只产 LSH（**1,016 → 563 行，−453**；删 HNSW 参照实现/DEFAULT_HNSW_CONFIG/getLevels/bruteTop1），`--check` 与入库 fixture 逐字节一致；bench README 删 hnsw 行。**2026-10-24：该 fixture 与生成器均已删除，Vector 测试改为配置/空索引/自召回行为用例；召回由 benchmark 输出。**
- **验收结果**：`grep -rn 'CosineHnswIndex|HnswConfig|HnswHits|benchHnsw' --include=*.swift` = 5 行（全是"已删除"注释，无代码引用）；`swift test --filter VectorIndexReconciliationTests` 3 例绿；LSH 召回 fixture 数字未变（total 0.8436，5 桶 0.629/0.732/0.848/0.966/0.992）。
- **现状**：保留 `CosineLshIndex`（Clusterer 候选生成生产在用；Matcher 只剩实例级 `matchAgainstLibrary`，批量 `match(clusters:)` 自 5c-1 起走精确扫描、5d-2 起不再建 LSH）；`VectorIndexError` 被 LSH 共用。

### CL-07 两套缩略图 loader / 两套 @State —— status: pending，Cut 4
- **证据（2026-10-24 复核）**：`GatherUI/Support/PhotoThumbnailView.swift` 仍有 **3 个** `load(for:)`
  （:236 / :429 / :710）与三套 `@State`（:168-173 / :303-307 / :667-668），`ThumbnailLoader` 未抽取；
  原「2 套」已漂移为 3 套（新增第三个缩略图视图）。
- **位置**【已确认】：`Support/PhotoThumbnailView.swift` — @State `:164-168`、`.task(id:)` `:211-218`、`load(for:)` `:222-260`；`FaceCropThumbnailView`（同文件）— @State `:289-293`、`.task` `:342-345`、`load(for:)` `:415-449`。
- **处置**：抽一个 `ThumbnailLoader`（状态机 + 缓存键 + 取消），两个 View 只保留布局/裁切差异；缓存键统一为 `photo:<path>#<size>#<preview>` 与 `facecrop:<path>#<size>` 两类，由 loader 生成。
- **验收**：同文件 `load(for:)` 仅 1 处；两 View 各有 #Preview；A/B 检查：切档位不闪图、不错图。
- **风险**：facecrop 键刻意不含 bbox（:408-412 注释说明），合并时误加 bbox 会导致每脸解码整图。

### CL-08 6 个 VM 的 errorMessage/notice —— status: done（2026-10-24 复核，Cut 4 已落地）
- **证据（2026-10-24 复核）**：GatherUI 中 `var errorMessage: String?` = **0**（`grep` 实测）；
  7 个页面改为 `CommandError` 驱动（如 `SettingsViewModel.swift:36` 的 `errorMessage: CommandError?`）；
  唯一残留是 `GatherHost/AppBootstrap.swift:67` 的启动错误（宿主状态，不属于 VM）。
- **位置**【已确认，实测 7 个】：`Culling/CullingViewModel.swift:66`（原记 `CullingView.swift:102`，已失效）、`Settings/SettingsView.swift:105`、`Export/ExportView.swift:31`、`Duplicates/DuplicatesView.swift:118`、`ControlCenter/SessionControlView.swift:26`、`FaceKeywording/FaceKeywordingView.swift:86`、`Similarity/SimilarityViewModel.swift:332`。计划写 6 个，实测 7 个。
- **处置**：统一 `GatherError` + `CommandError`（`ViewState<V>` 已于 2026-10-22 删除，见 CL-04）；删除存储型 `errorMessage: String?`。
- **验收**：`grep -rn 'var errorMessage: String?' app` = 0；错误横幅由 `LoadPhase.failed(CommandError)` / `CommandError` 驱动（不再使用已删的 `ViewState`）。
- **风险**：现有文案含本地化模板，改 GatherError 后需 en/zh 键位对齐（Localization 测试）。

### CL-09 SessionDraftCache / pending 容器 / isActive —— status: done（2026-10-24 复核，Cut 4 已落地）
- **证据（2026-10-24 复核）**：`SessionDraftCache` 生产引用 = **0**（仅 2 处注释提及）；
  `RootView.swift` **257 行**（验收 ≤300）；4 个 pending 容器由 `WorkspaceIntent`（take-and-clear）替代；
  `isActive` 已转为 VM 的**可见性**语义（`CullingViewModel.isActive` 等，非旧 RootView 常量）。
- **位置**【已确认】：`Sources/GatherApp/RootView.swift:289-345 SessionDraftCache`（`pendingExportIntent:329`、`pendingCullingConflicts:331`、`pendingFaceAnalyze:335`）；`isActive` 传参 `:617/639/665/684`；`.id(languageVersion)` `:423`；`languageVersion` 状态 `:367/435`。RootView 共 1,005 行。
- **处置**：`SessionStore` + `SessionWorkspace` + `WorkspaceIntent`（take-and-clear）+ `isVisible`；删除 draftCache 与 4 个 pending 容器。
- **验收**：RootView ≤300 行；`grep 'isActive|SessionDraftCache' app` = 0；意图"消费即清"测试。
- **风险**：跨页跳转意图（index→culling/export/face）丢失；多窗口 tab 复用同一 draftCache 的时序。

### CL-10 .id(languageVersion) + l( 直调 —— status: done（2026-10-24 复核，Cut 4 已落地）
- **证据（2026-10-24 复核）**：`GatherLocalization.l(` = **0**；`.id(languageVersion)` 生产代码 = **0**
  （4 处命中全在注释里，说明「不再整树重建」）；`l10n(` 经 `LanguageStore` + Environment 驱动。
- **位置**【已确认】：`.id(languageVersion)` 仅 `RootView.swift:423` 1 处；`GatherLocalization.l(` 全 UI **1,439** 处（计划 1,497，漂移 -58，需在 Cut 4 重扫）；`Support/GatherLocalization.swift`（含 3 处 @unchecked Sendable）。
- **处置**：`LanguageStore` + Environment `L10n`；codemod `l(`→`l10n(`；删除 `.id` 与全局锁盒（菜单/Delegate 保留只读入口）。
- **验收**：`grep 'GatherLocalization.l(' app` = 0（菜单除外 allowlist）；`check-l10n.sh`；切语言页面状态保留（手工）。
- **风险**：1,439 处机械替换误改注释/格式串；`String(format:)` 需改 `l10n.format`。

### CL-11 兼容测试 —— status: done（命令面 2026-10-22 B8.4；迁移测试 2026-10-22 S5c-2b-3b-2b-3）
- **位置**【已确认】：命令面 `CommandSurfaceRuntimeTests.swift`（296 行）、`Support/StubCommandRouter.swift`（38 行）、`scripts/check-command-surface.sh`（109 行）已删除；`Tests/GatherCoreTests/Database/MigrationTests.swift:1-169` 与 errorMessage 断言仍待 Cut 2。
- **处置**：命令面测试已由 `Tests/GatherAppTests/API*Tests.swift` 行为测试替代；迁移测试在 Cut 2 S5c-2b 删除/改写。
- **验收**：命令面文件不存在（已满足）；`MigrationTests`/`schema.snapshot` 引用在 Cut 2 归零；errorMessage oracle 改为 GatherError 断言。
- **风险**：删除黄金清单后"某条命令漏迁"无提示——已用 Cut 0 的 118→API 映射表兜底，并在完成报告记录逐域测试。

### CL-12 测试 helper 重复 —— status: done（2026-10-22，Cut 0 收口 + 6b 复核）
- **位置**【已确认】：`LockedBox` ×3 — `app Tests/SimilarityViewModelTests.swift:55`、`LibraryViewModelTests.swift:20`、`GalleryViewModelTests.swift:22`；`AsyncGate` ×4 — `app Tests/SimilarityViewModelTests.swift:16`、`core Tests/FaceKeywordingServiceTests.swift:27`、`SimilarityServiceTests.swift:45`、`DuplicateServiceTests.swift:47`；`ResponseBox` — `app Tests/CommandSurfaceRuntimeTests.swift:31`；`JobEventSink` — `app Tests/GlobalInfraTests.swift:124`。
- **处置**：core/app 是**两个独立包**，不能共享同一文件：各自建 `Tests/Support/TestBoxes.swift`（各一份），并让 `check-duplicate-symbols.sh` 的 allowlist 只允许这 2 个位置。
- **结果（实测）**：`LockedBox` 1 份（`app Tests/Support/LockedBox.swift`）；`AsyncGate` 每包 1 份（app `Support/AsyncGate.swift` / core `GatherTestSupport/AsyncGate.swift`）；`ResponseBox` 随命令面删除；`JobEventSink` 仅 `GlobalInfraTests` 私有 1 份。`check-duplicate-symbols.sh --strict` OK（越界 0）。
- **附带**：`makeMigratedDB` → `makeTestDB`（1 定义 + 79 调用，40 文件），合并临时别名层；见 D-162。
- **验收**：`grep -rn 'class LockedBox|class AsyncGate|class ResponseBox|class JobEventSink' Tests` 只剩每包 1 份。
- **风险**：跨包无法 import 测试 target；合并后各测试文件的 `private` 语义变化导致命名冲突。

### CL-13 未接线/死 API —— status: done（删除面 2026-10-22 / 5b-2a；命名收尾 5d-2）
- **历史位置（已删除）**【当时已确认】：`Face/ClusteringImpact.swift:1-442`（`FaceClusteringImpact`/`Estimator`/`Parameters`/`Error`）仅被 `ClusteringImpactTests` 引用，无 Service/UI 入口；`Face/Encoder.swift` 四处 `embeddingDim` 形参在函数体内从未读取。
- **实际删除 = 1,114 行**：`ClusteringImpact.swift` **442**（整文件）+ `ClusteringImpactTests.swift` **672（9 例）**；`FaceEncoder` 的 4 处 `embeddingDim` 形参随签名收敛删除（函数体从未读取），维度改由 `FaceEncodeResult.embedding.count` + `modelInfo.embeddingDim` 决定。
- **验收结果**：ClusteringImpact 已随 5b-2a 消失（`grep -rn 'ClusteringImpact' --include=*.swift` = 0）；`embeddingDim` 仅剩落库/模型信息面（`FaceEncodeResult`、`LiveSettingsAPI`、`SettingsView+Model`、`FaceRepo`），Encoder 形参 0。
- **产品决策**：ClusteringImpact 选择删除而非接入"重聚类影响预览"——442 行算法 + 672 行测试且无任何 Service/UI 入口（D-149）。若后续需要"参数变更影响预估"，按 git 历史恢复并重新评审。
- **5d-2 命名收尾**：`GatherPersistence/Database/ImageCache.swift` → **`SHA256.swift`**（纯改名，SHA-256 逻辑未动；文件头/类型注释改为与 `FileHasher` 同一分工口径）。旧名仅余 `FileHasher.swift` 与 4 个 `GatherDomain/Services` 注释中的历史引用（不在 5d-2 可写范围，转 Cut 6 一并改注释）。

### CL-14 死表 / 死列 / 死索引 —— status: done（2026-10-22，S5c-2b-3b-2b-3；legacy 表/3 列随 SchemaV1 删除）
- **处置**：SchemaV1 不建 4 张表、13 列、4 个死索引；Repo 同步删。
- **验收**：`check-schema-v1.sh` 表/列/索引清单与 V1 一致；死表引用 = 0。

### CL-15 构建垃圾 —— status: done（Cut 0，2026-10-21）
- **位置**【已确认】：`desktop/native/swbuild.tmp.E9odRAWk`、`.NkPaZ2Mo`、`.dGpNC3SZ`（3 个空目录，0B）；根 `.DS_Store`（6,148B）。`.gitignore` 已由并行工作加入 `swbuild.tmp.*` 与 `.DS_Store`。
- **处置**：已物理删除 3 个空目录与根 `.DS_Store`；`.gitignore` 已加入 swbuild.tmp.*、.DS_Store、.gather/、*.sqlite.incompatible-*。
- **验收**：`find desktop/native -maxdepth 1 -name 'swbuild.tmp*'` = 0；`git status` 干净。
- **风险**：低。注意 **不要** 删 `.build/`（sandbox 缓存共用）。

### CL-16 历史文档 / ADR 漂移 —— status: done（2026-10-22，6b）
- **原位置**【已确认】：`docs/reviews/` 22 篇 + `assets/`；`docs/ADR.md` 的 schema 34/43 表等历史数字。
- **实际处置**：18 篇 reviews → `docs/archive/reviews/`（`assets/` 随迁，图片相对链接保持可用），`docs/reviews/` 留 4 篇 + README；10 篇 Cut 文档 → `docs/archive/cuts/`；新建 `docs/archive/README.md` 索引并写明"行号为当时快照"。全仓 md 入链按新路径重写，md 链接检查 0 缺失。**（2026-11-18 起该 archive 已随文档清理一并移除，见下方「2026-11-18 后续」。）**
- **当前口径**：根 README / docs README / DEVELOPMENT / ROADMAP / ADR 改为 8 target、SchemaV1 43 表/373 列/69 索引/62 FK（user_version=2）、无 Router/118 命令、16 协议/110 方法、179 错误码、core 1,100/165 + app 617/68。
- **快照**：`docs/fixtures/schema.snapshot.json` → `docs/archive/schema.snapshot-v35.json`；ADR-006 注明历史、ADR-029 标题加"（schema 34，历史）"。
- **验收**：`./scripts/check-docs.sh --strict` PASS；自建 md 链接检查 0 缺失。
- **残余**：历史文档正文中的旧代码路径仍是快照值（不改正文结论）。
- **2026-11-18 后续**：按用户指示清理评审/验证类文档——`docs/reviews/`、`docs/validation/`、`docs/test-runtime-audit.md` 全部移除（无 archive、无 redirect stub）；根 README、docs/README、DEVELOPMENT 与设计计划中的入链/提及同步改为「已清理」。
- **2026-11-19 CI 首跑修复（allow-growth 记账）**：macOS CI 暴露并修复 3 处问题（core 测试缺 import GatherTestSupport；JobService.waitForResult 的「succeeded 但内存结果未取」竞态；多个轮询测试固定窗口断言抖动改 quiescence 断言）。其中 JobService 竞态修复 +8 行 GatherApplication LOC → module-size 基线显式 --allow-growth 重钉（GatherApplication 37677→37685、core Sources 102100→102108）；另 app 测试新增共享 awaitStableCount helper（Tests LOC 仅告警）。
- **2026-11-19 优化 Wave 8（本平台可实现的测试优化）**：新增 report-only `scripts/audit-test-costs.py`（8 类成本代理 + 加权 Top，`--self-test` 73 项、`--json` 供前后对比，已用其对全仓 340 文件建基线：db_open 69 / temp_io 588 / sleep 16 / process 5 / vision_ml 4 / large_image 93）；CI gates 接入 `profile-tests.sh --self-test` 与 `test-shard.sh --self-test`（合计 <0.2s）；`run-swift-tests.sh` 增加 `TEST_EVENT_STREAM` 透传（默认关闭）；静态成本改造：5 文件 8 处图像循环 `autoreleasepool`、`CullingSortPaginationTests` 的 `Database.openInMemory`→`makeTestDB`（Linux 微基准 15.6→3.2ms/次，13 次≈省 161ms/套，需 macOS 实测）、10 个同构临时目录 helper 收敛到 `makeTempDir`（审计 temp_io 588→568、score 5604→5542）。测试计数 3209/420/14809/17 不变。
- **2026-11-19 优化 Wave 7（测试性能：内存/耗时/读写/CPU）**：新增 macOS 剖析与分片工具 `scripts/profile-tests.sh` + `scripts/lib/test-profile.py`（Swift Testing 事件流 per-test 耗时 + `/usr/bin/time -l` real/user/sys/max RSS，Top N/suite 聚合）与 `scripts/test-shard.sh`（按顶层 @Suite/@Test 单元轮转生成 `--filter`；Linux dry-run/自测可验，解析器 49 项、分片器 14 项断言）；默认 PR 套件去重型化（7 处循环图像 autoreleasepool、1 处固定 2×300ms 等待改条件等待、移除无效 37MB 模型 cache 清空；其余 sleep 均有时序语义保留）；Linux 微基准（DDL 42KB/144 语句，3.1ms/库）**决定不改 makeTestDB**（全套占比 <5%），文件库→内存库仅 1 处（TriageService 8.1→3.1ms/例）；14 个测试文件收敛临时目录与占位文件 IO（净删约 190 行写盘块、自建 tempdir 38→28）。tests_loc core 62,442 / app 36,932（只降）。**37MB CoreML 模型编译**需 Sources 注入点（P1，跨轮）。
- **2026-11-19 优化 Wave 6（续）**：`scripts/lib/swift-counts.py` 成为测试计数单一实现（catalog/report-baseline/docs-facts 复用，删除 ~215 行重复 mask/count，输出逐字节等价）；app 测试 P2 精简（API-live error helper 13→1、VM 建库夹具 4→1、l10n 3 例并入门禁覆盖、ReviewFix 1 例迁断言，净 -153 行/-4 @Test/-8 断言）；发布/流程续优化（build.sh 删除重复 core 构建，每次发布省 1–3 分钟；CI cache key 加工具链指纹与 runner.arch；`verify-release-bundle.sh` 新增 Linux 可跑 `--self-test` 并接入 CI；release runner 要求写入注释）。基线重钉：test-catalog 3209/420/14809/17；structure-baseline tests_loc core 62,495 / app 36,920。
- **2026-11-19 优化 Wave 5（P2/P3 全量推进）**：Protocol 契约测试参数化（16 文件 roundtrip/keys 合并：测试文件 -737 行、@Test -59、断言行 -179 站点，键/样本零丢失，helper 集中断言）；core 测试替身收口（7 份 DeliveryFilePort / 8 份 XMP / 7 份 MetadataMutation / 2 份 FaceWriteback → 共享 Recording* fake，净 -502 行，用例/断言 0 变化）；app 测试支撑收口（Stub APIs 逐属性访问器收敛 + Gallery/Noop/XMP/Mutation fixture 共享，净 -965 行）；发布流程精简（build.sh -117、build-appintents -35、CI release 段 -63，新增 `scripts/verify-release-bundle.sh` 解包验收与 C1 SDK preflight，原始文件净 -214 行）。合计：测试代码 101,638→**99,568 行（-2,070）**、@Test 3,272→**3,213（-59）**、断言站点 14,996→**14,817（-179）**、@Suite 420 不变；test-catalog 基线重钉 3213/420/14817/17，structure-baseline tests_loc core 62,495 / app 37,073。所有删改需 macOS 首跑验证。
- **2026-11-19 测试精简与流程优化**：删除 2 个被同层测试取代的 app 测试文件（APIFaceUITests/APISimilarityUITests，未对等用例已迁入对应 ViewModel 套件）+ 2 个 core 重复 history 用例；15 份 `jsonKeys`/`ContractTestError` 收口为 `Protocol/ContractTestSupport.swift`。测试代码 **102,431→101,638 行（-793）**、@Test **3,280→3,272（-8）**、@Suite **422→420（-2）**、断言 **15,041→14,996（-45）**、测试文件 336→335；catalog 基线迁 `docs/baselines/test-catalog-baseline.json`（新增 `--write-baseline` 与 skip 站点 ratchet）；CI/本地测试统一到 `scripts/run-swift-tests.sh`（CI 两个 14 行 heredoc 归一、app 测试 job 与 core 并行、去掉重复的 App executable build 步骤、失败日志上传），`test.sh` 增加 `--no-parallel`/`TEST_TIMEOUT`/`TEST_LOG`/`--clean-temp` 并删除 `clean-test-temp.sh`；process 侧 CI YAML 净 -13 行、单点维护 1 处。macOS 墙钟收益未实测。
- **2026-11-18 门禁/基线精简**：`check-repo-hygiene.sh` [c] 的扫描量下限同步从 60 md/100 links 下调为 10/10 —— 这是 docs/reviews+validation 清理后文档语料 106→15 篇的配套调整（非静默放宽，仍 fail-closed）。其余：12 份 ratchet 基线 → `docs/baselines/` 下 6 份（structure 6 合 1、surface 2 合 1、cleanup/perf/design-system/port-row 迁入；统一 schema=2、去 generated_at、`--write-baseline` 原子只改本 section）；23 道 Linux 门禁总耗时 11,983→2,927ms（protocol-surface 13.8×、duplicate-symbols 30×、select-star 14×、test-catalog 5.6×、repo-hygiene 3.7×）；新补 5 道 `--self-test`（cleanup/perf-ratchet/layering/domain-events/coded-errors，CI 共 10 个 self-test step）。

### CL-17 重复常量 / 清单 —— status: pending，Cut 4/5
- **证据（2026-10-24 复核）**：rawExtensions 定义已收敛到 PhotoFileTypes.rawExtensions
  （GatherProtocol/Protocol/PhotoFileTypes.swift:22），其余 3 处只是别名
  （AssetRepo.swift:39、PhotoRepo.swift:158、PhotoAssets.swift:13），别名尚未合并；
  轮询间隔散落 .seconds( 共 23 处；PollingPolicy 未落地。
- **位置**【已确认，按符号而非行号取证】：grep -rn 'static let rawExtensions' Sources =
  1 定义 + 3 别名；轮询间隔见 SessionControlView.swift、SimilarityViewModel.swift、
  GalleryViewModel.swift（行号随重构漂移，引用前重新 grep）。
- **处置**：扩展名清单收敛到 `PhotoFileTypes`（GatherProtocol）；轮询抽 `PollingPolicy`（active/idle/debounce 三档）。
- **验收**：`grep -rn 'rawExtensions' Sources` = 1 定义 + 只读引用；`PollingPolicy` 单元测试；无散落 `.seconds(` 常量。
- **风险**：RAW 判定被 SQL 拼接复用（AssetRepo:839），迁移时漏改导致导入漏文件。

### CL-18 吞错 / 弱类型残留 —— status: pending（评审修复后 ratchet 重定基线）
- **位置（2026-10-24 门禁实测）**：ratchet current/baseline = unchecked_sendable 54/54、try_optional 228/228、services_prepare 0/0、todo_fixme 0/0、with_known_issue 0/0；services_prepare 从此前 127 归零是指标口径调整（见 check-cleanup-ratchet.sh 与 docs/baselines/cleanup-baseline.json 的历史值），不是新增豁免。重点文件：CullingService.swift、MetadataService.swift、JobService.swift、CaptureOneBridge.swift。
- **处置**：逐个消除或登记豁免（`docs/baselines/cleanup-baseline.json` + 注释说明锁依据）；`try?` 只允许用于"失败可观测"的分支并记 warn。
- **验收**：ratchet 只降不升；每个剩余 `@unchecked Sendable` 有锁/不可变依据注释。
- **风险**：把吞错改成 throw 会改变 UI 错误路径与测试断言；需分批。
- **最终复核（2026-10-24）**：./scripts/check-cleanup-ratchet.sh 实测 current/baseline = 54/54、228/228、0/0、0/0、0/0（R5 删单例 −1、R6 新增 ReadConnectionPool +1，净值为 54；try? 已收紧到 228）。状态维持 pending（逐条消除仍属独立工作）。

### CL-19 旧回归测试 / 重复覆盖 —— status: done（2026-10-22 复核，保留 60 例）
- **实测（2026-10-22）**：`app ReviewFixTests` 994 行 / 45 例、`app ReviewAcceptanceTests` 135/6、`app DeepModelAcceptanceTests` 37/1、`core ReviewAcceptanceTests` 83/5、`core DeepReviewAcceptanceTests` 53/3；合计 **1,302 行 / 60 例**（计划 1,299 行漂移 +3）。外部进程 4 例（zip/sh/awk）仍在。
- **决策**：不按 test-audit §3.5 压到 761/253——保留仍保护现存行为的 60 例；`ReviewFixTests` 的 9 个重叠用例不合并（收益低、易丢 F/B 回归）；外部进程 4 例保留（真实工具验收），未改夹具。
- **验收**：`./scripts/check-test-catalog.sh --strict` PASS（163 文件、缺头注释 0、禁用 0）。
- **残余**：4 例依赖 `/usr/bin/zip`、`/bin/sh`、`/usr/bin/awk`，非 hermetic；"重写为夹具"为可选未做项。

### CL-20 未用资源 / 调试开关 —— status: done（2026-10-22，6a-1/6a-2 收口；评审修复轮 en 1,322）
- **原判定**【当时已确认】：en.lproj 1,406 键，"键字符串是否出现在任一 Swift 字面量"比对得 **49 个疑似未用**；计划中的 "DEBUG-only 路由"不存在（`#if DEBUG` = 0）。
- **5d-1 复核（实测，2026-10-22）**：en 现 **1,407 键**（脚本按 `^"key" =` 匹配命中 1,406，漏 1 个含转义引号的键）；重跑得 **62 个未被任何 Swift 文件引用**（较 49 多 13：Cut 4 的 4b 期对 en 表删 11 重复 / 裁 3 冲突 / 补 10 键，键集合已变；两次均未人工复核）。`#if DEBUG` 现 **17 行（全部在 GatherUI，为 `#Preview` 守卫，不是 DEBUG-only 路由）**，Cut 0 的 "0" 已过期。**键一个未删。**
- **5d-2 复核**：62 个未引用键**一个未删**（按任务书刻意留 Cut 6）；本刀只做文档/基准/LSH skip，不改 `Resources/*.lproj`。
- **6a-1（实测）**：删 63 en + 1 zh key（en 1,407→1,344、zh 10→9），保留 `检测模型路径`（测试钉英文值）；存量孤儿实测 32（审计仅 1 是整键子串误判），31 个登记 `legacyUnusedOrphans`。
- **6a-2（实测）**：删 12 个死符号（净 -63 行）、31 个孤儿 key（en 1,344→**1,313**）、14 处旧 section 注释；`LocalizationParityTests` allowlist 32→1，删除 `legacyUnusedOrphans`，新增"孤儿键（en 表有、代码无）仅限 allowlist"断言。
- **调试开关**：`#Preview` 14 块 / `#if DEBUG` 16 行有效（grep 18 含 2 行注释），全部是 Preview 守卫，无 DEBUG-only 路由；暂不纳入 hard fail。
- **验收（最终收尾实测，2026-10-22）**：en **1,322** 键 / zh **9**；`^"` 计 1,322 条（简单匹配 `^"[^"]+"[[:space:]]*=` 得 1,321，差 1 为含转义引号的键 `确定要删除 \"%@\" 吗？…`）；孤儿 key allowlist 1（`检测模型路径`，测试构造）；parity 测试 7 例；app 581/66（6c 时点）。1,313 是 6c 时点值，评审修复轮新增 9 个 plural/#one/FaceModelPathIssue 键。
- **残余**：删键为静态证据 + parity 断言，未做真实 en 界面逐页 A/B（GUI 不可自动化；见 cut6 审计 §7.3-6）。

## 3. 死表 / 死列 / 死索引审计（CL-14）

### 3.1 方法与口径
- 44 张表取自 `Schema.swift` 的 `CREATE TABLE IF NOT EXISTS`，与当时的 `docs/fixtures/schema.snapshot.json` 的 44 表逐一对应（集合一致；该快照已删除，见 git 历史）。
- "core 源引用" = 除 Schema/Migrations 外，Sources 中 SQL 字面量命中的次数；"测试" = core+app Tests 命中次数；app 写入次数极少（仅 photos 7、assets 13、writeback_items 2、persons 2）。
- 表名/列名也会出现在 README/注释中，已排除；SQL 拼接（`\(Self.rawExtensions)`）会让计数偏低，故低计数先标【疑似】再人工核。

### 3.2 44 表逐表判定

| 表（列/索引） | core 源引用 | 测试 | 判定 | SchemaV1 |
| --- | --- | --- | --- | --- |
| sessions (13/0) | 26 | 53 | 保留；含历史列 | 保留，见 §3.3 |
| analysis_runs (9/1) | 5 | 7 | 保留（活动流 `WorkspaceStatusService.swift:265`） | 保留 |
| photos (16/7) | 100 | 180 | 保留；metadata/result 为历史列 | 保留，删 2 列 |
| assets (5/0) | 11 | 33 | 保留；2 列只写 | 保留，删 2 列 |
| asset_files (14/4) | 25 | 27 | 保留 | 保留 |
| asset_members (6/1) | 12 | 11 | 保留 | 保留 |
| asset_link_candidates (9/1) | 10 | 2 | 保留 | 保留 |
| session_assets (5/1) | 13 | 7 | 保留 | 保留 |
| sidecar_bindings (7/0) | 8 | 3 | 保留 | 保留 |
| sidecar_binding_files (2/1) | 5 | 3 | 保留 | 保留 |
| **asset_file_metadata (15/0)** | **0** | **0** | **死表**【已确认】 | **删除** |
| sidecar_metadata_state (6/0) | 3 | 0 | 保留（`AssetRepo` 读写） | 保留 |
| asset_backfill_state (11/1) | 6 | 4 | 保留；2 列零引用 | 保留，删 2 列 |
| analysis_jobs (24/3) | 26 | 31 | 保留（核心队列） | 保留 |
| asset_analysis (11/2) | 9 | 11 | 保留 | 保留 |
| face_observations (19/2) | 24 | 25 | 保留；3 列疑似镜像 | 保留，见 §3.3 |
| face_identity_feedback (8/1) | 7 | 0 | 保留（FaceFeedbackRepo） | 保留 |
| face_analysis_state (6/1) | 6 | 5 | 保留 | 保留 |
| face_cluster_state (3/0) | 5 | 2 | 保留 | 保留 |
| face_clusters (10/2) | 28 | 21 | 保留；member_count 只写 | 保留，删 1 列 |
| face_cluster_members (7/2) | 23 | 13 | 保留 | 保留 |
| role_bindings (7/0) | 22 | 9 | 保留 | 保留 |
| similarity_hashes (6/3) | 11 | 20 | 保留 | 保留 |
| similarity_results (7/1) | 10 | 20 | 保留 | 保留 |
| similarity_result_members (4/2) | 6 | 1 | 保留 | 保留 |
| similarity_cluster_state (5/1) | 4 | 2 | 保留 | 保留 |
| similarity_cluster_meta (8/0) | 4 | 1 | 保留（V1 加 algorithm_version 等） | 保留 |
| **writeback_items (14/2)** | 16 | 4 | **替换** | delivery_items |
| app_settings (2/0) | 4 | 1 | 保留 | 保留 |
| persons (8/1) | 26 | 5 | 保留 | 保留 |
| person_embeddings (9/2) | 14 | 8 | 保留；3 列只写 | 保留，删 2 列 |
| person_photos (7/4) | 25 | 2 | 保留 | 保留 |
| photo_metadata_cache (22/5) | 23 | 10 | **镜像读模型，保留**（FilterEngine 依赖） | 保留，见 §3.3 |
| duplicate_groups (8/1) | 6 | 8 | 保留 | 保留 |
| duplicate_group_members (8/2) | 16 | 5 | 保留 | 保留 |
| **smart_albums (10/0)** | 5 | 1 | **疑似未接线**：仅 Router `album.*` | 候选删除 |
| **workflow_templates (6/0)** | 5 | 0 | **疑似未接线**：仅 Router `template.*` | 候选删除 |
| culling_decisions (11/2) | 14 | 9 | 保留 | 保留 |
| culling_history (5/1) | 9 | 7 | 保留（读点：CullingViewModel.swift:41、CullingViewModel+Load.swift:29/106/163/269；原记 CullingView:698/794 已越界） | 保留 |
| navigation_groups (10/1) | 11 | 6 | 保留 | 保留 |
| **metadata_outbox (16/2)** | 44 | 14 | **替换** | deliveries |
| **metadata_outbox_sessions (4/1)** | 25 | 5 | **替换** | delivery_sessions |
| metadata_keyword_origins (6/1) | 8 | 8 | 保留 | 保留 |
| **schema_version (2/0)** | 1（误命中列名） | 4 | **迁移设施**【已确认】 | **删除**，用 user_version |

计数说明：核心非 schema/migration 引用；列/索引来自 DDL。

### 3.3 死列 / 镜像列 / 历史列

**A. 确认死列（无任何读点，SchemaV1 不建）**

| 表.列 | 证据 | 结论 |
| --- | --- | --- |
| asset_backfill_state.path_conflicts / sidecar_conflicts (Schema:160-161) | 除 DDL/迁移外 0 命中；其余列在 `AssetRepo.swift:129-199` 读写 | 删 2 列 |
| face_clusters.member_count (266) | 只写：`FaceRepo.swift:680` 重算、`:708` INSERT、`:1004` UPDATE；读取用 `COUNT(*)` 现算（`:743`），`:10` 注释明说"派生缓存" | 删 1 列 |
| person_embeddings.quality / face_bbox (395/394) | 只写：`PersonRepo.swift:404` INSERT 列表；查询只取 `person_id, embedding, face_observation_id`（`:749`） | 删 2 列（created_at 保留） |
| assets.capture_fingerprint / status (56-57) | 只有 INSERT（`AssetRepo.swift:997`、`:1124`），无 UPDATE/SELECT 谓词；`status` 恒 `'active'` | 删 2 列 |
| metadata_outbox.owner_session_id / created_by_session_id (518-519) | 只写 + 原样拷贝（`MetadataOutboxRepo.swift:446`、`AssetRepo.swift:708-713`），无 WHERE/ORDER BY；两索引因此无支撑（见 §3.4） | 随表替换消失 |
| schema_version.applied_at (557) | 除迁移 INSERT（`Migrations.swift:82`）外 0 读点 | 随表删除 |
| writeback_items.backup_path (353) | 只写（`WritebackRepo.swift:80`），`backupPath` 无消费方（仅 record 字段 `:15/35/51`） | 随表替换消失 |
| photos.metadata / photos.result (44-45) | 仅 INSERT 常量 `'{}'`（`PhotoRepo.swift:294`），全仓无 `UPDATE photos SET metadata/result`；读取只是透传（`CullingService+Queries.swift:612-630` photoRowToData 里 result 恒为 [:]；FilterEngine:86 投影。原记 CullingService.swift:2435-2436 已越界——该文件现 145 行） | 删 2 列（Cut 2 同步删透传字段） |

**B. 疑似 / 需产品决策**

| 项 | 证据 | 建议 |
| --- | --- | --- |
| sessions.writeback_status / failed_writeback_count | 只有 INSERT/UPDATE（`SessionRepo.swift:74/91/150/155`）+ 行投影；app 侧仅测试引用（7 处） | delivery 接管后删 2 列 |
| sessions.import_source | 只有 INSERT + `SessionRow` 投影（`:12/74/91`），app 生产代码 0 引用（7 处均在测试） | 疑似删；`source_path`/`truncated_import` 被 UI 使用，保留 |
| face_observations.source_file_size / source_file_mtime_ms / analysis_signature (220-222) | 与 `face_analysis_state`(247-260) 同值冗余；在 `FaceRepo.swift:357-393` 被 join 读取做陈旧判定 | **保留**（读路径依赖），但 V1 应合并到单一 analysis_state，避免双写 |
| photo_metadata_cache 的 width/height/file_size/file_mtime | 与 photos.width/height、asset_files 冗余；但 `FilterEngine.metadataFields`(FilterEngine:60-64) 允许按这些列过滤/排序 | **保留**（读模型），V1 只做列级去重需先改过滤 SQL |

**C. 镜像表说明（photo_metadata_cache）**
- 它是 `photos`（path/filename/宽高）+ `asset_file_metadata`（EXIF）+ `sidecar_metadata_state`（rating/label/keywords）的**反规范化读模型**，写入在 `MetadataCacheRepo.swift:134-141`（upsert），读取在 `FilterEngine`（`pmc.*`）与 `MetadataSyncCoordinator`。
- 与它完全同构的 `asset_file_metadata` 是**上一代镜像**（0 引用），确认删除；photo_metadata_cache 保留但应作为"唯一"镜像，V1 不再复制一份 asset_file_metadata。

**D. sessions 历史列**
- 导入时代：`import_source`、`source_path`、`truncated_import`（`Schema:12-14`；UI 仅用后两者）。
- outbox 时代：`writeback_status`、`failed_writeback_count`（`:11/18`）。
- C1 同步：`reload_acked_at`（`:15`，`MetadataSyncCoordinator.swift:944` 仍在使用）。
- 派生计数：`photo_count`/`index_seq`（UI 用 `photo_count` 显示"已索引 ≥N 张"，`SessionControlView.swift:466-471`；`index_seq` 是分析过期游标，保留）。

### 3.4 索引审计（62 个）

- **确认死索引（无查询支撑且非 FK 级联所需）**
  1. `idx_metadata_outbox_session_status`（Schema:637）— 前导列 `owner_session_id` 无读点；
  2. `idx_metadata_outbox_owner_module`（Schema:638）— 同上；
  3. `idx_asset_backfill_status`（Schema:591）— 查询只按主键 `session_id`（`AssetRepo.swift:129/188`），`status` 无谓词；
  4. `idx_similarity_cluster_state_component`（Schema:614）— 读路径为 `WHERE session_id = ? ORDER BY rowid`（`SimilarityClusterStateRepo.swift:109-110`），`component_index` 无谓词。
- **看似死但其实必须保留（FK 级联索引）**：`idx_writeback_items_photo`（Schema:616）、`idx_duplicate_members_photo`（631）——虽然查询不按 photo_id，但 `ON DELETE CASCADE` 子表需要前导索引（`PRAGMA foreign_keys = ON`，DB.swift:82），删了会让删照片变全表扫。**索引审计必须区分"查询索引"与"FK 级联索引"**。
- **需 EXPLAIN QUERY PLAN 验证（Cut 2）**：`idx_photos_created_at`（573，仅 `sortBy=created_at` 排序用）、`idx_metadata_cache_camera_make`（628，FilterEngine suggest LIKE）、`idx_writeback_items_session`（615，替换表后消失）、`idx_similarity_members_result_group`（613）、`idx_analysis_jobs_scope`（595，仅 `scope_type+scope_id`）、`idx_asset_backfill_status` 已列死。

### 3.5 SchemaV1 建议保留/删除清单

- **删除 4 表**：`asset_file_metadata`、`schema_version`、`smart_albums*`、`workflow_templates*`（* = 若产品确认未接线；确认前不删）。
- **替换 3 表 → 4 表**：`metadata_outbox`、`metadata_outbox_sessions`、`writeback_items` → `deliveries`、`delivery_sessions`、`delivery_items`、`delivery_intents`（§4.3 DDL）。
- **保留 37 表**（其中 `photo_metadata_cache` 作为唯一元数据镜像读模型）。
- **列**：删除 §3.3-A 的 8 组共 **13 列**（不含整表删除/替换）；`sessions` 的 3 列在 delivery 落地后删（共 16 列）；`face_observations` 3 列先保留、Cut 2 合并分析状态后再评估。
- **索引**：V1 按"查询清单 + FK 清单"重建，不照抄 62 个；删除 §3.4 的 4 个死索引，保留 FK 级联索引；其余用 EXPLAIN 校准。
- **CHECK 约束**：`sessions.status`、`photos.status`、`analysis_jobs.status`、`deliveries.status/items.status`、`duplicate_groups.resolution`、`face_clusters.status`、`culling_decisions.decision/color_label`（现只有后两者有 CHECK）。

## 4. 未使用 public 符号审计（CL-13）

### 4.1 容量
- public 声明 2,298；其中 **256 个 type/func 在"自身文件外 core Sources + app Sources"零引用**（含 99 个 `*Params` DTO）；256 个里 **85 个连测试都不引用**，211 个测试引用 ≤2 次。
- 根因：Router 用 `requiredString(params, ...)` 手工解析（`SessionCommandRouter.swift:1541-1553`），`Protocol/*.swift` 里的 99 个 `*Params` 结构体**从未被构造**——Cut 1 删除 Router 时应一并删除这些 DTO，而不是改造成 API 输入（API 输入另建）。

### 4.2 候选清单（≥30，全部标【已确认】零外部引用；"测试"列为引用次数）

| 符号 | 类型 | 位置 | 测试 | 判定 |
| --- | --- | --- | --- | --- |
| FaceClusteringImpact | struct | Face/ClusteringImpact.swift:159 | 2 | 删或接线（CL-13） |
| FaceClusteringParameters | struct | Face/ClusteringImpact.swift:128 | 45 | 同上（仅测试用） |
| FaceClusteringImpactEstimator | enum | Face/ClusteringImpact.swift:248 | 21 | 同上（仅测试用） |
| FaceImpactObservation | struct | Face/ClusteringImpact.swift:225 | 5 | 同上 |
| FaceClusteringImpactError | enum | Face/ClusteringImpact.swift:241 | 4 | 同上 |
| FaceEmbeddingShapeValidator | enum | Face/EmbeddingModel.swift:220 | 12 | 仅测试用；降 internal 或删 |
| FaceEmbeddingFingerprint | enum | Face/EmbeddingModel.swift:281 | 10 | 同上 |
| FaceEmbeddingModelShape | struct | Face/EmbeddingModel.swift:168 | 7 | 同上 |
| FaceProvider | enum | Face/Provider.swift:21 | 8 | 死枚举；删 |
| matchAgainstLibrary | func | Face/Matcher.swift:196 | 29 | 仅测试；合并到批量 match |
| reuseSimilarityHashes | static func | Services/SimilarityService.swift:446 | 7 | 仅测试；删 |
| validateNavigationParameters | func | Services/NavigationService.swift:30 | 10 | 仅测试；删 |
| metricFromPixels | func | Services/QualityService.swift:65 | 4 | 仅测试；降 internal |
| rawVariantSQL | static func | Repositories/PhotoRepo.swift:170 | 4 | 仅测试；降 internal |
| statFingerprint | static func | Face/EmbeddingModel.swift:332 | 5 | 仅测试；降 internal |
| rollScore / sizeScore | static func | Face/FaceQuality.swift:34/29 | 6 | 仅测试；降 internal |
| intersectionOverUnion | static func | Face/FaceQuality.swift:56 | 4 | 仅测试；降 internal |
| similarityTransform | static func | Face/Alignment.swift:200 | 4 | 仅测试；降 internal |
| coreML | static func | Face/EmbeddingModel.swift:56 | 3 | 仅测试；降 internal |
| excludeExactDuplicateHashes | func | Services/DuplicateService.swift:80 | 3 | 仅测试；删 |
| getClusterThumbnailPath | func | Repositories/FaceRepo.swift:801 | 3 | 仅测试；删 |
| canTransition | func | Repositories/MetadataOutboxRepo.swift:42 | 13 | 随 outbox 表删除 |
| ExportNaming | struct | Protocol/Export.swift:110 | 26 | 命令面 DTO；删 |
| FaceCluster / FaceObservation / BindingData / FaceModelsStatusData | struct | Protocol/Face.swift:235/176/220/161 | 5/4/2/3 | 命令面 DTO；删 |
| ResponseOk / ResponseErr / GroupData / ImageRef / EngineStatusData | struct | Protocol/Core.swift:223/259/549/550/75 | 4/5/0/0/0 | 命令面 DTO / 旧 IPC；删 |
| DimensionsRequest / DimensionsResult / DecodeRequest / DecodeResultPayload | struct | IPC/ImageCommands.swift:11/22/61/72 | 0 | Helper 旧协议；删或降级 |
| SettingsRow | struct | Repositories/SettingsRepo.swift:6 | 6 | 仅测试；降 internal |
| CullingPhotoRow | struct | Services/Culling/CullingService+Types.swift:95 | 0 | Service 内行类型误 public（own=45）；降 internal |
| CullingUpdateContext | struct | Services/Culling/CullingService+Types.swift:181 | 0 | **改判**：它经门面 `getUpdateContext` 暴露给 GatherHost（LiveCullingAPI:381），成员类型必须 public；可行改法是**把它变成不透明句柄**（成员全 internal），而不是逐个降级类型 |
| CullingHistorySink | class | Services/Culling/CullingService+Types.swift:171 | 0 | Service 内行类型误 public；降 internal（受上一条约束） |
| DBStatement | class | Database/DB.swift:241 | 0 | 无外部构造；降 internal |
| FaceIdentityFeedback | struct | Repositories/FaceFeedbackRepo.swift:4 | 0 | 无消费；删/降级 |
| VectorIndexError / HnswHits / LshHits | enum/struct | Face/VectorIndex.swift:794/90/561 | 9/0/0 | HnswHits 随 HNSW 删；VectorIndexError 保留 |
| CullingUpdateParams 等 99 个 `*Params` | struct | Protocol/*.swift（Culling.swift:288 等） | 2-4 | **Router 手工解析，DTO 从未构造**；Cut 1 删 |

> 计数口径："自身文件外 core Sources + app Sources"；测试引用数不代表生产可用性。

### 4.3 特别检查

- **FaceEncoder.embeddingDim**【已确认】：`Face/Encoder.swift:95/109/128/142` 四处形参，函数体（`:144-233`）从未读取；默认 512 只是签名装饰。V1 删除形参，维度由 `FaceEncodeResult.embedding.count` + `embedder.spec` 决定。
- **ClusteringImpact**【已确认】：442 行；`FaceClusteringImpact`/`Estimator`/`Parameters` 的引用 100% 在文件自身 + `ClusteringImpactTests`；**无任何 Service/UI 入口**（FaceKeywording 的"重聚类"按钮不走预估）。要么接 UI，要么删；不允许"以后可能用"。
- **CosineHnswIndex / HnswConfig**【已确认】：`VectorIndex.swift:56/90/104`；生产引用 0（仅 `GatherCoreBenchmarks/main.swift:210/323` + `VectorIndexReconciliationTests`）；生产 ANN 路径是 `CosineLshIndex`（`Clusterer.swift:233`、`Matcher.swift:126`）。按计划 §6 删除，保留 `VectorNeighborIndex` 协议。
- **ImageCache 残留**【已确认】：`Database/ImageCache.swift:1-102` 现仅含 `SHA256` 结构（纯 Swift SHA-256）；`:5-6` 注释说明原缓存已删；3 处 "ImageCache" 均为注释。处置=重命名文件（`SHA256.swift`），不是删代码。
- **CommandRouter 相关**【已确认】：`CommandRouter.swift:34` protocol、`:7` WebResponse、`NativeCommandClient.swift:27` final class；39 处引用 / 16 个文件（含 Package.swift 注释与 3 个测试文件；UI 调用点 12 个）。全部随 CL-01 删除。

## 5. 重复实现清单（CL-04/05/07/12/17 + 附加）

| # | 类别 | 位置（文件:行） | 份数 | 合并目标 |
| --- | --- | --- | --- | --- |
| 1 | stale 守卫 | GalleryViewModel.swift:241/725-754；LibraryViewModel.swift:334/665-691；SimilarityViewModel.swift:319/472-482；CullingViewModel.swift:211（原记 CullingView.swift:133/591-619，已失效） | 4 | `RequestGate`（2026-10-22 删除；CL-04 deferred，未统一） |
| 2 | 度门控 BFS | ClusterEngine.swift:329/512/587；IncrementalClusterer.swift:346/432（+ SimilarityService.swift:763 回退） | 5+1 | `ClusterGraph` 单一 BFS + `ClusterPipeline` |
| 3 | 双聚类 | ClusterEngine.swift（753 行）+ IncrementalClusterer.swift（766 行） | 2 | 同上；保留 parity 测试 |
| 4 | 缩略图 loader | PhotoThumbnailView.swift:222-260 与 FaceCropThumbnailView.swift:415-449；@State :164-168 vs :289-293；.task :211 vs :342 | 2 | `ThumbnailLoader` + 统一 cache key |
| 5 | 测试 helper | LockedBox ×3（SimilarityViewModelTests:55 / LibraryViewModelTests:20 / GalleryViewModelTests:22）；AsyncGate ×4（SimilarityViewModelTests:16 / FaceKeywordingServiceTests:27 / SimilarityServiceTests:45 / DuplicateServiceTests:47）；ResponseBox（CommandSurfaceRuntimeTests:31）；JobEventSink（GlobalInfraTests:124） | 9 | 每包 1 份 `Tests/Support`（跨包不能共享） |
| 6 | errorMessage 出口 | 7 个 VM：CullingViewModel.swift:66（原记 CullingView:102 已越界）、SettingsView:105、ExportView:31、DuplicatesView:118、SessionControlView:26、FaceKeywordingView:86、SimilarityViewModel:332 | 7 | `GatherError` + `CommandError` 单一出口（`ViewState` 已删） |
| 7 | rawExtensions | AssetRepo.swift:1190（定义）、PhotoRepo.swift:163（排序投影）、PhotoAssets.swift:12（再导出） | 3 | `PhotoFileTypes`（Protocol） |
| 8 | 轮询间隔 | SessionControlView.swift:236/239、SimilarityViewModel.swift:398、GalleryViewModel.swift:224（注释引用） | 3+ | `PollingPolicy` |
| 9 | SQL 直写 Services | Services 下 15 个文件共 128 处 `prepare(`（DuplicateService 25、IndexerService 21、CullingService 15…） | 128 | Cut 2 收进 Repository；`check-db-boundary.sh` = 0 |

## 6. 清理 baseline 数字（Cut 0 冻结）

| 指标 | 数值 | 口径 |
| --- | --- | --- |
| Swift 文件 | 257 | core 93+88，app 46+29（排除 .build/swbuild.tmp） |
| 总 LOC | 102,938 | 同上；= 93/37,604 + 88/28,441 + 46/29,083 + 29/7,733 + Package.swift 77 |
| public 声明 / 行 | 2,298 / 3,178 | 声明器解析 / `^\s*public` 行 |
| 表 / 列 / 索引 / FK | 44 / 391 / 62 / 63 | Schema.swift DDL |
| 命令（sync/async） | 118（82/36） | Router `case "..."` |
| `@unchecked Sendable` | 40 行（非注释，Sources + app 功能页） | `docs/baselines/cleanup-baseline.json`；D-006 修正 scope 后重新生成 |
| `try?` | 348 行（非注释，Sources + app 功能页） | 同上；D-006 修正 scope 后重新生成 |
| Services `prepare(` | 128 | ratchet；core 全源 516 |
| `@Test` | 994 core / 301 app | grep `@Test` |
| skip / withKnownIssue | 0 / 0 | ratchet 口径（`.skipped` 字段 18 行不计） |
| TODO/FIXME | 0（非注释） | ratchet；含注释 21 |
| l10n 直调 `.l(` | 1,439 | 计划 1,497，漂移 -58 |
| `.id(languageVersion)` | 1 | RootView.swift:423 |
| Review 文档 | 已在 2026-11-18 文档清理中移除 | — |
| lproj 键 | en 1,406 / zh-Hans 10 | zh 为最小表；49 键疑似未用 |
| 死表 / 死列 / 死索引 | 4（含 2 候选）/ 13 / 4 | 本文 §3 |
| 零外部引用 public type/func | 256（85 个连测试也不用） | 本文 §4 |
| 构建垃圾 | 已删除 | 3 个空 swbuild.tmp 与根 .DS_Store 已物理删除（C 任务） |

> 与 `docs/baselines/cleanup-baseline.json` 的差异：JSON 的 `try_optional=348`、`unchecked_sendable=40`、`services_prepare=128`、`todo_fixme=0`、`with_known_issue=0` 为 ratchet 官方基线，本表同口径复现一致；其余为本表补充的结构性基线。

## 7. 状态列与 owner 规则

### 7.1 状态定义
- `pending`：已盘点、未开工（必须填目标 Cut）。
- `in-progress`：当前 Cut 内正在删除/替换；**只能存在 ≤1 个 Cut**，跨 Cut 未完成必须在 Cut 退出评审时改 `blocked` 并写原因。
- `done`：替代实现 + 对等测试 + 旧代码删除**同一 PR** 完成；附验收命令输出。
- `blocked`：必须写 `阻塞原因 / 决策人 / 期望解除 Cut`；连续 2 个 Cut 未解除 → 升级架构评审，二选一（删或正式接线）。
- `deferred`：决定本轮不做（删除/降级/推迟），必须写理由与解除条件；不计入 done，也不阻塞 Cut 退出。

### 7.2 owner 规则
- 每条 CL 一个 owner（= 该 Cut 的模块负责人），不共享 owner；reviewer 由另一模块负责人担任。
- Cut 1 owner：CL-01/11；Cut 2：CL-02/03/14；Cut 4：CL-04/07/08/09/10/17；Cut 5：CL-05/06/13/20；Cut 6：CL-12/16/18/19；CL-15 归 Cut 0。
- `done` 判定必须附：删除行数、删除文件数、删除 public 符号数、删除表/列/索引数（§8.1 #4）。
- 每次改状态必须同 PR 更新本文件；CI 用 `check-death-list.sh` 校验：不允许 CL-01..CL-20 长期 `in-progress`。
- ratchet：`docs/baselines/cleanup-baseline.json` 只降不升；任何指标回升即 PR 拒绝。

## 8. 已确认 / 疑似 / 待决（供 Cut 0 评审）

- 【已确认】44 表与 snapshot 一致；118 命令；128 处 Services prepare；4 套 stale 守卫；5 份 BFS；3 表 outbox/writeback；3258/1628 行规模；`asset_file_metadata` 0 引用；`ImageCache.swift` 只剩 SHA256；`embeddingDim` 未读；`#if DEBUG` = 0。
- 【疑似】`smart_albums`/`workflow_templates` 未接线（仅 Router 命令可达，UI 0 调用）；`photo_metadata_cache` 列冗余；49 个 lproj 键未用；`sessions.import_source` 可删；`idx_asset_backfill_status` 等 4 索引无用（需 EXPLAIN 复核）。
- 【需验证】WAL/事务预算相关行为；10k 聚类基准；`FilterEngine` 排序对 `p.created_at` 索引的真实依赖；删除 `sessions.writeback_status` 对 C1 同步页面文案的影响。
- **计划漂移**：l10n 1,497→1,439；Router 依赖 24→20；ADR 34/43→实际 35/44；v34 fixture 不存在；CommandID 不存在；`#if DEBUG` 路由不存在；errorMessage VM 6→7；BFS 4→5。
- **未做**：CL-15 的物理删除（本任务只写文档，未获删除授权）；CL-01..CL-20 的删除动作均未执行。

## 9. 复现命令

```bash
cd ~/Gather
# 规模
find desktop/native -path '*/.build' -prune -o -name '*.swift' -print | wc -l
# 表/列/索引/外键
grep -c 'CREATE TABLE IF NOT EXISTS' desktop/native/gather-core/Sources/GatherCore/Database/Schema.swift
grep -c 'REFERENCES' desktop/native/gather-core/Sources/GatherCore/Database/Schema.swift
# 命令面
grep -c 'case "' desktop/native/gather-app/Sources/GatherApp/Host/SessionCommandRouter.swift
# 死表（应为 0）
grep -rn 'asset_file_metadata' --include=*.swift desktop/native | grep -v 'Schema.swift\|Migrations.swift'
# 未使用 public（示例）
grep -rn '\bCullingUpdateParams\b' --include=*.swift desktop/native
# 重复 helper
grep -rn 'class LockedBox\|class AsyncGate' --include=*.swift desktop/native/*/Tests
# ratchet
./scripts/check-cleanup-ratchet.sh
```

## 10. 最终收尾复核（2026-10-22，docs / scripts / 构建产物）

- **脚本**：`check-duplicate-symbols.sh` 删除 RequestGate 规则与“Cut 4 落地”文案（112→100 行，输出 4→3 项）；`check-docs.sh` 新增当前文档 md 链接存在性检查（165→211 行）。
- **stale 符号**：`cut6-cleanup-audit` 的“RequestGate 1 份”更正为 0；CL-04 残余改“脚本已修 / LoadPhase 注释经复核已无 ViewState”；`JobScopeCheckpoint` 生产引用为 0（旧“被 LiveSessionAPI/Dashboard 引用”结论有误），已于 2026-10-22 收尾清理删除，测试断言改用 `JobCreateParams.metadataScanRequestedPathsKey`。
- **死链**：非 archive 当前文档 **0 缺失**（`face-clustering-benchmark.md` 13 条旧 `GatherCore` 源码链接改到 `GatherAnalysis`/`GatherDomain`）；归档 33 条旧源码链接按快照保留并在 archive 索引注明。
- **构建产物**：删除 `release/Gather.app`（22 MB）与 4 个非活动 `.build` scratch（≈2.19 GiB）；保留并行构建正在写入的 `.build/scratch` 与两包增量缓存 `.build`。
- **A/B 档收尾清理（2026-10-22）**：26 文件头 + 4 交付端口注释；删 `JobScopeCheckpoint`（1 文件/22 行，测试改 `JobCreateParams.metadataScanRequestedPathsKey`）、`IndexerService.sha256File`、`GatherProgressBar` 4 参数、`GatherLocalization.appLocale`、2 私有常量、`VectorIndex.Candidate`、`FaceSimMutationPort`、2 个未调用 helper、`makeGatherTestDB`（22 处→`makeTestDB`）；57 文件 +84/−208。core **1,100/165**、app **617/68**、9 门禁、schema verify（43 表/373 列/69 索引/62 FK/user_version=2）绿。
- **实测**：en **1,322** / zh 9；测试文件 **166**；535 Swift 文件 / 138,829 行（17:00 采样；并行工作区仍在变）；ratchet **53/235/127/0/0**（baseline try? 240）；docs/test-catalog/ratchet 三门禁全 OK。详见 git 历史（原 final-cleanup-docs.md）。

---

## 11. 合并 `test` 分支后的复审残余（2026-10-24）

本节点名**未修**的剩余缺口（已修的见 §10 与各文档当前口径）：

- **bitset 上限边界无实测（【已确认】）**：`ClusterGraphTests` 的 32,769 条 streaming 对账改为
  n=33 + 注入 `maxBitsetEntries: 32`（只测分支选择）；`--smoke` 只有 2 千档。默认上限
  （32,768）附近的真实内存/度数对账没有自动信号。建议在 nightly 增加 33k 稀疏档或 bench 断言。
- **`languageChanged` 仍有生产订阅方（【已确认】）**：菜单单轨后标准菜单项语言跟随系统语言，
  但 `LanguageStore`（跟随外部写入）与 `DashboardView`（日期格式化）仍订阅该广播，
  不能当作「只剩测试」删除。
- **`check-test-catalog.sh` 只校验 skip 元数据“存在”，不校验到期日（【已确认】）**：
  `skip-expires` 过期不会变红（当前 2026-12-31 / 2027-06-30 均未过期）。
- **`WorkspaceVisibilityTests` 依赖进程级 `NSApplication`（【疑似】）**：CI 的 parallel smoke
  （不带 `--no-parallel`）可能与该套件争用 AppKit 状态；串行套件稳定，并行口径未验证。
- **菜单禁用态/窗口重开无 GUI 验收（外部证据缺口）**：`AppCommandAvailability` 与
  `applicationShouldHandleReopen` 只有单测与代码路径证据，鼠标级点击与 Dock 重开未做。
- **`FileHasher` 打开失败统一映射 `fileReadNoSuchFile`、mid-read/partial-read 未覆盖（【疑似】，既有）**。
- **x86_64 仅编译不运行**（`GATHER_ARCHS=universal` 只验证 lipo 切片）。

---

## 12. 死代码 / 一次性调试残留清理（2026-10-31）

**口径**：某声明在全仓 Swift（Sources + Tests）中除声明行外零引用；或生产零引用且已有活替代实现（ADR-028 三条判据）。**保留** AppKit 委托 / NSView 重写等动态分发方法（applicationShouldTerminate、applicationSupportsSecureRestorableState、hitTest、Layout.placeSubviews 等），启发式扫描出的“零引用”不适用于它们。

**第一轮删除（源码 22 文件，+0 −734 行；含 3 个整文件删除）**

- 旧实现整文件：GatherAnalysis/Image/Dimensions.swift（186 行，fast-dimensions 纯 Swift 移植；生产自 ImageIO 化后已由 ImageIODimensionsProvider 承接）+ 对账测试（57 行/1 例/3 断言）+ dimensions-fixtures.json（209 行）。
- 无引用 public DTO / helper：ClientSelectionPick、ClientSelectionFile（v1 兼容类型，解析器已用 ParsedClientSelection）；ClientSelectionImportReport.feedbackCount/summaryText；ParsedClientSelection.hasFeedback；DescriptiveContact.setMember；JSONValue.isObject；CullingService.FaceRow；ExportService.FileInstallToken.photoBackup。
- 无引用仓储/服务方法：KeywordRepo.allSynonyms/keywordPaths/assetCounts；ProofFeedbackRepo.batchCount/latestComment；ProofFeedbackService.importedBatches；MetadataService.mergeKeywordSources；ModelReviewService.probeStat。
- 重复常量：TriageWritebackPlanner.namespaceURI/namespaceProperty（与 XMPNamespaces.gatherTriage 同值，生产走后者）；TriageWritebackDecision.writesRating。
- UI 死代码：C1RoundTripCoordinator.defaultDebounceMilliseconds；TriagePipelineProgress + triagePipelineProgress/triageConfidenceTier；C1SelectionOutcome.mayTriggerImport；CurationServices.hasCuration/hasCrossWorkspaceDuplicates；StackFoldIndex.isRepresentative；7 个无人引用的 DesignSystem token（statCompact/monoBody/cardPadding/rowGap/sectionGap/maxFormWidth/tabStrip）；PreviewMaintenanceAPI。
- 门禁/台账：check-duplicate-symbols.sh 去掉“batchAsync 旧实现，允许保留到对应 Cut”的误导文案（它已是唯一共享实现）；check-test-catalog.sh 基线按“删用例必须显式下调”下调 2483→2482、断言 11459→11456；docs/protocol-surface-baseline.json 收紧 2437→2434 声明（Protocol 行 11,998→11,968）。

**第二轮：5 个 subagent 深扫后追加（源码 +14 −60 行，另删 2 个死资源）**

- 一次性调试输出：删除 DeepReviewAcceptanceTests（3 行）、ReviewAcceptanceTests（2 行）、DeepModelAcceptanceTests（2 行）中的无条件 print，并删除随之失效的局部变量/错误插值。
- 仅测试引用 / 只写字段：CullingViewModel.setTriageAutoGenerate（测试改为直设 internal 属性）；RootShellToolbar.contentMinWidthBudget（重复 GatherChromeMetrics.contentMinWidth，测试改用 canonical 值）；OutputPresentationRow.triageConfidence（有写无读，SELECT 列同步收窄）；OutputShareOptions.encryptBundle（加密 DMG 未实现，plan 已注明）。
- 重复 helper：NavigationService 本地 dirname（改用 TSPath.dirname）。
- 发布面收口：CullingViewModel 两个 *ForTesting、GatherEventCenter.resetRevisionsForTesting、ThumbnailDiskCache.directoryOverride 加 #if DEBUG，发布包不再编译。
- 死资源：desktop/resources/entitlements.mac.plist（Electron 期 sandbox/JIT 配置，与当前 Gather.entitlements 冲突且 0 引用）、desktop/resources/models/.gitkeep（运行时模型目录在 Application Support/models）。
- 仓库卫生：scripts/convert-face-model.py 输出路径 GatherCore→GatherAnalysis；DEVELOPMENT 三处失效源码路径；docs/README、ROADMAP 测试数；CI 44→55 表注释；ledger V8 3→4 变体；.gitignore 删除根 tests/fixtures/local 死规则并补 Xcode 产物；evidence/backlog 中 /Users/<user> 绝对路径脱敏为 ~/Gather；p1-next 计划加“历史计划”横幅。

**保留（经 subagent 复核）**

- DebugLaunchOptions（58 行）/ 预览脚手架（12 文件/2,210 行）：DEBUG-only，仍服务 V6 截图验收与 14 个 #Preview；删除会跌破 preview 门禁。#13 起拆成两处：`GatherUI/PreviewSupport`（5 文件/793 行，依赖视图与 VM）+ `GatherPreviewData`（7 文件/1,417 行，只依赖 GatherProtocol）——行数没降，但 1,417 行不再属于生产 UI 模块。
- 测试接缝：DeliveryStateMachine.isConfirmReady/shouldReopenForInput、ProofFeedbackRow.isApplied、StackFoldIndex.expandedPhotoIds、KeywordPath.ancestors/topSegment、C1RoundTripCoordinator.flushPendingReloads、DeliveryRepo.mark*ForTesting、Database.isInMemory/rawHandle；保留为行为规格或 @testable 隔离，删除收益为负。
- Curation 的 fromLightroom/focusedFraction/synchronizedZoom：裁剪/AF/对照几何的唯一实现，虽当前仅测试调用，先保留待接线评估（不是一次性调试代码）。
- 工具：scripts/find-unused-symbols.swift（本轮仍在用）、`scripts/test.sh --clean-temp`（手工残留清理；原 scripts/clean-test-temp.sh 已并入并删除）、scripts/validation/CullingPaging100kPerfTests.swift（V5 100k 证据，保留待 V5 收口）。

**实测（2026-10-31，worktree clean）**

- swift build core / app PASS；check-warnings core / app PASS；gather-schema verify：55 表 / 451 列 / 86 索引 / 81 外键 / user_version=1 / FK 违规 0。
- 测试：core 1,598/235 + 25/4；app 859/99；合计 **2,482**（较清理前 -1 例，即删除的 ImageDimensions 对账用例）。
- 12 道门禁全 exit 0：no-legacy / cleanup-ratchet / layering / protocol-surface / duplicate-symbols / test-catalog / select-star / preview-surface / coded-errors / backlog-evidence / design-system / warnings。
- ratchet：unchecked_sendable 60 / try_optional 255 / services_prepare 0 / todo_fixme 0 / with_known_issue 0（未回升）；Protocol public 声明 2,433 = 收紧后的 baseline 2,433；find-unused-symbols --all 剩余候选仅 2 个 AppKit 委托方法（保留）。
- 本地化键数不变（en 2,018 键 / zh 9 占位键）；本轮未新增 TODO/FIXME；新增 #if DEBUG 仅 4 处测试接缝守卫（发布包不编译）。
- 全 diff：51 文件 +105 −837（desktop 36 文件 +14 −794）。

- **2026-11-23 计划执行（P0/P1 落地 + 基线重钉）**：按 `.tmp/arch-plan-2026-11-23/` 执行 7 项代码改动与 3 项门禁修复；
  analyze 管线并行化（`FaceKwService+Analyze.swift`：解码出串行主循环、DB 批事务）；
  聚类 LSH 门槛拆分（`VectorIndex.swift` 新增 `clusterLSHMinPoints=4_000` / `flatBufferMinPoints=0`，旧 `lshMinPoints` 留弃用别名）；
  `photo_semantics` 模型版本失效 + 分批清理（`PhotoSemanticsRepo.swift`、`ModelReviewService.swift`）与 `SemanticIndex` 去 20k 静默截断；
  只读池支持 `WITH`/`VALUES`（`DB.swift`：词法剥离注释/字符串，`query_only=ON` 兜底）；
  dHash 快路径（`ClusterGraph+HashTable.swift` 的 `HashGraphTable.distance`）：先落地 unsafe 版（`withUnsafeBufferPointer` + 冷路径 `@inline(never)` 外提），评审后改为 hoist + 边界检查版（宽度判定外提到调用方循环外，保留数组下标的边界检查）；
  删除模型下载器闭环（删 `ModelInstaller`/`SettingsViewModel+Download`/`SettingsConfirmations`/`DeepModelAcceptanceTests` 共 304 行 = 生产 268 + 测试 36，另 7 处依赖接线，删 `model_download_url` 键与 4 个用例）。
  **逐文件增删行数不再抄录**（2026-11-24 二轮评审 P2）：此类数字随基线与并行修改漂移，唯一口径是 `git diff HEAD --numstat`。
  2026-11-24 核对快照：全 diff 47 文件 +2,302 −823（其中 desktop/native 35 文件 +1,598 −693）——含尚未提交的评审修复，
  并发修改会改变这两个数，**本行不承诺与当前工作树一致**；逐文件数值一律以 `git diff HEAD --numstat` 为准。
  门禁修复：`check-design-system.py` 加扫描下限 200 与「基线>0 当前=0」硬失败 + `--self-test`；`check-structural-gates.py` 修 public 面正则（含属性前缀/缩进嵌套/单行协议体）；`check-repo-hygiene.sh` 新增 [h] SwiftPM 包集合断言。
  **基线重钉（allow-growth，均为口径修正或真实净增）**：
  `structure-baseline` module-size → gather-core Sources 102,548 / app Sources 74,809；GatherAnalysis 5,757、GatherApplication 37,864、GatherPersistence 26,381、GatherProtocol 17,574；
  `structure-baseline` public-surface-app → GatherUI 174 类型/1,495 声明、GatherHost 54/482；两半口径不同：**类型数 154→174 是口径修正**（旧 `^public` 正则漏计缩进/嵌套声明，非真实增长），**声明行 1,499→1,495 是真实下降**（−4）；
  `surface-baseline` protocol-surface → persistence 2,030 声明（+2 来自 `indexedPhotoIds(modelVersion:)`/`clearStaleRows`）；
  `test-catalog` → 3,205 @Test / 419 @Suite / 14,802 断言 / 17 skip（删 4 用例 1 套件，显式收紧）。
  验证上限：Linux 侧 `swiftc -parse` 全过 + 23 道只读门禁 + hygiene 8 节全绿；**未编译、未跑测试**（无 macOS SDK），需 macOS 首跑确认。

- **2026-11-24 两轮评审修复（5+5 名评审、4+4 名修理工）**：对 2026-11-23 的改动做正确性/完整性/最优性全量评审，两轮共修 20 个 P1。
  第一轮（14 个 P1）：批事务失败连坐改逐张降级重试、解码并发与推理键解耦、取消语义收敛、聚类签名追加 `:lsh<minPoints>`、dHash 去掉未检查越界访问（改 `distance8` + 调用点 hoist，**不声称提速**）、
  `VectorIndexReconciliationTests` 改断言生产真值、删协议默认实现（防 fake 静默忽略 `model_version`）、`COALESCE` 防 NULL、`readPoolSize=0` 短路、`--update` 归零守卫（`--allow-zero`）、public extension 隐式成员计入。
  第二轮（6 个 P1，含 2 处回退）：**4k 聚类门槛回退 20_000**（SimHash 推算 eps=0.65 下召回仅 ≈0.60，仓库无实测，不能拿质量换速度）、**删除取消前冲刷**（默认 provider abort 后先抛，冲刷为 no-op；注入 provider 时反而违背「取消不落库」）、
  查询侧 `vector(photoId:)` 校验版本（旧图不再跨向量空间）、设置文案改为「每批照片数」、`check-design-system --self-test` 接入 CI、并发解码新增 internal `@Sendable` seam + 3 个用例（原测试注入 decodeProvider 从未走并发分支）。
  新增测试 8 个文件/36 个用例左右（FaceAnalyzeDecode / PhotoSemanticsRepo / ReadPool 词法表 / SemanticIndex 版本 / bench flags 自测）。
  **基线最终态**：module-size → core Sources 102,837、GatherAnalysis 5,816、GatherApplication 37,965、GatherCoreBenchmarks 1,016；
  public-surface-app → GatherUI 1,512 声明（含 public extension 隐式 33，口径修正）；protocol-surface → persistence 2,030；test-catalog → 3,219 @Test / 421 @Suite / 14,870 断言 / 17 skip。
  验证上限：Linux 侧 `swiftc -parse` + 23 道门禁 + Protocol/Persistence/Delivery 类型检查 + 各路桩探针（语义 12/12、bench 6/6、dHash 400 万对 0 mismatch）；**未编译、未跑 swift test**，36 个新用例待 macOS 首跑。
- **2026-11-24 streaming 聚类快路径（performance，allow-growth 记账）**：`ClusterGraphPipeline`
  的 streaming 分支（n > 32,768）原本三趟 O(n²)——度数预扫 + 分量 BFS + 分组 BFS，50k dHash
  实测 1497 / 1781 / 1954 ms（合计 5.24 s）。改为「一趟并查集同时出度数 + 连通分量」+
  「分组阶段的邻接只在节点所属分量内枚举」（任一条边两端必同分量 ⇒ 枚举集合与升序都不变）。
  实测 50k 五次采样 0.65–0.77 s（中位 0.73 s）→ **5.24 s → 0.73 s（7.2x）**；20k 位集路径不变（115→109 ms）；
  `gather-core-benchmarks` check=PASS、groups=50/ungrouped=0 与改前逐位一致。
  同批治理多档位：`runTiers` 的 streaming 分支原为「度数一趟 + 每档一趟全表 BFS」，改成分量
  随档位各自计算（分量与阈值有关、不能跨档共享），50k 五档实测 **11.82 s → 6.21 s（1.90x）**
  （`--multi-bench` 新增 50,000 档覆盖 streaming；`identical=true` 自校验与逐档单跑逐位一致）。
  另修多档位位集倒挂（原 20k 五档 shared 比逐档单跑慢 1.3 倍，speedup=0.72）：并集建图内层每对
  都过 5 档比较且 `degreesByTier[tier][a] += 1` 是二维数组写（两层 COW + 边界检查），在 200M 次
  迭代里放大成 464 ms。改为「先与最高档比一次早退」+ 度数扁平表累积 → build 464 ms → **121 ms**，
  整体 603 ms → **289 ms**，speedup **0.72x → 1.82x**（`identical=true` 与逐档单跑逐位一致）。
  新增约 175 行 Sources（并查集 + 等价性论证注释）→ module-size 显式 `--allow-growth` 重钉：
  GatherAnalysis 5,816→5,988、core Sources 102,837→103,011、GatherCoreBenchmarks 1,016→1,018；
  同批新增 `StreamingClusteringEquivalenceTests`（6 用例：度数+分量 / 分量限定图 / pipeline
  result+state / 多档位 / 多档并集度数 / 退化阈值），core 测试 1,966→1,972 全绿。
  新 API 保持 internal，public 面零增长。
---

## 13. 测试耗时优化延后项（2026-12-08）

> 背景：本轮已落地 SHA-256 大输入 CryptoKit、C1 reload settle 注入、PBKDF2 1k、失败分类前缀修复、
> 本地 core∥app 并行与临时目录 RAM 化（core 串行 18.7 s→12.2 s、并行 5.1 s→1.2 s，all 墙钟 14.3→11.5 s）。
> 以下为评审确认、但需要生产时钟/事件接缝或跨 target 重构，本轮未做；收益为实测/静态估算。
>
> 本轮 ratchet 重钉（2026-12-08，--write-baseline --allow-growth）：
> module-size：core Sources 103,011→103,077、GatherPersistence 26,384→26,402、GatherProtocol 17,574→17,609、
> GatherMetadataIO 4,364→4,366、GatherApplication 37,965→37,975、GatherHost 13,789→13,796、GatherDelivery 7,124→7,125、
> GatherUI 58,994→58,996、app Sources 74,809→74,818；surface：GatherProtocol public_types 522→523、
> public_declarations 3,220→3,222（TemporaryPaths 运行时临时根）。均为哈希快路径/临时根接缝与回归用例的必要增量。

- **app 轮询等待地板（≈10.9 s，53–55%）**：`awaitStableCount`（Tests/GatherAppTests/Support/TestHelpers.swift:156）
  22 次 × 300 ms = 6.6 s；5 个 `setVisible` 用例实测 8.33 s。建议把 VM 的取消/停止改成可观察完成事件（或 gate），
  测试不再靠固定窗口；退路 20–30 ms ×2。预估 app 串行 −4.6~6.0 s、并行 −1.5~2.0 s。
- **JobServiceTests 负向窗口（≈2.75 s / suite 3.4 s）**：13 处固定窗口（:273,488,518,579,599,608,725,778,803,849,903,939,955）。
  建议给 JobService 注入时钟/tick hook。预估 core −1.8~2.4 s。
- **三条全仓静态门禁重复 walk（≈1.3 s）**：PhotoVisibilityGate 0.41 s、LocalizationParity 0.69 s、ButtonStylePolicy 0.20 s
  各自遍历 Sources。建议 core 侧提供一次文件快照或合并到同一进程。收益 −1.3 s，风险低-中。
- **proof.js 每用例 spawn node（0.53 s）与 ExportPost 超时地板（1.0 s）**：建议 proof.js 合并为单进程/单脚本场景，
  ExportPost 改可注入超时（0.2 s 级）。
- **纯 Swift 大载荷（评审 P2）**：`NavigationService.fingerprintHash`（全会话 rows，1–2 MB+）、
  `ExportService+Plan.deliveryFingerprint`（全部导出 rows，数 MB）、`ProofFeedbackService.batchId`
  （selection.json KB–MB）仍走纯 Swift `SHA256.hash`；改走 `FileHasher.sha256Hex`（需定 package/internal 可见性）
  后预计各降 1–2 个数量级 CPU。
- **测试临时目录 RAM 化（2026-12-08 已闭环）**：macOS Foundation 的 `FileManager.default.temporaryDirectory` /
  `NSTemporaryDirectory()` 不读 `TMPDIR`（恒为 `/var/folders/.../T`）。现新增 `GatherProtocol.TemporaryPaths.directory()`
  （读 `GATHER_TEMP_ROOT`）+ `GatherTestSupport.testTempRoot()`，已迁移 152 处测试调用与 5 处生产运行时临时路径
  （跨进程锁、导出钩子、打印预览等）；督导器把 `GATHER_TEMP_ROOT` 指进卷。仍不可重定向：CoreML/Espresso 图缓存、
  UserDefaults plist、AppKit 系统缓存。

---

### 2026-12-09 全量评审修复（6 提交 review 后）

- preflight.sh：`${arg}`/`${name}` 加花括号（bash 3.2 + UTF-8 下 `$name（` 会触发 unbound variable）；
  run-swift-tests 的 build= 加 0 下限。
- 导出锐化：boxBlurRGBA 入口加 precondition(pixels.count == w*h*4)；回退合成循环的 unsafe 改动
  （实测 191→191ms 无收益）。
- sidecar 快路径：仅本地卷启用（fstatfs + MNT_LOCAL），open 加 O_NOFOLLOW/O_NONBLOCK——符号链接、
  FIFO、SMB/NFS 一律回退枚举，避免 F_GETPATH 在链接/网络卷上返回不同尾名；新增链接大小写用例。
- VectorIndex.neighbors：queryOffset >= 0 守卫（旧实现数组下标 trap，指针实现会是 UB）。
- 文档：CI self-test 计数 10→13、preflight 耗时/门禁计数校正、cleanup 段落空行。
- Sources +1 行（103118→103119），用 --write-baseline --allow-growth 批准。

### 2026-12-09 导出锐化并行化（P2）

- 变更：ExportService.boxBlurRGBA 去边界检查 + 大图（≥1M 像素）按行/列 concurrentPerform 并行；
  逐像素累加顺序不变，输出逐位相同。合成循环保持带边界检查版本（实测 191→191ms 无收益，已回退）。
- 实测（36MP，radius=2）：模糊 378ms → 67ms；整条锐化路径 714ms → 404ms（draw 145 + blur 67 +
  combine 191 + makeImage 0）。小图仍走顺序路径，避免并行开销与行为差异。
- 验证：46 个导出/输出测试通过（含锐化边缘断言）；module-size Sources 103096 → 103118（+22），
  用 --write-baseline --allow-growth 显式批准。

### 2026-12-09 性能剖析第二轮（sidecar 路径解析快路径）

- 变更：SidecarXMPProvider.resolveSidecarPath 增加 open + fcntl(F_GETPATH) 快路径（取磁盘真实
  大小写尾名），失败/符号链接/无权限时回退原目录枚举；测试新增 4 个等价性用例。
- 理由：微基准测得单目录 1 万条目枚举 25.6ms/次（早前一轮 13.9ms）、每张 sidecar 写回约 10 次；
  改用 F_GETPATH 后 0.008ms/次（本地卷；网络卷/符号链接/无权限回退枚举），与旧实现一致（fixture 与 16 个 SidecarXMPProvider
  测试全绿），不涉及 deliveries.xmp_path 等持久键迁移。
- 基线：GatherAnalysis Sources LOC 只降（5988 → 5986），gather-core Sources 103077 → 103096（+19，
  为本快路径与其注释），已用 check-module-size --write-baseline --allow-growth 显式批准。

### 2026-12-08 全量审计修复（三份 audit）

- P0 已修：ExportSpecsWave2Tests 套件加 .serialized —— WatermarkLogoCache 是进程级 static，
  水印测试与导出测试并行会互清/互填（entryCount==1 偶发假红，all-par2.log:3039）。
- P1 已修：test.sh EXIT trap 在督导下只清 GATHER_TEMP_ROOT（不再扫共享系统 temp，避免误删
  同机其他 run）；并行两包日志按 GATHER_TEST_LOG_SUFFIX=-core/-app 分离（显式 TEST_LOG
  也派生）；run_swift_test 失败改 return 1 + 子 shell set +e 捕获真实 rc；CI 的 gather-core/gather-app 显式
  GATHER_TEST_RAM=0（runner 一次性盘 + hdiutil 权限未验证；本地默认仍开卷）。
- P1 已修（清理）：--clean-temp 扩展 >1 天工具链 scratch（TemporaryDirectory.* /
  swift-generated-sources）与测试 UserDefaults plist；EXIT trap 每轮清本次新建的测试 plist
  （实测 549 个 → 0；每轮不再累积）。
- P1 延后：看门狗 perl alarm 只杀 swift 驱动、不杀测试进程组（需 setsid/进程组 kill）；
  SIGKILL 后没有 GatherTests* 卷回收（需 token 校验的 stale-volume 扫描）。
- P2 延后（CI 审计 Top1/2）：test job 源感知/滚动 cache（sha + restore-keys + v2 salt，先
  main-only save）；清 114 条测试告警后单次 swift test -Xswiftc -warnings-as-errors 并删
  warnings job（当前拆分只并行化，不省 runner-min）。
- P3 已修：删死变量 GATHER_TEST_TEMP_ROOT；TestTempRoot 注释对齐 GATHER_TEMP_ROOT；
  check-docs-facts.sh 注释「warnings 在测试 job」改为独立 job。

---

- **CoreML e5rt 每轮 37 MB（2026-12-08 已修）**：旧督导把 GATHER_MODEL_CACHE_DIR 指进一次性卷，
  每轮 test.sh core 冷编译新增 ~36.8 MiB / 6 文件到 ~/Library/Caches/swiftpm-testing-helper；
  改固定 .build/gather-model-cache 后连续两轮 core 的 e5rt delta=0。剩余可选：FaceKwService 注入
  fake embedder（默认套件零编译）、随包预编译 .mlmodelc；历史 2.8 GB 可手动清（见
  docs/design/coreml-cache-analysis-2026-12-08.md）。

### 2026-12-09 任务与外部文件状态边界

- G2 与公开面更新。Protocol 增加类型化扫描范围和导出展示契约，Persistence 增加
  恢复库准备事务及 Capture One 修订快照。Host 删去目录监听的二次去重和全树保底，
  Application 删去导出展示行的转换包装。公开协议的方法数维持原口径，展示仓储直接
  返回用例模型，Persistence 公开行类型及上层引用各减少一项。
- 签名包实机验证发现 Capture One 接受重载命令后仍可能保留旧评分。Protocol 与
  Persistence 提供评分及色标的读取预期，Host 回读后才提交回执，MetadataIO
  统一写整数星级。测试覆盖实际值不一致且同批还有缺失目标的情况。

---
*本文件由 Cut 0 盘点产出；任何删除动作前先在本表把对应项改为 in-progress 并写明目标 Cut 与 owner。*

### 2026-12-09 Capture One 交接

- 挑片工作区保存 Capture One 目标文档；写回前预检集合与变体，按结果核验判断写回及相册成员。
- GatherHost 新增文档定位、变体预检与 AppleScript 回执，GatherUI 新增预检、变体选择及相册交接入口。G2 基线仅为本功能调整，测试覆盖同路径多变体、目标失效和部分回执。

### 2026-12-10 目录查询与批量索引性能

- 多维筛选共用代表行，导入顺序分页复用有界 `rowid` 查询，搜索分页延后跨会话成员聚合。保留精确回退以覆盖稀疏会话和变体密集窗口。
- G2 通过 `check-module-size.sh --write-baseline --allow-growth` 更新。GatherPersistence Sources 26,496 → 26,635，Core Sources 103,240 → 103,379。增长来自共享分页 SQL、按筛选条件批量聚合和分页成员装配。
- 实测与回归口径见 [Gather 非人脸流程性能剖析](performance-profile-2026-12-10.md)。

### 2026-12-10 筛选计数与 RAW 路径复测

- 无筛选的元数据分桶先通过资产组聚合选出照片，再查询元数据。RAW 优先和导入顺序规则与图库共用。无筛选条件的关键词与人物分桶省去元数据连接。
- 相似度解码在同一并发上限下滚动调度，已有哈希仍按原字段复用。预览预取改查磁盘缓存文件属性，继续读取既有 JPEG 缓存。
- G2 通过 `check-module-size.sh --write-baseline --allow-growth` 更新。Core Sources 103,379 → 103,403，App Sources 75,512 → 75,529。增长来自无筛选代表行聚合、解码缓冲借用和缓存条目查验。

### 2026-12-10 导入恢复与分析流水线整合

- 通过 `--write-baseline --allow-growth` 更新模块规模、公开面和端口三项基线。Core Sources 103,403 → 106,732。增长主要来自双后端人脸与校准工具、精确汉明候选索引、导入恢复，以及按版本核验的派生结果。
- 重复扫描端口增加索引版本和发布记录。导航端口在事务内重读输入和人工分组。图库通过读快照取得同一版本的页和计数。
- 基准、迁移兼容性与输入边界见 [性能剖析与流水线回归](performance-profile-2026-12-10.md)。

### 主分支流水线归并

- 通过 `--write-baseline --allow-growth` 更新模块规模和公开面基线。图库分页把资产键、变体和注释读取集中到一个池连接的读快照。挑片、初审和相似度历史读取共用目录版本判定。
- 导出直接使用带方向的源像素，锐化复用有界分块缓冲。人脸候选筛选按批复用核心向量缓冲，缩略图按键合并订阅并在持久化缓存前释放解码限额。
- 旧性能工作树的定向元数据刷新纳入现有扫描范围。扫描覆盖不完整时仍刷新会话。对照口径见 [流水线归并回归](performance-profile-2026-12-10.md)。

### 移动导入的持久化恢复

- 通过 `--write-baseline --allow-growth` 更新模块规模和公开面基线。Core Sources 106,805 → 107,599，App Sources 75,465 → 75,518。增长对应持久计划、断点恢复、目录和文件身份校验、登记门控及移动入口。
- 跨进程中断和任务重提的验证见 [移动导入恢复回归](performance-profile-2026-12-10.md)。

### 文件恢复、分析发布与写回回执

- 更新模块规模、公开面与端口基线。增长来自导入计划的登记屏障、导出发布凭据、XMP 写前存在状态、Capture One 字段核验、分析版本守卫及逐文件关键词撤销记录。
- 历史移动任务缺失原计划时要求恢复日志。历史语义撤销记录缺少逐文件变化时无法执行批次撤销。旧目录与备份使用可验证的增列迁移。
- 真实 Capture One Catalog 的多版本、同步模式和 RAW/JPEG 对照仍属于发布验收。当前遇到无法读取的结构化字段时保留待确认状态。

### 2026-12-11 挑片定位和交付并发

- 挑片页按语义命中的照片 ID 打开游标窗口，沿用服务器端的范围、排序和代表行规则。新增公开字段用于请求窗口和返回真实选中的代表照片。
- 更新模块规模和公开面基线，统计新增的定位、并发发布保护和恢复校验。基准及验收见 [挑片定位与文件交付](performance-profile-2026-12-10.md)。

### 2026-12-11 图库查询与缩略图

- 更新模块规模基线。GatherUI 增加 24 行，用于等待中的解码请求取消、名额交接和保持磁盘缓存文件名兼容。图库搜索、筛选计数和挑片查询共减少 8 行 Core Sources。公开接口和数据库结构沿用现有定义。

### 2026-12-11 搜索计数、预览缓存与索引配对

- 更新模块规模与公开面基线。Core Sources 增加 101 行，拆出图库搜索、全选和计数的实现。Persistence 增加 4 条公开声明，Application 增加 2 条，将共享候选行的查询接入现有 Photo API。App Sources 净增 2 行。Photo API 的请求、响应和数据库结构沿用现有定义。

### 2026-12-11 扩大修复范围

- 更新模块规模、公开面和端口基线，覆盖图库定位与全选的可选请求字段，以及语义标签、显式索引、选择集与任务状态的窄投影。数据库结构沿用现有定义。详见 [性能与回归记录](performance-profile-2026-12-10.md)。

### 2026-12-11 人脸分析与 RAW 画廊

- 更新模块规模基线。Core Sources 108,881 → 108,993，新增代码用于区分像素和字节输入、限制像素缓冲及共享 RAW 画廊解码。评测 CLI 与生产共用像素入口。 [性能与回归记录](performance-profile-2026-12-10.md#2026-12-11-人脸分析与-raw-画廊)

### 2026-12-11 人脸分析驻留内存

- 更新模块规模基线。Core Sources 108,993 → 109,126，新增有界 Vision 像素缓冲、相机 RAW 输入类型判定及同路径评测接入。 [内存归因与对照数据](performance-profile-2026-12-10.md#2026-12-11-人脸分析的驻留内存)

### 2026-12-11 人脸解码预取

- 更新模块规模基线。Core Sources 109,126 → 109,190，增长来自有界解码预取、按计划消费和保持原事务批次的结果缓冲。 [阶段计时与正确性回归](performance-profile-2026-12-10.md#2026-12-11-人脸解码与推理重叠)

### 2026-12-11 Vision 对齐与增量人脸查询

- 更新模块规模、公开面和端口基线。Core Sources 109,190 → 109,249，GatherAnalysis 7,437 → 7,446，GatherPersistence 27,719 → 27,769。新增代码用于延迟备用裁切和复用可见成员条件。
- GatherPersistence 公开声明 2,073 → 2,076，FaceRepository 方法 48 → 51。新增照片与签名计数，以及观察和簇的存在性查询，沿用现有数据库结构。 [分段剖析与回归](performance-profile-2026-12-10.md#2026-12-11-vision-分块与增量人脸查询)

### 2026-12-11 NEF 解码并发

- 更新模块规模基线。GatherApplication Sources 39,980 → 40,012，Core Sources 109,249 → 109,281。新增代码用于 NEF 预取容量选择，覆盖输入尺寸、内存、用户批设置和待处理照片的类型。 [冷热缓存剖析与回归](performance-profile-2026-12-10.md#2026-12-11-nef-冷热缓存与解码流水线)

### 2026-12-11 人脸编码与聚类读取

- 更新模块规模基线。Core Sources 109,281 → 109,331，GatherAnalysis 7,446 → 7,491，GatherPersistence 27,769 → 27,774。GatherAnalysis 最大文件 EmbeddingModel.swift 从 781 增到 807 行，增长来自内置 SFace 的像素输入和共享结果校验。Persistence 增加内部逐行映射。 [驻留峰值与读取对照](performance-profile-2026-12-10.md#2026-12-11-人脸编码驻留页与聚类读取)

### 2026-12-11 人脸推理吞吐与缓存命中

- 更新模块规模基线。Core Sources 109,331 → 109,387，GatherAnalysis 7,491 → 7,498，GatherApplication 40,012 → 40,061。增长来自双路 Vision 调度、共享模型同步预测、工作器取消边界和系统轨的按需读取。两个模块的最大文件分别为 812 和 1,068 行。 [吞吐与缓存对照](performance-profile-2026-12-10.md#2026-12-11-人脸推理吞吐与缓存命中)

### 2026-12-11 人物匹配指令量

- 更新模块规模基线。Core Sources 109,387 → 109,414。增加的 27 行用于缓存人物向量签名判定、保存前两名及在维度校验后按原顺序扫描向量。 [指令、周期与等价验证](performance-profile-2026-12-10.md#2026-12-11-人物匹配的指令与周期)

### 2026-12-11 Nikon NEF 保真预览

- 更新模块规模基线。Core Sources 109,414 → 109,605，GatherAnalysis 7,501 → 7,692。增加的代码用于有界读取 Nikon TIFF/MakerNote、验证 JPEG、还原 Exif 方向与色彩标签，以及检测冲突元数据。 [冷热缓存与像素等价验证](performance-profile-2026-12-10.md#2026-12-11-nikon-nef-内嵌-jpeg-保真解码)

### 2026-12-11 NEF JPEG 缓冲区

- 更新模块规模基线。Core Sources 109,605 → 109,630，GatherAnalysis 7,692 → 7,717。增长来自有界 `pread`、短读恢复和 CFData 缓冲区的所有权转移。 [热缓存指令与周期剖析](performance-profile-2026-12-10.md#2026-12-11-nef-热缓存-ipc-与方向处理)

### 2026-12-11 聚类与人物匹配

- 更新模块规模基线。Core Sources 109,630 → 109,685，GatherAnalysis 7,717 → 7,769。新增代码用于复用分块筛选缓冲、保留巩固评分和匹配顺序，以及直接生成可证明的完整哈希图。GatherApplication 增量聚类重复使用同一份状态。缓存签名和状态摘要编码沿用现有定义。 [算法与语言内核对照](performance-profile-2026-12-10.md#2026-12-11-聚类人物匹配与语言开销)

### 2026-12-11 测试内存卷与语义查询

- 更新模块规模基线。Core Sources 109,685 → 109,688，App Sources 75,982 → 76,001。Core 新增内存卷可用容量回退，并合并语义查询的排序路径。App 新增取消守卫和分页任务的取消传递。 [测试内存卷和覆盖率实测](performance-profile-2026-12-10.md#2026-12-11-测试临时卷执行时间与覆盖率)

### 2026-12-12 语义检索与任务等待

- 更新模块规模基线。Core Sources 109,688 → 109,747。GatherApplication 增加查询内标签匹配复用、搜索快照作用域和任务结算时的超时任务清理。GatherPersistence 提供语义读快照并将候选查询调整为主键查找。公开声明基线 2,076 → 2,077，新增 `PhotoSemanticsRepo.withReadSnapshot` 以便通过存储端口在一个 WAL 快照里执行多步检索。 [检索和任务等待实测](performance-profile-2026-12-10.md#2026-12-12-语义检索与任务等待)

### 2026-12-12 索引路径、资产配对与校样测试

- 更新 Core Sources 模块规模基线 109,747 → 109,808。GatherProtocol 增加能沿用旧路径语义的 UTF-8 判断，GatherApplication 按会话快照的行号定位显式补扫项，GatherPersistence 先按主文件名过滤再计算目录。测试增加旧路径字节对照和校样父目录配置回退，扩展 Unicode 重复路径与 RAW 配对的覆盖。 [性能与回归实测](performance-profile-2026-12-10.md#2026-12-12-索引路径资产配对与校样测试)
