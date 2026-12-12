// desktop/native/gather-core/Sources/GatherPersistence/Database/SchemaCurrent.swift
// 当前 schema 的 DDL 与结构基线（57 表 / 462 列 / 87 索引 / 84 外键，user_version=1）。
//
// 唯一真相源：DDL 字面量按表组拆在 Schema/SchemaCurrent+DDL*.swift，本文件按
// ddlCore → ddlDomain → ddlIndexes → addendumDDL → workbenchDDL → analysisArtifactsDDL 顺序拼接。addendumDDL 含
// triage_suggestions 与 face_cluster_constraints，文本逐字保留（索引 SQL 参与指纹）。
//
// 版本策略：只有当前版本可打开；V1/V2 迁移链已删除。旧版本库默认 fail closed；
// 显式 Options.resetPolicy 才把 db/-wal/-shm 一起改名为 <db>.incompatible-<ts>
// （最多 3 套）后重建：生产用 .renameOlderOnly（只归档比当前构建旧的库，未来版本
// 仍 fail closed），开发/测试用 .renameToIncompatible（任何不兼容库都归档）。
// 移动失败显式抛错，绝不吞错。
//
// 任何真实 schema 变更只改这一份 DDL，并同步 expected* 计数与 expectedShapeFingerprint；
// 加法升级仅接受已经发布的精确 v1 列形。
//
// 约束分层：CHECK 只兜「非法值」（状态字符串 / 布尔 / 数值区间）；状态转移
// 合法性由 Swift 状态机负责。时间戳为 ISO-8601 TEXT，布尔为 INTEGER 0/1，
// mtime 为 REAL 毫秒。
//
// 用户数据 FK 策略（docs/refactor-decisions.md D-025）：role_bindings.cluster_id 与
// person_photos.photo_id/session_id 用 RESTRICT；face_identity_feedback.person_id、
// face_clusters.matched_person_id、navigation_groups.lead_photo_id 用 SET NULL；
// 其余 CASCADE 只留给派生/已无锚点的数据，逐条理由见 DDL 内注释。
//
// CHECK 策略（D-027）：只收生产/测试实际写入且被登记的值 —— asset_members.binding_source
// 必须含 'auto_raw_jpeg'；photos.status 不收 WorkspaceStage 的 'indexed'。
public enum SchemaCurrent {
    /// 当前（唯一）库版本号（PRAGMA user_version）。
    public static let userVersion: Int = 1

    /// 重置版 schema（v1）之前发布过的历史 user_version：2…5。
    ///
    /// 版本号在「放弃兼容」时被重置回 1，而历史旧库写的是 2…5 —— 数值上比 1 大，
    /// 纯按数值比较会把真实旧库误判成「未来版本」而 fail closed（升级即打不开）。
    /// 这里显式列出旧构建写过的版本，让 SchemaInspector 按 oldVersion 归类，
    /// 从而被 .renameOlderOnly 归档重建。
    ///
    /// **一次性桥接**：只在 `userVersion == 1` 时生效。一旦把 userVersion bump 到 ≥2，
    /// 「数值更大却是旧库」的判定就会和新版本号相撞 —— 新构建写的 v2 与被废弃的旧 v2
    /// 无法用版本号区分，此时桥接必须失效：那些库改走 newerVersion → fail closed
    /// （宁可打不开，也绝不把更新构建的数据归档重建）。
    ///
    /// 维护约定：bump 之后不要再往这里加版本号；旧编号（2…5）已废弃。
    public static let legacyVersionsBridge: Set<Int> = [2, 3, 4, 5]

    /// 当前生效的「旧库」版本集合（v1 之后为空，见上）。
    public static var legacyVersions: Set<Int> {
        userVersion == 1 ? legacyVersionsBridge : []
    }

    /// 期望的表/列/索引/外键总数（与 createSQL 同源；任何 DDL 变更必须同步改）。
    ///
    /// user_version 只证明曾按该版本建库，不能证明列形完整；Database.open 同时校验
    /// 计数、关键列与指纹，形态不符按不兼容库处理。
    public static let expectedTableCount: Int = 57
    public static let expectedColumnCount: Int = 462
    public static let expectedExplicitIndexCount: Int = 87
    public static let expectedForeignKeyCount: Int = 84

    /// 发布过的 v1 列形。仅对此精确形状添加派生分析表，保留原目录与派生结果。
    static let preAnalysisArtifactsFingerprint =
        "5ed1f5f28aef50202215baa0491c32e018179ba6253217e4fbb56b7ab5007a01"

    static let preWritebackEvidenceFingerprint =
        "1e4179abdd980644f1f01918055fb54436ce3335f4b2dd2f775ba8fd8cd4f38c"

    static let writebackEvidenceDDL = """
        ALTER TABLE deliveries ADD COLUMN original_target_absent INTEGER NOT NULL
            DEFAULT 0 CHECK (original_target_absent IN (0, 1));
        """

    /// 关键表必须存在的列（子集）。缺失即视为旧库/损坏库；全量列形由指纹兜底。
    public static let requiredTableColumns: [String: Set<String>] = [
        "sessions": ["id", "status", "index_seq", "source_path"],
        "photos": [
            "id", "session_id", "filepath", "status", "asset_id", "asset_file_id",
            "archived_at",
        ],
        "person_photos": ["person_id", "photo_id", "session_id"],
        "role_bindings": ["cluster_id", "session_id", "role_name"],
        "deliveries": [
            "id", "xmp_path", "target_kind", "status", "revision", "base_fingerprint", "lease_owner",
            "original_target_absent",
        ],
        "delivery_items": ["delivery_id", "photo_id", "module", "status"],
        "similarity_cluster_meta": [
            "session_id", "param_threshold", "param_min_group_size", "grouping_mode",
            "member_count", "version", "incremental_updates", "updated_at",
            "algorithm_version", "input_signature", "state_digest",
        ],
        "triage_suggestions": [
            "photo_id", "session_id", "verdict", "score", "confidence",
            "reasons_json", "group_id", "policy_version", "input_fingerprint", "computed_at",
        ],
        "face_cluster_constraints": [
            "id", "session_id", "kind", "member_keys_json", "peer_keys_json", "created_at",
        ],
        "saved_searches": ["id", "name", "session_id", "criteria_json"],
        "collections": ["id", "session_id", "name", "sort_order"],
        "collection_items": ["collection_id", "photo_id", "position"],
        "photo_stacks": ["id", "session_id", "cover_photo_id"],
        "photo_stack_members": ["stack_id", "photo_id", "position"],
        "keywords": ["id", "path", "name", "parent_path", "usage_count"],
        "keyword_synonyms": ["keyword_path", "synonym"],
        "photo_keywords": ["photo_id", "keyword_path", "source"],
        "client_proof_feedback": [
            "id", "batch_id", "session_id", "photo_id", "pick_state", "rating", "comment",
        ],
        "triage_feedback": [
            "id", "photo_id", "session_id", "suggestion_verdict", "user_action", "acted_at",
        ],
        "photo_semantics": [
            "photo_id", "session_id", "labels_json", "feature", "model_version", "computed_at",
        ],
    ]

    /// 规范化列形指纹（表/列定义/外键/显式索引的 SHA-256）。
    ///
    /// 口径见 Database.readSchemaShape：canonical 文本排序后取 SHA-256。更新 DDL 后必须
    /// 同步更新本值（先让正确库的 open 报出实际指纹，再粘贴；不要用 DDL 自动计算，
    /// 否则旧库也能自证「当前」）。
    public static let expectedShapeFingerprint: String =
        "5bf674954ee986b86fc467aa600067c60323a214bcb453c0a4a3083e67fd4384"

    /// 列形期望的类型化视图：Database.open / BackupVerifier 共用同一份计数、关键列与指纹。
    /// 与上面四个 expected* 常量同源，禁止另写第二份。
    public static let shape = SchemaShapeExpectation(
        tableCount: expectedTableCount,
        columnCount: expectedColumnCount,
        explicitIndexCount: expectedExplicitIndexCount,
        foreignKeyCount: expectedForeignKeyCount,
        requiredColumns: requiredTableColumns,
        fingerprint: expectedShapeFingerprint
    )

    /// 建库 DDL 主体（单次 exec 执行；含 PRAGMA foreign_keys，不含 user_version）。
    ///
    /// createSQL = ddl + PRAGMA user_version = 1；DDL 字面量按表组维护。
    ///
    /// final-cleanup 纯拆分：DDL 字面量按表组存放在 Schema/SchemaCurrent+DDL*.swift，
    /// 本常量按 ddlCore → ddlDomain → ddlIndexes 的顺序拼接；片段之间的分隔换行
    /// 与下一片段开头的空行都属于原 DDL 字节序，顺序/分隔符不得改动。
    /// 当前 schema 的增量表/索引（triage_suggestions / face_cluster_constraints）。
    /// 文本逐字保留：索引 SQL 会进入列形指纹，改写一个字符都会让既有库判形态不符。
    public static let addendumDDL: String = """
    CREATE TABLE IF NOT EXISTS triage_suggestions (
      photo_id TEXT PRIMARY KEY REFERENCES photos(id) ON DELETE CASCADE,
      session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      verdict TEXT NOT NULL CHECK (verdict IN ('keep','reject','review')),
      score REAL NOT NULL DEFAULT 0,
      confidence REAL NOT NULL DEFAULT 0 CHECK (confidence BETWEEN 0 AND 1),
      reasons_json TEXT NOT NULL DEFAULT '[]',
      group_id TEXT,
      policy_version TEXT NOT NULL DEFAULT '',
      input_fingerprint TEXT NOT NULL DEFAULT '',
      computed_at TEXT NOT NULL
    );

    CREATE INDEX IF NOT EXISTS idx_triage_session_verdict
      ON triage_suggestions(session_id, verdict, confidence);

    CREATE INDEX IF NOT EXISTS idx_triage_session_confidence
      ON triage_suggestions(session_id, confidence);

    CREATE TABLE IF NOT EXISTS face_cluster_constraints (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      kind TEXT NOT NULL CHECK (kind IN ('separate','together')),
      member_keys_json TEXT NOT NULL DEFAULT '[]',
      peer_keys_json TEXT NOT NULL DEFAULT '[]',
      created_at TEXT NOT NULL
    );

    CREATE INDEX IF NOT EXISTS idx_face_cluster_constraints_session
      ON face_cluster_constraints(session_id, kind);
    """

    static let analysisArtifactsDDL = """
    CREATE TABLE IF NOT EXISTS similarity_hash_artifacts (
      photo_id TEXT NOT NULL REFERENCES photos(id) ON DELETE CASCADE,
      profile TEXT NOT NULL,
      asset_file_id TEXT REFERENCES asset_files(id) ON DELETE CASCADE,
      hash_hex TEXT NOT NULL,
      file_size INTEGER NOT NULL,
      file_mtime_ms REAL NOT NULL,
      PRIMARY KEY (photo_id, profile)
    ) WITHOUT ROWID;

    CREATE INDEX IF NOT EXISTS idx_similarity_hash_artifacts_asset_file
      ON similarity_hash_artifacts(asset_file_id) WHERE asset_file_id IS NOT NULL;

    CREATE TABLE IF NOT EXISTS group_analysis_state (
      session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      kind TEXT NOT NULL CHECK (kind IN ('duplicates','navigation')),
      index_seq INTEGER NOT NULL CHECK (index_seq >= 0),
      fingerprint TEXT NOT NULL,
      PRIMARY KEY (session_id, kind)
    ) WITHOUT ROWID;
    """

    public static let ddl: String =
        ddlCore + "\n" + ddlDomain + "\n" + ddlIndexes + "\n" + addendumDDL + "\n"
            + workbenchDDL + "\n" + analysisArtifactsDDL

    /// 唯一建库 SQL：当前 DDL + user_version = 1。
    public static let createSQL: String = ddl + "\nPRAGMA user_version = 1;\n"
}
