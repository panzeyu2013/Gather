# CoreML 模型缓存与 e5rt 磁盘占用分析（2026-12-08）

> 范围：Gather 在 macOS 上调用 CoreML 人脸模型时的编译缓存、CoreML/Espresso（e5rt）图缓存位置、
> 触发条件、单次与累计空间。数据来自本机实测（18 核 / 48 GB / macOS 27.2 / Swift 6.4.2）+ 代码走读。
> 结论先行：单次触发约 37 MB（.mlmodelc）+ 36.8 MiB（e5rt，6 个文件）；旧内存卷配置会让每个
> test.sh 进程每轮都触发一次，e5rt 已累计 2.8 GB / 468 文件。该问题已用“模型编译缓存固定落 .build”
> 修复，修复后连续两轮 core 的 e5rt 增量为 0。

## 0. 结论速览

| 项 | 触发条件 | 单次空间 | 位置 | 现状 |
| --- | --- | ---: | --- | --- |
| CoreML 编译产物 .mlmodelc | 模型缓存未命中（首跑/模型变/OS 变/缓存目录变） | 37 MB | <GATHER_MODEL_CACHE_DIR>/SFace-<指纹>-<OS>-<arch>.mlmodelc；默认 .build/gather-model-cache | 37 MB，跨轮复用 |
| CoreML e5rt 图缓存 | 每次“新编译产物”被加载/执行 | 36.8 MiB / 6 文件 | ~/Library/Caches/swiftpm-testing-helper/com.apple.e5rt.e5bundlecache/<OSBuild>/<hash>/… | 2.8 GB / 468 文件（历史累计） |
| 旧行为（内存卷模型缓存） | 每轮 test.sh core/all 都冷编译 | +36.8 MiB / 轮 | 同上 | 已修：连续两轮 delta=0 |
| app 测试 | 实测不触发 FaceKwService.analyze | 0 | — | 0 |
| 生产 | 用户首次跑“人脸关键词/人脸分析” | 37 MB + 36.8 MB 一次性 | 同上 | 保留（可接受） |

## 1. 触发链路（代码）

1. 生产：WorkflowRegistry 的人脸关键词工作流 → FaceKwService.analyze
   （Sources/GatherApplication/Services/Face/FaceKwService+Analyze.swift:98）→
   FaceEmbeddingModelFactory.make(modelPath: settings.faceEmbeddingModelPath, …)。
   默认路径为空 = 随包分发的 SFace.mlpackage（gather-core/Package.swift:96-101，
   GatherAnalysis/Resources/FaceModels）。
2. CoreMLFaceEmbedder.init（Sources/GatherAnalysis/Face/EmbeddingModel.swift:398-460）
   先算全文件内容指纹，再查编译缓存：
   - 命中：MLModel(contentsOf: cacheURL)，只读，零编译；
   - 未命中：MLModel.compileModel(at: source)（:508）→ 写入
     <cacheDir>/SFace-<fingerprint>-<OS 主.次>-<arch>.mlmodelc。
3. 缓存键 = 模型内容指纹 + OS 主/次版本 + 架构（compiledModelCacheURL，:463-490）。
   因此下列任一变化都会重新编译：模型文件变化、macOS 升级、换架构、缓存目录不可写/被清、
   GATHER_MODEL_CACHE_DIR 指向新目录（旧督导器每轮把卷内新目录给它）。
4. CoreML/Espresso 在加载/执行编译模型时把 MPS 图缓存写到
   ~/Library/Caches/swiftpm-testing-helper/com.apple.e5rt.e5bundlecache/<OSBuild>/<hash>/
   该路径由 CoreML 决定，Gather 无法用 TMPDIR / GATHER_TEMP_ROOT 重定向。
   每次“新编译产物”会新增一组（6 个文件），实测单组 36,768 KiB。

## 2. 什么时候触发（测试侧，实测）

- 默认 core 套件里未 gate 的 analyze 用例会走生产路径：FaceKeywordingServiceTests、
  FaceAnalyzeDecodeTests、FaceIdentityArchitectureTests、FaceIncrementalClusterTests、
  FaceMatchBatchTests、FaceSplitReviewTests、FaceMarginDecisionTests、FaceClusterCancellationTests、
  FaceKwMatchBatchTests 等。IntegrationTestGate 的注释已自述：只 gate 了模型/Vision 用例，
  analyze 用例未 gate。
- app 套件：实测 test.sh app 的 e5rt 增量为 0（app 测试走 API stub，不实例化 FaceKwService）。
- 旧内存卷行为：test_ram.py 把 GATHER_MODEL_CACHE_DIR 指到一次性卷 → 每个测试进程每轮都冷编译。
  实测连续两次 test.sh core：e5rt 各 +37,668 KB（+6 文件）；test.sh all 同样 +37,668 KB
  （core 触发、app 不触发）。
- 持久缓存行为：GATHER_TEST_RAM=0 第一次 +37,668 KB，第二次 +0；显式
  GATHER_MODEL_CACHE_DIR=$PWD/.build/gather-model-cache 时两轮均 +0（本机已有 37 MB 缓存）。
- 编译耗时：单独 MLModel.compileModel 三次 0.048–0.058 s；过滤 analyze 套件冷/热 0.277 s / 0.143 s
  （含测试）。CPU 不是主要成本，磁盘写入才是。

## 3. 空间账（实测）

| 路径 | 大小 | 说明 |
| --- | ---: | --- |
| .build/gather-model-cache/SFace-…-27.2-arm64.mlmodelc | 37 MB | 当前测试用持久缓存（1 个模型） |
| ~/Library/Caches/Gather/FaceModels/SFace-… | 37 MB | 默认位置的历史/生产缓存（未走 .build 时） |
| …/swiftpm-testing-helper/com.apple.e5rt.e5bundlecache | 2.8 GB / 468 文件 | 每次编译+加载新增 6 文件 / 36.8 MiB；约 76 次历史编译 |
| 单组最大文件 | 38,537,336 B（resources.bin） | 一组 = <hash>/<bundle>/…/main_mps_graph.mpsgraphpackage/resources.bin + 5 小文件 |
| 内存卷 | 256 MiB | e5rt 不在卷内，旧配置下“零落盘”不成立 |

> 归因边界：swiftpm-testing-helper 的 e5rt 缓存是所有 SwiftPM CoreML 测试共享的；本机当前只有
> Gather 在跑 CoreML 测试，故按 Gather 归因；若同机其他 SPM 项目跑 CoreML，需按 bundle 再细分。

## 4. 为什么“卷内模型缓存”反而更费盘

- MLModel.compileModel 的产物内容确定性很高，但 e5rt 缓存按“编译/加载实例”生成；
  每次用全新临时路径编译，CoreML 就新增一组图缓存（实测每轮 +6 文件）。
- 把 GATHER_MODEL_CACHE_DIR 放进一次性内存卷（卷名/UUID 每轮变）→ 每轮都 miss →
  每轮都新增 36.8 MiB。
- 固定 GATHER_MODEL_CACHE_DIR=.build/gather-model-cache 后：第一次冷编译写 37 MB .mlmodelc +
  36.8 MB e5rt，之后命中 .mlmodelc，e5rt 按同一路径/内容复用，不再增长（实测连续两轮 delta=0）。
- 代价：.build/gather-model-cache 占 37 MB 磁盘（缓存，可删；删后下次重建一次）。

## 5. 已实施修复（本轮）

- scripts/lib/test_ram.py：不再把 GATHER_MODEL_CACHE_DIR 注入卷（只保留
  CLANG_MODULE_CACHE_PATH）；自测新增断言“模型缓存不注入卷”（32 项）。
- scripts/test.sh：默认 GATHER_MODEL_CACHE_DIR=$ROOT/.build/gather-model-cache（跨轮复用），
  不再随督导卷变化；注释说明原因。
- 实测修复后：test.sh core 连跑两轮 e5rt delta 均 0；self-test 32 项 OK。
- --clean-temp 已扩展：可报告/清理 >1 天的 e5rt 组（当前样本 mtime 均为今日，故统计为 0）。
  手动彻底清理（安全，缓存可重建）：
    rm -rf ~/Library/Caches/swiftpm-testing-helper/com.apple.e5rt.e5bundlecache
  预计释放约 2.8 GB；下次首次跑 analyze 会重建约 37 MB。

## 6. 剩余建议（按性价比）

| # | 动作 | 类型 | 收益 | 风险 |
| ---: | --- | --- | --- | --- |
| 1 | 已做：模型缓存固定 .build | 脚本 | 每轮少 36.8 MB 盘写 + 一次冷编译 | 低（缓存目录 37 MB） |
| 2 | 给 FaceKwService 注入 embeddingProvider（测试传 fake），或把 analyze 用例纳入 GATHER_MODEL_TESTS gate | 改 Sources/测试 | 默认套件完全不编译/不加载模型；e5rt 零增长 | 中（生产注入点/覆盖取舍） |
| 3 | 随包分发预编译 .mlmodelc | 构建 | 生产首跑也不编译 | 中（与 OS/arch 耦合，包体 +37 MB） |
| 4 | e5rt 清理策略（--clean-temp 或手动） | 脚本/运维 | 释放历史 2.8 GB | 低（缓存重建一次） |
| 5 | CI 保持 GATHER_TEST_RAM=0 + .build 缓存 | CI | CI 首次后 e5rt 不再增长 | 低（已设） |

## 7. 复现命令

```bash
# 1) 看当前占用
du -sh ~/Library/Caches/swiftpm-testing-helper/com.apple.e5rt.e5bundlecache
du -sh .build/gather-model-cache ~/Library/Caches/Gather/FaceModels

# 2) 测每轮增量（d 为 e5rt 目录）
b=$(du -sk "$d" | awk '{print $1}'); ./scripts/test.sh core; a=$(du -sk "$d" | awk '{print $1}'); echo $((a-b)) KiB

# 3) 测编译耗时（需本机 Swift/CoreML）
swiftc -O -o /tmp/coreml-bench /tmp/coreml-bench.swift && /tmp/coreml-bench \
  "$PWD/desktop/native/gather-core/Sources/GatherAnalysis/Resources/FaceModels/SFace.mlpackage"
```

## 8. 待核实

- [ ] e5rt 缓存键的确切语义（Apple 私有）：为何同一模型重复编译会新增组；本报告按“新编译实例 → 新组”归因，未逆向 CoreML。
- [ ] 同机其他 SwiftPM/CoreML 项目是否共用该 helper 缓存（当前按 Gather 归因）。
- [ ] macOS 大版本升级后旧组是否自动失效（预期失效，未实测）。
- [ ] FaceKwService 注入 fake embedder 后 analyze 用例是否仍覆盖签名/缓存逻辑（需设计 seam 的契约）。
