// desktop/native/gather-core/Tests/GatherCoreTests/Database/DatabaseFacadeTests.swift
// Cut 2 / B-1：Database facade 的行为门禁（D-035）。
//
// 覆盖四件事（WP6b）：
//   1. `:memory:` 打开即当前 schema v1（57 表 / user_version = 1；唯一版本，一次成型）；
//   2. 文件库新建 → 关闭 → 重开数据保留（v1 幂等）；
//   3. 版本不符（user_version != 当前）默认 fail-closed（不改名、不动文件，显式 reset 才归档重建）；
//      user_version=99 的
//      新库在显式 resetPolicy=.renameToIncompatible 下被整体改名 `.incompatible-*`，
//      新库回到 v1；非 SQLite 文件/坏 header 默认 .failClosed 抛 .corrupt、字节不变、
//      不改名，只有显式 reset 才改名重建；
//   4. read / write 事务回滚 / 嵌套 SAVEPOINT / close 后一律 `.closed` / async 串行执行器。
//
// 说明：测试只经 Database.open / DBConnection，不接入 Repo/Service；DDL 仍由
// SchemaCurrent 单版本定义（旧快照/迁移链已删除）。
import Foundation
import Testing
import GatherTestSupport
@testable import GatherProtocol
@testable import GatherPersistence

// MARK: - 期望值 / 公共辅助

/// 当前 schema（v1）的用户表数量（逐表列数由 SchemaCurrentTests 钉死）。
private let expectedCurrentTableCount = 57

private struct TestError: Error {}

/// 每个用例独立的临时目录（避免并行执行的测试互相踩文件）。
/// task-43：统一走 GatherTestSupport.makeTempDir（TempHygiene 登记，进程退出兜底删除），
/// 不再本地拼 temporaryDirectory + UUID（行为等价，只是清理路径统一）。
private func makeTemporaryDirectory(_ label: String) throws -> URL {
    URL(fileURLWithPath: try GatherTestSupport.makeTempDir(prefix: "gather-database-facade-\(label)"))
}

private func databasePath(in directory: URL) -> String {
    directory.appendingPathComponent("gather.sqlite").path
}

/// 取单行单列的整数标量。
private func scalarInt(_ db: DBConnection, _ sql: String) throws -> Int {
    guard let raw = try db.prepare(sql).get([])?[0].intValue else {
        throw DBError.message("标量查询无结果: \(sql)")
    }
    return Int(raw)
}

/// 全部用户表名（升序，排除 sqlite_ 内部表）。
private func userTables(_ db: DBConnection) throws -> [String] {
    try db.prepare("""
        SELECT name FROM sqlite_master
         WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
         ORDER BY name
        """).query([]).compactMap { $0[0].textValue }
}

/// 全部用户列的列数（逐表 pragma 求和）。
private func userColumnCount(_ db: DBConnection) throws -> Int {
    var total = 0
    for table in try userTables(db) {
        total += try db.prepare("PRAGMA table_info('\(table)');").query([]).count
    }
    return total
}

/// 一张表的列名集合。
private func columnNames(_ db: DBConnection, table: String) throws -> Set<String> {
    Set(try db.prepare("PRAGMA table_info('\(table)');").query([]).compactMap { $0[1].textValue })
}

/// 目录里 `<db>.incompatible-*` 的文件名。
private func incompatibleCopies(in directory: URL, baseName: String = "gather.sqlite") throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path)
        .filter { $0.hasPrefix(baseName + ".incompatible-") }
}

/// 目录里 `<db>.pre-v*` 迁移备份的文件名（含同套 -wal/-shm）。
private func migrationBackups(in directory: URL, baseName: String = "gather.sqlite") throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: directory.path)
        .filter { $0.hasPrefix(baseName + ".pre-v") }
}

/// 写一行满足 V1 约束的 session（其余用例的数据载体）。
private func insertSession(_ db: DBConnection, id: String, name: String = "") throws {
    _ = try db.prepare("""
        INSERT INTO sessions (id, name, created_at, updated_at)
        VALUES (?, ?, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')
        """).run([.text(id), .text(name)])
}

/// 执行必须失败的 body，返回 `DatabaseError`（非 DatabaseError 或未抛错返回 nil）。
private func capturedError(_ body: () throws -> Void) -> DatabaseError? {
    do {
        try body()
        return nil
    } catch let error as DatabaseError {
        return error
    } catch {
        return nil
    }
}

// MARK: - 测试

@Suite("DatabaseFacadeTests")
struct DatabaseFacadeTests {

    // MARK: 1. 内存库

    @Test(":memory:：open 直接建 schema v1（57 表 / user_version = 1）")
    func memoryOpenBuildsCurrentSchema() throws {
        let database = try Database.open(at: Database.inMemoryPath)
        defer { database.close() }

        #expect(database.isInMemory)
        #expect(!database.isClosed)
        #expect(database.outcome == .created(SchemaCurrent.userVersion))

        let tables = try database.read { try userTables($0) }
        #expect(tables.count == expectedCurrentTableCount, "当前 schema 必须是 57 张表，实际 \(tables.count)：\(tables)")
        #expect(tables.contains("sessions"))
        #expect(tables.contains("delivery_intents"))
        #expect(try database.read { try scalarInt($0, "PRAGMA user_version") } == SchemaCurrent.userVersion)
        // 内存库不落盘：journal_mode 回落 memory 不是错误；checkpoint 也不得抛错。
        #expect(try database.checkpoint() == true)
    }

    @Test("逐行映射中途失败后重置语句并清除绑定")
    func mappedQueryResetsAfterRowMappingThrows() throws {
        let connection = try DBConnection(path: ":memory:")
        let statement = try connection.prepare("SELECT ? UNION ALL SELECT ?")

        #expect(throws: TestError.self) {
            _ = try statement.queryMapped([.int(1), .int(2)]) { row in
                if row[0] == .int(2) { throw TestError() }
                return row[0]
            }
        }
        #expect(try statement.query([.int(3)]) == [[.int(3)], [.null]])
    }

    // MARK: 2. 文件库重开

    @Test("文件库：新建→关闭→重开保留数据；关闭后调用抛 .closed")
    func fileDatabasePersistsAcrossReopen() throws {
        let directory = try makeTemporaryDirectory("reopen")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)

        let first = try Database.open(at: path)
        #expect(!first.isClosed)
        try first.write { try insertSession($0, id: "s-1", name: "keep-me") }
        first.close()
        #expect(first.isClosed)
        #expect(capturedError { _ = try first.read { _ in 1 } }?.kind == .closed)

        let second = try Database.open(at: path)
        defer { second.close() }
        #expect(try second.read { try scalarInt($0, "PRAGMA user_version") } == SchemaCurrent.userVersion)
        #expect(try second.read { try userTables($0).count } == expectedCurrentTableCount)
        let name = try second.read { db in
            try db.prepare("SELECT name FROM sessions WHERE id = ?").get([.text("s-1")])?[0].textValue
        }
        #expect(name == "keep-me", "重开必须保留已提交数据（v1 幂等）")
    }

    @Test("已发布的 v1 目录和备份可无损添加分析产物表")
    func addsAnalysisArtifactTablesToKnownPriorShape() throws {
        let directory = try makeTemporaryDirectory("analysis-artifacts")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)

        do {
            let old = try Database.open(at: path)
            defer { old.close() }
            try old.write { db in
                try db.exec("""
                    DROP TABLE similarity_hash_artifacts;
                    DROP TABLE group_analysis_state;
                    ALTER TABLE deliveries DROP COLUMN original_target_absent;
                    """)
                try insertSession(db, id: "keep", name: "previous catalogue")
                try db.exec("""
                    INSERT INTO photos (id, session_id, filepath, created_at, updated_at)
                    VALUES ('p1', 'keep', '/photos/original.NEF', '', '');
                    INSERT INTO similarity_hashes (session_id, photo_id, hash_hex)
                    VALUES ('keep', 'p1', '0000000000000000');
                    """)
            }
        }
        let oldBackup = try BackupVerifier.verify(path: path)
        #expect(oldBackup.tableCount == 55)

        let migrated = try Database.open(at: path)
        defer { migrated.close() }
        #expect(migrated.outcome == .opened(SchemaCurrent.userVersion))
        try migrated.read { db in
            let tableCount = try userTables(db).count
            let oldHashCount = try scalarInt(db, "SELECT COUNT(*) FROM similarity_hashes WHERE photo_id = 'p1'")
            let newHashCount = try scalarInt(db, "SELECT COUNT(*) FROM similarity_hash_artifacts")
            let stateCount = try scalarInt(db, "SELECT COUNT(*) FROM group_analysis_state")
            #expect(tableCount == expectedCurrentTableCount)
            #expect(oldHashCount == 1)
            #expect(newHashCount == 0)
            #expect(stateCount == 0)
        }
        #expect(try incompatibleCopies(in: directory).isEmpty)
        migrated.close()
        #expect(try BackupVerifier.verify(path: path).tableCount == expectedCurrentTableCount)
    }

    // MARK: 3. 旧库/非 SQLite 重置

    @Test("user_version=99 旧库（含 -wal/-shm）：整体改名 .incompatible-*，新库为 v1")
    func incompatibleDatabaseIsResetWithSidecars() throws {
        let directory = try makeTemporaryDirectory("reset")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)

        do {
            // 造一个「V1 之前」的库：任意表 + user_version=99。
            let legacy = try DBConnection(path: path)
            try legacy.exec("CREATE TABLE legacy_marker (id INTEGER PRIMARY KEY, note TEXT);")
            try legacy.exec("INSERT INTO legacy_marker (note) VALUES ('must-not-survive');")
            try legacy.exec("PRAGMA user_version = 99;")
            legacy.close()
        }

        // 关闭最后一个连接时 SQLite 可能已清理 sidecar；显式放回，确保重置必须处理三件套。
        let staleWAL = Data("stale-wal-must-be-moved".utf8)
        let staleSHM = Data("stale-shm-must-be-moved".utf8)
        try staleWAL.write(to: URL(fileURLWithPath: path + "-wal"))
        try staleSHM.write(to: URL(fileURLWithPath: path + "-shm"))

        let database = try Database.open(
            at: path,
            options: Database.Options(resetPolicy: .renameToIncompatible)
        )
        defer { database.close() }

        // 新库必须是干净的 v1：版本 1、57 表、旧表不存在（WAL 残留不得复辟旧页）。
        #expect(try database.read { try scalarInt($0, "PRAGMA user_version") } == SchemaCurrent.userVersion)
        let tables = try database.read { try userTables($0) }
        #expect(tables.count == expectedCurrentTableCount)
        #expect(!tables.contains("legacy_marker"), "旧库的表不得出现在新库里")
        #expect(capturedError {
            _ = try database.read { try scalarInt($0, "SELECT COUNT(*) FROM legacy_marker") }
        } != nil, "旧表必须已随旧库一起移走")

        // 旧文件（主库 + -wal + -shm）必须都被改名，而不是原地覆盖。
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let prefix = "gather.sqlite.incompatible-"
        let renamed = names.filter { $0.hasPrefix(prefix) }
        let renamedMain = renamed.filter { !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }
        #expect(renamedMain.count == 1, "旧主库必须改名保留：\(renamed)")
        #expect(renamed.filter { $0.hasSuffix("-wal") }.count == 1, "旧 -wal 必须一起移走：\(renamed)")
        #expect(renamed.filter { $0.hasSuffix("-shm") }.count == 1, "旧 -shm 必须一起移走：\(renamed)")

        // 改名后的主库仍是可识别的 SQLite 文件（证明移走的是旧库本身）。
        let renamedPath = directory.appendingPathComponent(try #require(renamedMain.first)).path
        let header = try Data(contentsOf: URL(fileURLWithPath: renamedPath)).prefix(16)
        #expect(header == Data("SQLite format 3\u{0}".utf8))

        // 原路径上的 sidecar 属于新库；旧 sidecar 的字节不得原地留存。
        for (suffix, stale) in [("-wal", staleWAL), ("-shm", staleSHM)] {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path + suffix)) {
                #expect(data != stale, "原路径 \(suffix) 不得还是旧库 sidecar")
            }
        }
    }

    @Test("重置换版：user_version=5 的旧库在 .renameOlderOnly 下必须归档重建（不得被当成未来版本）")
    func legacyVersionIsArchivedByProductionPolicy() throws {
        let directory = try makeTemporaryDirectory("legacy-v5")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)

        do {
            // 复制无并发写入的 v5 库，模拟进程退出后，最后一条已提交记录仍只在 WAL 中。
            let source = path + ".source"
            let legacy = try DBConnection(path: source)
            defer { legacy.close() }
            try legacy.exec("""
                PRAGMA wal_autocheckpoint = 0;
                CREATE TABLE legacy_marker (id INTEGER PRIMARY KEY, note TEXT);
                PRAGMA user_version = 5;
                PRAGMA wal_checkpoint(TRUNCATE);
                INSERT INTO legacy_marker (note) VALUES ('committed-in-wal');
                """)
            for suffix in ["", "-wal", "-shm"] {
                try FileManager.default.copyItem(atPath: source + suffix, toPath: path + suffix)
            }
        }

        // 生产策略：只归档「比当前构建旧」的库；v5 属于历史版本，必须被归档而不是抛错。
        let database = try Database.open(
            at: path,
            options: Database.Options(resetPolicy: .renameOlderOnly)
        )
        defer { database.close() }

        guard case .reset(let reason, let previousVersion, let backup) = database.outcome else {
            #expect(Bool(false), "期望归档重建，实际 outcome=\(database.outcome)")
            return
        }
        #expect(reason == .oldVersion(5), "v5 必须按旧库处理，实际 \(reason)")
        #expect(previousVersion == 5)
        #expect(FileManager.default.fileExists(atPath: backup), "旧库副本必须真实存在：\(backup)")
        #expect(FileManager.default.fileExists(atPath: backup + "-wal"))
        #expect(FileManager.default.fileExists(atPath: backup + "-shm"))
        let archived = try DBConnection(path: backup, readOnly: true)
        defer { archived.close() }
        #expect(try scalarInt(archived, "SELECT COUNT(*) FROM legacy_marker WHERE note = 'committed-in-wal'") == 1)

        // 新库回到 v1 且旧表不复辟。
        #expect(try database.read { try scalarInt($0, "PRAGMA user_version") } == SchemaCurrent.userVersion)
        let tables = try database.read { try userTables($0) }
        #expect(tables.count == expectedCurrentTableCount)
        #expect(!tables.contains("legacy_marker"), "旧表不得出现在新库里")
    }

    @Test("未来版本仍 fail closed：.renameOlderOnly 下 user_version=99 抛 .versionUnsupported 且不改名")
    func futureVersionFailsClosedEvenInProductionPolicy() throws {
        let directory = try makeTemporaryDirectory("future-v99")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)

        do {
            let future = try DBConnection(path: path)
            try future.exec("CREATE TABLE future_marker (id INTEGER PRIMARY KEY);")
            try future.exec("PRAGMA user_version = 99;")
            future.close()
        }

        let error = capturedError {
            _ = try Database.open(at: path, options: Database.Options(resetPolicy: .renameOlderOnly))
        }
        #expect(error?.kind == .versionUnsupported)
        #expect(try incompatibleCopies(in: directory).isEmpty, "未来版本绝不能被改名覆盖")

        // 文件原封不动：仍可读出 user_version=99。
        let untouched = try DBConnection(path: path)
        #expect(try scalarInt(untouched, "PRAGMA user_version") == 99)
        untouched.close()
    }

    @Test("生产归档策略保留结构异常、版本不明及非 SQLite 数据", arguments: [1, 0, -1])
    func productionPolicyDoesNotReplaceUnexpectedStorage(version: Int) throws {
        let directory = try makeTemporaryDirectory("unexpected-db")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)
        if version == -1 {
            try Data("not sqlite".utf8).write(to: URL(fileURLWithPath: path))
        } else {
            let database = try DBConnection(path: path)
            try database.exec("CREATE TABLE unexpected_marker (id INTEGER PRIMARY KEY);")
            try database.exec("PRAGMA user_version = \(version);")
            database.close()
        }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        #expect(throws: DatabaseError.self) {
            _ = try Database.open(at: path, options: .init(resetPolicy: .renameOlderOnly))
        }
        #expect(try incompatibleCopies(in: directory).isEmpty)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bytes)
    }

    @Test("非 SQLite 文件：按不兼容库重置（不抛错、旧文件保留为 .incompatible-*）")
    func nonDatabaseFileIsReset() throws {
        let directory = try makeTemporaryDirectory("not-a-database")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)

        try Data("this is definitely not a sqlite database".utf8)
            .write(to: URL(fileURLWithPath: path))

        let database = try Database.open(
            at: path,
            options: Database.Options(resetPolicy: .renameToIncompatible)
        )
        defer { database.close() }
        #expect(try database.read { try scalarInt($0, "PRAGMA user_version") } == SchemaCurrent.userVersion)
        #expect(try database.read { try userTables($0).count } == expectedCurrentTableCount)

        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(names.contains { $0.hasPrefix("gather.sqlite.incompatible-") })
    }

    @Test("非 SQLite 文件默认 fail closed：.corrupt、字节不变、不改名；显式 reset 才重置")
    func nonDatabaseFileFailsClosedByDefault() throws {
        let directory = try makeTemporaryDirectory("not-a-database-default")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)
        let garbage = Data("this is definitely not a sqlite database".utf8)
        try garbage.write(to: URL(fileURLWithPath: path))

        do {
            let database = try Database.open(at: path)
            database.close()
            Issue.record("非 SQLite 文件默认必须 fail closed")
        } catch let error as DatabaseError {
            #expect(error.kind == .corrupt)
            #expect(error.message.contains("不是 SQLite 文件"), "实际：\(error.message)")
        }

        // 默认路径只抛错：绝不改写、删除或改名用户文件。
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == garbage,
                "默认路径不得改写/截断用户文件")
        #expect(FileManager.default.fileExists(atPath: path))
        #expect(try incompatibleCopies(in: directory).isEmpty, "默认路径不得改名")
        #expect(try migrationBackups(in: directory).isEmpty, "非 SQLite 文件不得触发迁移备份")

        // 只有显式 .renameToIncompatible 才改名重建，旧字节必须原样保留。
        let database = try Database.open(
            at: path,
            options: Database.Options(resetPolicy: .renameToIncompatible)
        )
        defer { database.close() }
        #expect(try database.read { try scalarInt($0, "PRAGMA user_version") } == SchemaCurrent.userVersion)
        #expect(try database.read { try userTables($0).count } == expectedCurrentTableCount)

        let copies = try incompatibleCopies(in: directory)
        let mains = copies.filter { !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }
        #expect(mains.count == 1, "显式 reset 必须把旧文件改名保留：\(copies)")
        let renamed = directory.appendingPathComponent(try #require(mains.first))
        #expect(try Data(contentsOf: renamed) == garbage, "改名的副本必须是原文件字节")
    }

    @Test("坏 header（SQLite 魔数 + 非法页头）默认 fail closed：.corrupt、字节不变、不改名")
    func badHeaderFileFailsClosedByDefault() throws {
        let directory = try makeTemporaryDirectory("bad-header")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)
        // 前 16 字节是 SQLite 魔数，后面的页头非法：仍应走 NOTADB 的 fail-closed 分支。
        var bytes = Data("SQLite format 3\u{0}".utf8)
        bytes.append(Data(repeating: 0xAB, count: 200))
        try bytes.write(to: URL(fileURLWithPath: path))

        do {
            let database = try Database.open(at: path)
            database.close()
            Issue.record("坏 header 默认必须 fail closed")
        } catch let error as DatabaseError {
            #expect(error.kind == .corrupt)
            #expect(error.message.contains("不是 SQLite 文件"), "实际：\(error.message)")
        }

        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bytes,
                "默认路径不得改写/截断坏 header 文件")
        #expect(try incompatibleCopies(in: directory).isEmpty, "默认路径不得改名")
        #expect(try migrationBackups(in: directory).isEmpty, "坏 header 不得触发迁移备份")

        // 显式 reset 同样只改名不删除，旧字节保留。
        let database = try Database.open(
            at: path,
            options: Database.Options(resetPolicy: .renameToIncompatible)
        )
        defer { database.close() }
        #expect(try database.read { try scalarInt($0, "PRAGMA user_version") } == SchemaCurrent.userVersion)
        #expect(try database.read { try userTables($0).count } == expectedCurrentTableCount)
        let copies = try incompatibleCopies(in: directory)
        let mains = copies.filter { !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }
        #expect(mains.count == 1, "显式 reset 必须改名保留坏 header 文件：\(copies)")
        let renamed = directory.appendingPathComponent(try #require(mains.first))
        #expect(try Data(contentsOf: renamed) == bytes, "改名的副本必须是原文件字节")
    }

    // MARK: 3b. 版本不符（user_version=7）的两种形态：默认 fail-closed / 显式 reset 归档

    @Test("版本不符（user_version=7）：默认 fail closed，不改名、不动文件")
    func oldVersionFailsClosedByDefault() throws {
        let directory = try makeTemporaryDirectory("old-v1")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)

        do {
            let legacy = try DBConnection(path: path)
            try legacy.exec(SchemaCurrent.createSQL)
            try legacy.exec("PRAGMA user_version = 7;")
            try insertSession(legacy, id: "legacy-keep")
            legacy.close()
        }
        let before = try Data(contentsOf: URL(fileURLWithPath: path))

        #expect(throws: DatabaseError.self) {
            _ = try Database.open(at: path)
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == before, "fail closed 不得改文件")
        #expect(try incompatibleCopies(in: directory).isEmpty)
    }

    @Test("版本不符 + 显式 reset：归档主库与 sidecar 后重建当前 schema")
    func oldVersionIsResetWithSidecars() throws {
        let directory = try makeTemporaryDirectory("outdated-v1")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)

        do {
            let legacy = try DBConnection(path: path)
            try legacy.exec(SchemaCurrent.createSQL)
            try legacy.exec("PRAGMA user_version = 7;")
            try insertSession(legacy, id: "legacy-session")
            legacy.close()
        }

        let staleWAL = Data("stale-wal-for-outdated-v1".utf8)
        let staleSHM = Data("stale-shm-for-outdated-v1".utf8)
        try staleWAL.write(to: URL(fileURLWithPath: path + "-wal"))
        try staleSHM.write(to: URL(fileURLWithPath: path + "-shm"))

        let database = try Database.open(
            at: path,
            options: Database.Options(resetPolicy: .renameToIncompatible)
        )
        defer { database.close() }

        #expect(try database.read { try scalarInt($0, "PRAGMA user_version") } == SchemaCurrent.userVersion)
        #expect(try database.read { try userTables($0).count } == expectedCurrentTableCount)
        #expect(try database.read { try userColumnCount($0) } == SchemaCurrent.expectedColumnCount)
        let columns = try database.read { try columnNames($0, table: "similarity_cluster_meta") }
        #expect(columns.isSuperset(of: ["algorithm_version", "input_signature", "state_digest"]),
                "重置后必须带 Cut 5 三列，实际 \(columns.sorted())")
        #expect(try database.read { try scalarInt($0, "SELECT COUNT(*) FROM sessions") } == 0,
                "不兼容库必须整体重置，不得只补列保留旧数据")

        let renamed = try incompatibleCopies(in: directory)
        let mains = renamed.filter { !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }
        #expect(mains.count == 1, "旧主库必须保留为 .incompatible-*：\(renamed)")
        #expect(renamed.filter { $0.hasSuffix("-wal") }.count == 1, "旧 -wal 必须一起移走：\(renamed)")
        #expect(renamed.filter { $0.hasSuffix("-shm") }.count == 1, "旧 -shm 必须一起移走：\(renamed)")

        let renamedPath = directory.appendingPathComponent(try #require(mains.first)).path
        #expect(try Data(contentsOf: URL(fileURLWithPath: renamedPath)).prefix(16)
                == Data("SQLite format 3\u{0}".utf8), "移走的必须是旧库文件本身")
        for (suffix, stale) in [("-wal", staleWAL), ("-shm", staleSHM)] {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path + suffix)) {
                #expect(data != stale, "原路径 \(suffix) 不得还是旧库 sidecar")
            }
        }
    }

    @Test("当前 schema 文件库：重开为 opened，数据保留、无副本")
    func currentSchemaReopensWithoutReset() throws {
        let directory = try makeTemporaryDirectory("current")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)

        do {
            let current = try Database.open(at: path)
            try insertSession(current.connection, id: "keep-me")
            current.close()
        }

        let database = try Database.open(at: path)
        defer { database.close() }
        #expect(database.outcome == .opened(SchemaCurrent.userVersion))
        #expect(try database.read { try userColumnCount($0) } == SchemaCurrent.expectedColumnCount)
        #expect(try database.read {
            try $0.prepare("SELECT COUNT(*) FROM sessions WHERE id = ?").get([.text("keep-me")])?[0].intValue
        } == 1, "重开必须保留数据")
        #expect(try incompatibleCopies(in: directory).isEmpty)
    }

    @Test("user_version=99（列形正确）仍按版本重置")
    func higherUserVersionIsResetEvenWithCurrentShape() throws {
        let directory = try makeTemporaryDirectory("v99-current-shape")
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = databasePath(in: directory)

        do {
            let newer = try DBConnection(path: path)
            try newer.exec(SchemaCurrent.createSQL)
            try insertSession(newer, id: "must-not-survive")
            try newer.exec("PRAGMA user_version = 99;")
            newer.close()
        }

        let database = try Database.open(
            at: path,
            options: Database.Options(resetPolicy: .renameToIncompatible)
        )
        defer { database.close() }

        #expect(try database.read { try scalarInt($0, "PRAGMA user_version") } == SchemaCurrent.userVersion)
        #expect(try database.read { try userColumnCount($0) } == SchemaCurrent.expectedColumnCount)
        #expect(try database.read { try scalarInt($0, "SELECT COUNT(*) FROM sessions") } == 0)
        let copies = try incompatibleCopies(in: directory)
        let copiedMains = copies.filter { !$0.hasSuffix("-wal") && !$0.hasSuffix("-shm") }
        #expect(copiedMains.count == 1, "版本不兼容必须保留旧库副本：\(copies)")
    }

    // MARK: 4. 作用域 / 事务 / close / async

    @Test("write 单事务：body 抛错整体回滚，已提交数据 read 可见")
    func writeRollsBackOnError() throws {
        let database = try Database.open(at: ":memory:")
        defer { database.close() }

        try database.write { try insertSession($0, id: "s-1") }
        #expect(try database.read { try scalarInt($0, "SELECT COUNT(*) FROM sessions") } == 1)

        #expect(throws: TestError.self) {
            try database.write { db in
                try insertSession(db, id: "s-2")
                throw TestError()
            }
        }
        #expect(try database.read { try scalarInt($0, "SELECT COUNT(*) FROM sessions") } == 1)
        let ids = try database.read { db in
            try db.prepare("SELECT id FROM sessions ORDER BY id").query([]).compactMap { $0[0].textValue }
        }
        #expect(ids == ["s-1"])
    }

    @Test("嵌套 write 用 SAVEPOINT：内层失败只回滚内层，外层可继续提交")
    func nestedWriteUsesSavepoints() throws {
        let database = try Database.open(at: ":memory:")
        defer { database.close() }

        try database.write { outer in
            try insertSession(outer, id: "outer")
            do {
                try database.write { inner in
                    try insertSession(inner, id: "inner")
                    throw TestError()
                }
            } catch is TestError {
                // 内层已 ROLLBACK TO SAVEPOINT；外层继续。
            }
            // 同一事务内的 read 走同一连接：看得到外层未提交行，看不到内层已回滚行。
            #expect(try database.read { try scalarInt($0, "SELECT COUNT(*) FROM sessions") } == 1)
            try insertSession(outer, id: "outer-2")
        }

        // 嵌套成功路径：内外层都提交。
        try database.write { outer in
            try insertSession(outer, id: "nested-outer")
            try database.write { inner in try insertSession(inner, id: "nested-inner") }
        }

        let ids = try database.read { db in
            try db.prepare("SELECT id FROM sessions ORDER BY id").query([]).compactMap { $0[0].textValue }
        }
        #expect(ids == ["nested-inner", "nested-outer", "outer", "outer-2"])
    }

    @Test("close：read/write/checkpoint/async 稳定抛 .closed，close 幂等")
    func closedDatabaseRejectsAllScopes() async throws {
        let database = try Database.open(at: ":memory:")
        try database.write { try insertSession($0, id: "s-1") }

        database.close()
        database.close() // 幂等：不得崩溃/重复释放
        #expect(database.isClosed)

        #expect(capturedError { _ = try database.read { _ in 1 } }?.kind == .closed)
        #expect(capturedError { _ = try database.write { _ in 1 } }?.kind == .closed)
        #expect(capturedError { try database.checkpoint() }?.kind == .closed)

        do {
            _ = try await database.async { _ in 1 }
            Issue.record("close 之后 async 必须抛错")
        } catch let error as DatabaseError {
            #expect(error.kind == .closed)
        } catch {
            Issue.record("close 之后 async 必须抛 DatabaseError.closed，实际 \(error)")
        }
    }

    @Test("async：串行队列上返回值/错误透传，并发调用不互相踩事务")
    func asyncExecutorPropagatesAndSerializes() async throws {
        let database = try Database.open(at: ":memory:")
        defer { database.close() }

        let value = try await database.async { db in
            try insertSession(db, id: "async-1")
            return try scalarInt(db, "SELECT COUNT(*) FROM sessions")
        }
        #expect(value == 1)

        do {
            _ = try await database.async { _ in throw TestError() }
            Issue.record("async 必须透传 body 抛出的错误")
        } catch is TestError {
            // 原样透传，不得包装成 .sql。
        }

        // 并发提交 8 个写任务：串行执行器保证每次 write 落在同一连接的事务边界内。
        let results = try await withThrowingTaskGroup(of: Int.self) { group -> [Int] in
            for index in 0..<8 {
                group.addTask {
                    try await database.async { db in
                        try insertSession(db, id: "async-concurrent-\(index)")
                        return index
                    }
                }
            }
            var collected: [Int] = []
            for try await result in group { collected.append(result) }
            return collected
        }
        #expect(Set(results) == Set(0..<8))
        #expect(try database.read { try scalarInt($0, "SELECT COUNT(*) FROM sessions") } == 9)
    }

    @Test("DatabaseError：SQLite 码/errmsg 最小映射，未知错误归 .sql")
    func databaseErrorMappingIsMinimal() {
        #expect(DatabaseError(dbError: .message("database is locked")).kind == .busy)
        #expect(DatabaseError(dbError: .message("UNIQUE constraint failed: sessions.id")).kind == .constraint)
        #expect(DatabaseError(dbError: .message("disk I/O error")).kind == .io)
        #expect(DatabaseError(dbError: .message("database disk image is malformed")).kind == .corrupt)
        #expect(DatabaseError(dbError: .message("数据库已关闭")).kind == .closed)
        #expect(DatabaseError(dbError: .message("SQL 编译失败: no such table: sessions")).kind == .schema)
        #expect(DatabaseError(dbError: .message("some completely unknown failure")).kind == .sql)

        // 结果码优先（19=SQLITE_CONSTRAINT、5=SQLITE_BUSY、11=SQLITE_CORRUPT、9=SQLITE_INTERRUPT）。
        #expect(DatabaseError(sqliteCode: 19, message: "opaque").kind == .constraint)
        #expect(DatabaseError(sqliteCode: 5, message: "opaque").kind == .busy)
        #expect(DatabaseError(sqliteCode: 11, message: "opaque").kind == .corrupt)
        #expect(DatabaseError(sqliteCode: 9, message: "opaque").kind == .interrupted)
        #expect(DatabaseError.map(TestError()).kind == .sql)
    }
}
