import GatherProtocol

/// 在启动工作流之前，把备份中的状态与当前磁盘重新分开。
enum RestoredLibrary {
    static func prepare(_ database: Database) throws {
        try database.write { db in
            let now = nowISOString()
            try AnalysisJobRepo(connection: db).prepareAfterRestore(at: now)
            try DeliveryIntentRepo(connection: db).quarantineAfterRestore(at: now)
            // 将备份中的交付送入现有冲突裁决流程。磁盘内容仍来自恢复前。
            _ = try db.prepare("""
                UPDATE deliveries
                SET status = 'conflict', lease_owner = '', heartbeat_at = '',
                    error_message = 'RESTORE_REVIEW_REQUIRED', updated_at = ?
                WHERE status IN ('pending', 'writing', 'written', 'synced', 'failed')
                """).run([.text(now)])
            _ = try db.prepare("""
                UPDATE delivery_sessions SET confirmed_at = '' WHERE confirmed_at <> ''
                """).run([])
            _ = try db.prepare("""
                UPDATE sessions SET reload_acked_at = NULL WHERE reload_acked_at IS NOT NULL
                """).run([])
        }
    }
}
