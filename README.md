<div align="center">

# Gather

**A local-first native photo culling and catalog companion for Capture One.**

Gather turns folders and Capture One selections into focused workspaces for
browsing, culling, similarity review, face keywording, and reliable metadata
writeback.

[简体中文](docs/README.md) · [Features](#core-workflows) · [Quick start](#quick-start)

[![CI](https://github.com/panzeyu2013/Gather/actions/workflows/ci.yml/badge.svg)](https://github.com/panzeyu2013/Gather/actions/workflows/ci.yml)
![macOS 26+](https://img.shields.io/badge/macOS-26%2B-252525?logo=apple)
[![MIT License](https://img.shields.io/badge/license-MIT-c56a42.svg)](LICENSE)

</div>

> [!IMPORTANT]
> Gather is a macOS Swift/SwiftUI application. The current source-build
> workflow produces an unsigned `.app`; signing, notarization, installation
> and commercial-signal validation are separate release activities.

## Why Gather?

Capture One remains the source of truth for developing photos. Gather focuses
on high-volume decisions: finding related frames, comparing near-duplicates,
applying ratings and labels, assigning people keywords, and moving those
decisions back through metadata.

- **Local-first:** photos, indexes, models, and metadata processing stay on the
  computer; the app does not run a local web service.
- **Native workflow:** SwiftUI pages call 16 typed domain APIs (195 methods)
  in-process across nine functional SwiftPM targets (18 total, incl. test/tool targets); there is no Electron, browser
  renderer, JavaScript IPC runtime, or string-command router.
- **Recoverable writeback:** metadata changes are persisted in the `deliveries`
  queue and processed with conflict detection and restart recovery.
- **RAW/JPEG aware:** variants can be folded into one logical photo while
  uncertain pairs remain available for review.

## Core workflows

| Workflow | What it provides |
| --- | --- |
| **Dashboard and Library** | Workspaces, cross-workspace browsing, filters, logical RAW/JPEG assets, and paginated galleries. |
| **Culling** | Pick/reject, ratings, color labels, comparison, undo/redo, metadata sync, retry, and cleanup. |
| **Ingest** | Card/folder import with EXIF-based rename templates, checksum verification, optional second destination, and the same RAW/JPEG pairing as the library. |
| **Metadata and IPTC** | Read effective EXIF/XMP/IPTC (including IPTC embedded in JPEGs), edit 32 IPTC Core/Extension fields on a single photo, apply named templates to a batch, and undo either path from the batch history. |
| **Triage suggestions** | Technical-quality hints (Beta) written as portable signals (empty-rating only by default, private namespace, optional keywords) with a batch undo guard. |
| **Reject move** | Move rejected photos to `_rejects` without deleting them; RAW/JPEG variants move together and a shared `.xmp` is copied, never stolen from the file that stays. |
| **Similarity and duplicates** | dHash clustering, threshold review, exact/visual duplicate groups, and safe resolution. |
| **People and face keywords** | Native Vision analysis orchestration, cluster review, person binding, and XMP keyword writeback. |
| **Export and jobs** | Preview, variant-aware output, JPEG/TIFF conversion, XMP copy, resumable jobs, cancellation, and reports. |

## Quick start

### Requirements

- macOS 26 or later
- Xcode 26 or later (Swift 6.2+; the packages declare `swift-tools-version: 6.2`)
- Capture One is optional for folder-only workflows
- Face analysis requires the system Vision framework; real-dataset quality
  validation is an external acceptance activity

### Run tests

```bash
# Local only. Core: parallel main batch + serial batch for process-global
# logger/DB-threshold suites. App: parallel (NSWindow/KVO SIGSEGV fixed 2026-10-29).
# CI runs these suites serially — see the note below.
./scripts/test.sh core
./scripts/test.sh app

# Or both: ./scripts/test.sh all
# Run just one suite
./scripts/test.sh core --filter ReadPoolTests
```

The local and CI test runners default to a disposable APFS RAM volume for
`$TMPDIR` and `GATHER_TEMP_ROOT`. Scratch databases and fixtures use the volume.
Build products, Clang modules and compiled models stay in `.build` for reuse.
Set `GATHER_TEST_RAM=0` to opt out for one run. The 2 GB backup benchmark
defaults to disk because its database and snapshot exceed the RAM volume.

`scripts/test.sh all` runs the packages concurrently. Core uses two batches to isolate
suites that change process-wide logger or SQLite settings. With `--filter`,
core runs just the matching tests in one serial batch. Use `--no-parallel`
to run either package in one serial batch.

CI sets `GATHER_STRICT_SOURCES=1` for both the warnings check and the test
build so SwiftPM can reuse compiled production modules. It runs each package
serially through `scripts/run-swift-tests.sh` with a log file and a 20-minute
watchdog. The workflow's `Core tests` step explains how
blocking locks can exhaust the cooperative thread pool on a 3–4 vCPU runner.

The default suites are correctness-only. Quality/recall/F1 baselines and
CoreML/Vision model inference are opt-in and run manually (the scheduled nightly
workflow was removed on 2026-10-29); they are not in the PR loop. Note: the
FaceKwService.analyze integration tests do run by default and may compile the
bundled SFace model once via the `.build` model cache (see docs/design/
coreml-cache-analysis-2026-12-08.md). Normal tests never assemble the `.app` bundle.

### Build a macOS application bundle

```bash
./desktop/native/build.sh
```

The full bundle build is a release/packaging activity, not part of the normal
test loop. The bundle is assembled at `release/Gather.app`. `release` is the
default (set `CONFIGURATION=debug` for a debug build). The script does not require a
JavaScript toolchain and leaves signing disabled unless `CODESIGN_IDENTITY`
is explicitly provided. When signing, it applies hardened runtime plus
`desktop/native/Gather.entitlements` (Apple Events for the Capture One bridge)
and re-reads the signed entitlements. Assembly also asserts the bundled
`FaceModels/SFace.mlpackage` + `manifest.json` and non-empty
`Localizable.strings` for both localizations before declaring success.

## Data and security model

```text
SwiftUI (GatherUI)
  ↓ AppServices：16 个域协议 / 195 个类型化方法（同进程直连）
GatherHost（AppComposition 组合根 / AppRuntime / Live*API）
  ↓
GatherApplication（服务编排、JobService）
  ├─ GatherDelivery：DeliveryCoordinator（XMP 写回：重试 / 冲突 / 重启恢复）
  ├─ GatherPersistence：SQLite WAL + SchemaCurrent（57 表 / 461 列 / user_version=1）
  └─ GatherAnalysis：dHash 精确汉明聚类、Vision/Core ML 人脸、RAW/ImageIO 解码
```

The nine functional targets are `GatherProtocol` (values, API, error codes),
`GatherPersistence` (SchemaCurrent, Database, repositories), `GatherDelivery`
(delivery engine), `GatherAnalysis`, `GatherApplication` (services),
`GatherMetadataIO` (XMP/JPEG/IPTC write path), `GatherUI`, `GatherHost`, and
`GatherApp`. `AppComposition` is
the single composition root; `AppRuntime` owns job lifecycle. There is no
118-command router; `Database.open(at:)` opens the current schema (user_version=1);
incompatible databases fail closed (no migration chain).

Destructive operations use the compile-time `Confirmed<T>` marker plus real UI
confirmation, photo paths are resolved from database-owned assets, and
writeback is persisted in `deliveries` with retries, conflict handling, and
restart recovery.

See [Architecture Decisions](docs/ADR.md), [Development guide](docs/DEVELOPMENT.md)
(tests and gates), and [Roadmap](docs/ROADMAP.md).

## Documentation

- [Development and contributing guide](docs/DEVELOPMENT.md)
- [Roadmap](docs/ROADMAP.md)
- [Architecture decisions](docs/ADR.md)
- [简体中文文档](docs/README.md)

## Contributing

Issues and pull requests are welcome. The two Swift packages each carry their own test suite;
`./scripts/test.sh core|app` (or `all`) runs them — see the [development guide](docs/DEVELOPMENT.md).
Do not run the full bundle build in the normal test loop; it is reserved for
release/packaging (or when the change explicitly touches packaging and needs a
bundle check).

## License

Gather is available under the [MIT License](LICENSE).
