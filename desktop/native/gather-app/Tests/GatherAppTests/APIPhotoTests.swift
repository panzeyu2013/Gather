// desktop/native/gather-app/Tests/GatherAppTests/APIPhotoTests.swift
// Cut 1 / B2：LivePhotoAPI / LiveAssetAPI / LiveAlbumAPI / LiveNavigationAPI
// 以及 LivePhotoPathPolicy 的行为测试。
//
// 覆盖：
// - PhotoAPI 的 7 个方法（分页/全局查询/建议/尺寸/缩略图优先/批量预加载）；
// - 路径授权的两条路径（单路径 PHOTO_NOT_FOUND、批量过滤未登记项）；
// - AssetAPI 的候选/卷读取与三个确认型写入口的错误收敛；
// - AlbumAPI 的 CRUD + 分页查询 + 参数校验；
// - NavigationAPI 的列表/默认参数/NAV_* 错误映射。
// 全部使用内存 SQLite + 临时目录，不触碰用户数据；破坏性入口一律显式
// Confirmed<T>（D-011）。

import Foundation
import Testing
import GatherProtocol
import GatherPersistence
import GatherDelivery
import GatherAnalysis
import GatherApplication
@testable import GatherUI
@testable import GatherHost
import GatherTestSupport

private struct PhotoAPIFixture {
    let db: DBConnection
    let photoRepo: PhotoRepo
    let sessionRepo: SessionRepo
    let settingsService: SettingsService
    let jobService: JobService
    let photoAPI: LivePhotoAPI
    let assetAPI: LiveAssetAPI
    let albumAPI: LiveAlbumAPI
    let navigationAPI: LiveNavigationAPI

    init() throws {
        let db = try makeTestDB()
        let sessionRepo = SessionRepo(connection: db)
        let photoRepo = PhotoRepo(connection: db)
        let settingsService = SettingsService(repo: SettingsRepo(connection: db))
        let jobService = JobService(repo: AnalysisJobRepo(connection: db))
        let assetRepo = AssetRepo(connection: db)
        let filterEngine = FilterEngine(connection: db)
        let jobAPI = LiveJobAPI(jobService: jobService)

        self.db = db
        self.photoRepo = photoRepo
        self.sessionRepo = sessionRepo
        self.settingsService = settingsService
        self.jobService = jobService
        self.photoAPI = LivePhotoAPI(
            photoRepo: photoRepo,
            assetRepo: assetRepo,
            transactions: db, fileLock: XMPFileLock(),
            filterEngine: filterEngine,
            imagePreloadService: ImagePreloadService(),
            settingsService: settingsService,
            jobAPI: jobAPI,
            facetQuery: FacetQuery(connection: db)
        )
        self.assetAPI = LiveAssetAPI(assetRepo: assetRepo)
        self.albumAPI = LiveAlbumAPI(
            albumRepo: SmartAlbumRepo(connection: db),
            filterEngine: filterEngine,
            curation: CurationService(
            collections: CollectionRepo(connection: db),
            stacks: StackRepo(connection: db),
            duplicates: GlobalDuplicateQuery(connection: db),
            transactions: db)
        )
        self.navigationAPI = LiveNavigationAPI(
            navigationService: NavigationService(connection: db)
        )
    }

    func makeSession(_ name: String = "B2") throws -> String {
        try sessionRepo.create(name: name, source: "test").id
    }

    @discardableResult
    func addPhotos(_ sessionId: String, _ paths: [String]) throws -> Int {
        try photoRepo.addPhotos(
            sessionId: sessionId,
            filepaths: paths.map { PhotoAddInput(filepath: $0, width: 10, height: 20) },
            "test"
        ).added
    }
}

private func makeTempDirectory() throws -> URL {
    // task-45：统一走 GatherTestSupport.makeTempDir（TempHygiene 登记；行为等价）。
    URL(fileURLWithPath: try GatherTestSupport.makeTempDir(prefix: "gather-b2-api"))
}

/// 1x1 PNG：用于让 RAWDecoder.getDimensions 走真实 ImageIO 路径。
private let onePixelPNG = Data(base64Encoded:
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="
)!

private func makePNG(in directory: URL, name: String = "pixel.png") throws -> String {
    let url = directory.appendingPathComponent(name)
    try onePixelPNG.write(to: url)
    return url.path
}

@Suite("B2 Live API")
struct APIPhotoTests {
    // MARK: - Photo

    @Test("photo.page：键集分页 + PhotoData 形状")
    func photoPageAssemblesRows() async throws {
        let fixture = try PhotoAPIFixture()
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionId = try fixture.makeSession()
        let first = try makePNG(in: directory, name: "a.png")
        let second = try makePNG(in: directory, name: "b.png")
        #expect(try fixture.addPhotos(sessionId, [first, second]) == 2)

        let page = try await fixture.photoAPI.page(
            try PhotoPageQuery(sessionId: sessionId, limit: 1)
        )
        #expect(page.rows.count == 1)
        #expect(page.rows[0].sessionId == sessionId)
        #expect(page.rows[0].variantCount == 1)
        #expect(page.rows[0].variants?.count == 1)
        #expect(page.cursor != nil)

        let next = try await fixture.photoAPI.page(
            try PhotoPageQuery(sessionId: sessionId, limit: 1, afterFirstRowid: page.cursor)
        )
        #expect(next.rows.count == 1)
        #expect(next.rows[0].id != page.rows[0].id)

        let empty = try await fixture.photoAPI.page(
            try PhotoPageQuery(sessionId: sessionId, limit: 1, afterFirstRowid: next.cursor)
        )
        #expect(empty.rows.isEmpty)
        #expect(empty.cursor == nil)
    }

    @Test("图库按数据库的逻辑资产键折叠，空键、旧前缀和同键变体与全选一致")
    func pageKeepsLegacyUngroupedPhotosSeparate() async throws {
        let fixture = try PhotoAPIFixture()
        let session = try fixture.makeSession()
        try fixture.db.exec("""
            INSERT INTO assets (id, created_at, updated_at)
            VALUES ('', 't', 't'), ('photo:single', 't', 't'), ('shared', 't', 't');
            """)
        _ = try fixture.db.prepare("""
            INSERT INTO photos (id, session_id, filepath, filename, asset_id, created_at, updated_at)
            VALUES ('single', ?1, '/a.jpg', 'a.jpg', NULL, 't', 't'),
                   ('second', ?1, '/b.jpg', 'b.jpg', '', 't', 't'),
                   ('prefixed', ?1, '/c.jpg', 'c.jpg', 'photo:single', 't', 't'),
                   ('shared', ?1, '/d.jpg', 'd.jpg', '', 't', 't'),
                   ('member', ?1, '/e.jpg', 'e.jpg', 'shared', 't', 't')
            """).run([.text(session)])

        let filter = FilterGroup(logic: .and, conditions: [
            .rule(FilterRule(field: "filename", operator: .contains, value: .string(".jpg"))),
        ])
        let collapsed = ["single", "second", "prefixed", "shared"]
        for criteria in [nil, filter] {
            for expand in [false, true] {
                let page = try await fixture.photoAPI.page(
                    try PhotoPageQuery(sessionId: session, expandVariants: expand, criteria: criteria))
                let selected = try await fixture.photoAPI.select(PhotoSelectionQuery(
                    sessionId: session, criteria: criteria, expandVariants: expand))
                #expect(page.rows.map(\.id) == (expand ? collapsed + ["member"] : collapsed))
                #expect(page.rows.map(\.id) == selected.ids)
                #expect(page.rows.prefix(2).allSatisfy { row in
                    row.assetId == nil && row.variantCount == 1 && row.variants?.first?.photoId == row.id
                })
                #expect(page.rows.last?.variants?.map(\.photoId) == ["shared", "member"])
            }
        }
        let reverse = try await fixture.photoAPI.page(PhotoPageQuery(sessionId: session, sortOrder: "desc"))
        #expect(reverse.rows.map(\.id) == Array(collapsed.reversed()))
    }

    @Test("图库可直接定位旧分页范围之外的折叠变体，继续分页并保留当前查询")
    @MainActor func gallerySeekFindsFilteredVariantBeyondOldLimit() async throws {
        let fixture = try PhotoAPIFixture()
        let session = try fixture.makeSession()
        _ = try fixture.db.prepare("""
            WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i + 1 FROM n WHERE i < 10501)
            INSERT INTO photos (id, session_id, filepath, filename, archived_at, created_at, updated_at)
            SELECT 'p' || i, ?, '/p' || i || '.jpg',
                   CASE WHEN i = 10501 THEN 'outside.jpg' ELSE 'wanted' || i || '.jpg' END,
                   CASE WHEN i = 10299 THEN '2026-01-01' END, '2026-01-01', '2026-01-01'
            FROM n
            """).run([.text(session)])
        _ = try fixture.db.exec("""
            INSERT INTO assets (id, created_at, updated_at) VALUES ('seek-pair', '2026-01-01', '2026-01-01');
            INSERT INTO asset_files (id, normalized_path, filename, created_at, updated_at)
            VALUES ('seek-raw-file', '/seek.nef', 'seek.nef', '2026-01-01', '2026-01-01');
            INSERT INTO asset_members (asset_id, file_id, member_role) VALUES ('seek-pair', 'seek-raw-file', 'raw');
            UPDATE photos SET asset_id = 'seek-pair' WHERE id = 'p10300';
            """)
        _ = try fixture.db.prepare("""
            INSERT INTO photos (id, session_id, filepath, filename, asset_id, asset_file_id, created_at, updated_at)
            VALUES ('seek-raw', ?, '/seek.nef', 'seek.nef', 'seek-pair', 'seek-raw-file', '2026-01-01', '2026-01-01')
            """).run([.text(session)])
        let criteria = FilterGroup(logic: .and, conditions: [
            .rule(FilterRule(field: "filename", operator: .startsWith, value: .string("wanted"))),
        ])
        let collapsedPage = try await fixture.photoAPI.page(PhotoPageQuery(
            sessionId: session, limit: 1, criteria: criteria, startAtPhotoId: "p10300"))
        #expect(collapsedPage.rows.map(\.id) == ["seek-raw"])
        #expect(collapsedPage.rows.first?.variants?.contains { $0.photoId == "p10300" } == true)
        let reverse = try await fixture.photoAPI.page(PhotoPageQuery(
            sessionId: session, limit: 2, sortOrder: "desc", startAtPhotoId: "p10300"))
        let reverseContinuation = try await fixture.photoAPI.page(PhotoPageQuery(
            sessionId: session, limit: 1, afterFirstRowid: reverse.cursor, sortOrder: "desc"))
        #expect(reverse.rows.map(\.id) == ["seek-raw", "p10298"])
        #expect(reverseContinuation.rows.map(\.id) == ["p10297"])

        let vm = GalleryViewModel(
            sessionId: session, provider: EmptyGalleryProvider(), job: LiveJobAPI(jobService: fixture.jobService),
            photo: fixture.photoAPI)
        vm.rules = criteria
        await vm.reload()
        let activeCriteria = vm.activeCriteria
        #expect(vm.loadedPhotos.first?.id == "p1")
        vm.stackFolds = StackFoldIndex(folds: [
            StackFold(stackId: "stack", coverPhotoId: "p10301", photoIds: ["p10300", "p10301"]),
        ])
        let outcome = await vm.locatePendingPhoto(photoId: "missing-id", photoPath: "/p10300.jpg")
        #expect(outcome == .found)
        #expect(vm.windowStartPhotoId == "p10300")
        #expect(vm.expandVariants)
        #expect(vm.activeCriteria == activeCriteria)
        #expect(vm.filteredPhotoIdSet.contains("p10300"))
        #expect(!vm.filteredPhotoIdSet.contains("p10301"))
        #expect(!vm.loadedPhotoIdSet.contains("p1"))
        #expect(vm.loadedPhotos.count == 201)

        await vm.loadMoreIfNeeded()
        #expect(vm.loadedPhotoIdSet.contains("p10500"))
        #expect(vm.loadedPhotoIdSet.count == vm.loadedPhotos.count)
        for id in ["p10299", "p10501"] {
            let excluded = await vm.locatePendingPhoto(photoId: id, photoPath: nil)
            #expect(excluded == .notFound)
            #expect(vm.windowStartPhotoId == "p10300")
        }
        await vm.refreshOnEvent()
        #expect(vm.windowStartPhotoId == "p10300")
        #expect(vm.filteredPhotoIdSet.contains("p10300"))
        await vm.reload()
        #expect(vm.windowStartPhotoId == nil)
        #expect(vm.loadedPhotos.first?.id == "p1")
    }

    @Test("photo.search / suggestions：全局投影与 total")
    func photoSearchAndSuggestions() async throws {
        let fixture = try PhotoAPIFixture()
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionId = try fixture.makeSession()
        let a = try makePNG(in: directory, name: "a.png")
        let b = try makePNG(in: directory, name: "b.png")
        try fixture.addPhotos(sessionId, [a, b])

        let criteria = FilterGroup(logic: .and, conditions: [])
        let global = try await fixture.photoAPI.search(
            try PhotoQuery(criteria: criteria, limit: 10)
        )
        #expect(global.photos.count == 2)
        #expect(global.total == 2)

        let scoped = try await fixture.photoAPI.search(
            try PhotoQuery(criteria: criteria, sessionId: sessionId, limit: 10)
        )
        #expect(scoped.photos.count == 2)
        #expect(scoped.total == 2)

        let second = try await fixture.photoAPI.search(
            try PhotoQuery(criteria: criteria, sessionId: sessionId, sortBy: "filename",
                           sortOrder: "asc", limit: 1, offset: 1)
        )
        #expect(second.photos.map(\.filename) == ["b.png"])
        #expect(second.total == 2)

        let pastEnd = try await fixture.photoAPI.search(
            try PhotoQuery(criteria: criteria, sessionId: sessionId, limit: 1, offset: 2)
        )
        #expect(pastEnd.photos.isEmpty)
        #expect(pastEnd.total == 2)

        let suggestions = try await fixture.photoAPI.suggestions(
            try PhotoSuggestionQuery(sessionId: sessionId, keyword: "Ca")
        )
        // 空库时 FilterEngine 仍返回固定字段（values 为空），与旧 filter.suggest 一致。
        #expect(suggestions.flatMap(\.values).isEmpty)

        let blankSession = await gatherError {
            _ = try await fixture.photoAPI.search(
                PhotoQuery(criteria: criteria, sessionId: "  ")
            )
        }
        #expect(blankSession?.code == .INVALID_PARAM)
        #expect(blankSession?.params["field"] == "sessionId")
    }

    @Test("photo 路径授权：未登记路径 PHOTO_NOT_FOUND / 批量过滤")
    func photoPathAuthorization() async throws {
        let fixture = try PhotoAPIFixture()
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionId = try fixture.makeSession()
        let known = try makePNG(in: directory, name: "known.png")
        let unknown = try makePNG(in: directory, name: "not-in-db.png")
        try fixture.addPhotos(sessionId, [known])

        let dimensions = try await fixture.photoAPI.dimensions(
            try PhotoDimensionsInput(paths: [known])
        )
        #expect(dimensions[known]?.width == 1)
        #expect(dimensions[known]?.height == 1)

        let unknownDimensions = await gatherError {
            _ = try await fixture.photoAPI.dimensions(
                try PhotoDimensionsInput(paths: [unknown])
            )
        }
        #expect(unknownDimensions?.code == .PHOTO_NOT_FOUND)

        let unknownPrioritize = await gatherError {
            try await fixture.photoAPI.prioritizeThumbnail(
                try ThumbnailPrioritizeInput(path: unknown, size: 256)
            )
        }
        #expect(unknownPrioritize?.code == .PHOTO_NOT_FOUND)

        // 批量预加载只接受已登记路径；全部未登记 => 不建 job、直接返回 nil。
        let none = try await fixture.photoAPI.preloadThumbnails(
            try ThumbnailPreloadInput(paths: [unknown], size: 256)
        )
        #expect(none == nil)
        #expect(try fixture.jobService.list(includeCheckpoint: false).isEmpty)

        let handle = try await fixture.photoAPI.preloadThumbnails(
            try ThumbnailPreloadInput(paths: [known, unknown], size: 256)
        )
        let created = try #require(handle)
        #expect(try fixture.jobService.list(includeCheckpoint: false).contains { $0.id == created.id })

        // 预览预加载同样是 best-effort：未登记路径不会触碰文件系统。
        try await fixture.photoAPI.preloadPreviews(
            try PreviewPreloadInput(paths: [unknown], maxDimension: 512)
        )
    }

    // MARK: - Album

    @Test("album：create / list / photos / update / delete")
    func albumCRUDAndPhotos() async throws {
        let fixture = try PhotoAPIFixture()
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionId = try fixture.makeSession()
        let a = try makePNG(in: directory, name: "a.png")
        let b = try makePNG(in: directory, name: "b.png")
        try fixture.addPhotos(sessionId, [a, b])

        // 空条件 = 全部照片；rating 走 photo_metadata_cache，测试夹具未写缓存行，
        // 用空条件验证 detail.photoCount 与分页 total 的同一计数路径。
        let criteria = FilterGroup(logic: .and, conditions: [])
        let created = try await fixture.albumAPI.create(
            AlbumCreateParams(name: "  测试相册  ", criteria: criteria)
        )
        #expect(created.name == "测试相册")
        #expect(created.photoCount == 2)

        let albums = try await fixture.albumAPI.list()
        #expect(albums.map(\.id) == [created.id])

        let page = try await fixture.albumAPI.photos(
            try AlbumPhotosQuery(albumId: created.id, limit: 10, offset: 0)
        )
        #expect(page.photos.count == 2)
        #expect(page.total == 2)

        try await fixture.albumAPI.update(AlbumUpdateParams(
            albumId: created.id,
            name: "改名",
            criteria: FilterGroup(logic: .and, conditions: [])
        ))
        let updated = try await fixture.albumAPI.list()
        #expect(updated.first?.name == "改名")

        try await fixture.albumAPI.delete(
            Confirmed(try AlbumDeleteInput(albumId: created.id))
        )
        #expect(try await fixture.albumAPI.list().isEmpty)
    }

    @Test("album：参数错误与 ALBUM_NOT_FOUND")
    func albumErrors() async throws {
        let fixture = try PhotoAPIFixture()
        let criteria = FilterGroup(logic: .and, conditions: [])

        let blankName = await gatherError {
            _ = try await fixture.albumAPI.create(AlbumCreateParams(name: "  ", criteria: criteria))
        }
        #expect(blankName?.code == .INVALID_PARAM)
        #expect(blankName?.params["field"] == "name")

        let missing = await gatherError {
            _ = try await fixture.albumAPI.photos(
                try AlbumPhotosQuery(albumId: "missing", limit: 10)
            )
        }
        #expect(missing?.code == .ALBUM_NOT_FOUND)
    }

    // MARK: - Asset

    @Test("assets：空读路径 + 确认型写入口的错误收敛")
    func assetAPIConfirmationsAndErrors() async throws {
        let fixture = try PhotoAPIFixture()
        #expect(try await fixture.assetAPI.candidates(AssetCandidatesQuery()).isEmpty)
        #expect(try await fixture.assetAPI.volumes().isEmpty)

        let missingAccept = await gatherError {
            _ = try await fixture.assetAPI.accept(
                Confirmed(try AssetCandidateReference(candidateId: "missing"))
            )
        }
        #expect(missingAccept?.code == .ASSET_LINK_CANDIDATE_NOT_FOUND)

        let missingReject = await gatherError {
            _ = try await fixture.assetAPI.reject(
                Confirmed(try AssetCandidateReference(candidateId: "missing"))
            )
        }
        #expect(missingReject?.code == .ASSET_LINK_CANDIDATE_NOT_FOUND)

        do {
            _ = try AssetCandidateReference(candidateId: "  ")
            Issue.record("空白 candidateId 必须抛错")
        } catch let error as GatherError {
            #expect(error.code == .INVALID_PARAM)
            #expect(error.params["field"] == "candidateId")
        }

        let sameRoot = await gatherError {
            _ = try await fixture.assetAPI.relinkRoot(
                Confirmed(try AssetRelinkInput(oldRoot: "/tmp/a", newRoot: "/tmp/a"))
            )
        }
        #expect(sameRoot?.code == .ASSET_RELINK_SAME_ROOT)
    }

    // MARK: - 调用方错误漏斗

    @Test("迁移调用方：GatherError 必须走 API 码值漏斗")
    @MainActor
    func gatherErrorPresentation() {
        let expected = L10n(language: .zhCN).errorText("ALBUM_NOT_FOUND")
        let error = GatherError(code: .ALBUM_NOT_FOUND)
        // Cut 4 / 4a-3b-2b：VM 不再有文案漏斗，统一 CommandError + 渲染期解析。
        let l10n = L10n(language: .zhCN)
        #expect(CommandErrorText.resolve(CommandError(error), with: l10n) == expected)
        #expect(CommandError(error).code == "ALBUM_NOT_FOUND")
    }

    // MARK: - Navigation

    @Test("navigation：list / analyze 默认值 / NAV_* 错误映射")
    func navigationDefaultsAndErrors() async throws {
        let fixture = try PhotoAPIFixture()
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let sessionId = try fixture.makeSession()
        try fixture.addPhotos(sessionId, [try makePNG(in: directory)])

        #expect(try await fixture.navigationAPI.list(sessionId).isEmpty)

        // 空库/无拍摄时间：analyze 返回空组，但仍校验 burst/scene 范围。
        #expect(try await fixture.navigationAPI.analyze(
            NavigationAnalyzeParams(sessionId: sessionId, dryRun: true)
        ).isEmpty)

        let burstGap = await gatherError {
            _ = try await fixture.navigationAPI.analyze(
                NavigationAnalyzeParams(sessionId: sessionId, burstGapSeconds: 0)
            )
        }
        #expect(burstGap?.code == .NAV_BURST_GAP_INVALID)

        let missingGroup = await gatherError {
            _ = try await fixture.navigationAPI.split(
                NavigationSplitParams(
                    sessionId: sessionId,
                    groupId: "missing",
                    beforePhotoId: "missing"
                )
            )
        }
        #expect(missingGroup?.code == .NAV_GROUP_NOT_FOUND)

        let mergeMinTwo = await gatherError {
            _ = try await fixture.navigationAPI.merge(
                NavigationMergeParams(sessionId: sessionId, groupIds: ["g1"])
            )
        }
        #expect(mergeMinTwo?.code == .NAV_MERGE_MIN_TWO)

        let blankSession = await gatherError {
            _ = try await fixture.navigationAPI.list("  ")
        }
        #expect(blankSession?.code == .INVALID_PARAM)
        #expect(blankSession?.params["field"] == "sessionId")
    }

    @Test("P2-2：select 按搜索/状态返回 ID 集与 hash")
    func selectReturnsIdsAndHash() async throws {
        let fixture = try PhotoAPIFixture()
        let sessionId = try fixture.makeSession()
        try fixture.addPhotos(sessionId, ["/tmp/gather-p1.cr3", "/tmp/gather-p2.cr3"])
        let updated = try fixture.db.prepare(
            "UPDATE photos SET status = 'missing' WHERE filename = 'gather-p2.cr3'"
        ).run([])
        try #require(updated == 1)

        let byName = try await fixture.photoAPI.select(
            PhotoSelectionQuery(sessionId: sessionId, search: "p1", limit: 10))
        #expect(byName.ids.count == 1)
        #expect(byName.idsHash.count == 64)
        #expect(!byName.truncated)

        let offline = try await fixture.photoAPI.select(
            PhotoSelectionQuery(sessionId: sessionId, filter: .offline, limit: 10))
        #expect(offline.ids.count == 1)

        let full = try await fixture.photoAPI.select(PhotoSelectionQuery(sessionId: sessionId, limit: 2))
        let limited = try await fixture.photoAPI.select(PhotoSelectionQuery(sessionId: sessionId, limit: 1))
        #expect(full.ids == byName.ids + offline.ids)
        #expect(!full.truncated)
        #expect(limited.ids == byName.ids)
        #expect(limited.idsHash == byName.idsHash)
        #expect(limited.truncated)
    }

    @Test("图库筛选后全选使用 20,000 张上限并排除归档")
    func gallerySelectionUsesSelectionLimit() async throws {
        let fixture = try PhotoAPIFixture()
        let session = try fixture.makeSession()
        _ = try fixture.db.prepare("""
            WITH RECURSIVE seq(n) AS (VALUES(1) UNION ALL SELECT n + 1 FROM seq WHERE n < 20003)
            INSERT INTO photos (id, session_id, filepath, filename, archived_at, created_at, updated_at)
            SELECT 'p' || n, ?, '/p' || n || '.jpg',
                   CASE WHEN n <= 20002 THEN 'wanted' ELSE 'other' END || n || '.jpg',
                   CASE WHEN n = 2 THEN '2026-01-01' END, '2026-01-01', '2026-01-01'
            FROM seq
            """).run([.text(session)])
        let criteria = FilterGroup(logic: .and, conditions: [
            .rule(FilterRule(field: "filename", operator: .startsWith, value: .string("wanted"))),
        ])
        let first = try await fixture.photoAPI.select(PhotoSelectionQuery(
            sessionId: session, limit: 501, criteria: criteria, expandVariants: false))
        #expect(first.ids.count == 501)
        #expect(first.truncated)

        let input = try PhotoSelectionQuery(sessionId: session, criteria: criteria, expandVariants: false)
        let capped = try await fixture.photoAPI.select(input)
        #expect(capped.ids.count == 20_000)
        #expect(capped.ids.last == "p20001")
        #expect(!capped.ids.contains("p2"))
        #expect(capped.truncated)
        _ = try fixture.db.prepare("UPDATE photos SET archived_at = '2026-01-02' WHERE id = 'p20002'").run([])
        let exact = try await fixture.photoAPI.select(input)
        #expect(exact.ids == capped.ids)
        #expect(exact.idsHash == capped.idsHash)
        #expect(!exact.truncated)
    }

    @Test("图库全选与网格一致，匹配 JPEG 时使用可见 RAW 代表或展开变体")
    func gallerySelectionFollowsVisibleVariants() async throws {
        let fixture = try PhotoAPIFixture()
        let session = try fixture.makeSession()
        _ = try fixture.db.exec("""
            INSERT INTO assets (id, created_at, updated_at) VALUES ('pair', '2026-01-01', '2026-01-01');
            INSERT INTO asset_files (id, normalized_path, filename, created_at, updated_at)
            VALUES ('raw-file', '/raw.nef', 'raw.nef', '2026-01-01', '2026-01-01');
            INSERT INTO asset_members (asset_id, file_id, member_role) VALUES ('pair', 'raw-file', 'raw');
            """)
        _ = try fixture.db.prepare("""
            INSERT INTO photos (id, session_id, filepath, filename, asset_id, asset_file_id, created_at, updated_at)
            VALUES ('jpg', ?, '/selected.jpg', 'selected.jpg', 'pair', NULL, '2026-01-01', '2026-01-01'),
                   ('raw', ?, '/raw.nef', 'raw.nef', 'pair', 'raw-file', '2026-01-01', '2026-01-01')
            """).run([.text(session), .text(session)])
        let criteria = FilterGroup(logic: .and, conditions: [
            .rule(FilterRule(field: "filename", operator: .eq, value: .string("selected.jpg"))),
        ])
        for (expand, expected) in [(false, ["raw"]), (true, ["jpg", "raw"])] {
            let grid = try await fixture.photoAPI.page(PhotoPageQuery(
                sessionId: session, expandVariants: expand, criteria: criteria))
            let selection = try await fixture.photoAPI.select(PhotoSelectionQuery(
                sessionId: session, criteria: criteria, expandVariants: expand))
            #expect(grid.rows.map(\.id) == expected)
            #expect(selection.ids == expected)
            #expect(!selection.truncated)
        }
    }
}
