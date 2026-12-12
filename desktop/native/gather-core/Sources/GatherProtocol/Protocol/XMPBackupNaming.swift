import Foundation

/// 侧车与 JPEG 备份共用的命名、校验和路径迁移规则。
public enum XMPBackupNaming {
    public static let marker = ".gather-backup-"
    public static let controlledMarkers = [marker, ".gather-header-"]

    /// 只识别最后一段扩展名，避免把文件名或目录名含标记的原片当成备份。
    /// 已登记的历史记录允许短后缀，孤儿清理另行要求写入器生成的 UUID。
    package static func source(of name: String) -> (base: String, suffix: String)? {
        guard let dot = name.lastIndex(of: ".") else { return nil }
        let tail = name[dot...]
        guard tail.utf8.count > marker.utf8.count else { return nil }
        let lower = tail.lowercased()
        guard let tag = controlledMarkers.first(where: lower.hasPrefix), tail.count > tag.count,
              !name.contains("/"), !name.contains("\0") else { return nil }
        let base = String(name[..<dot])
        let valid = tag == marker ? base.lowercased().hasSuffix(".xmp") : MetadataTargetPolicy.isJPEG(base)
        guard valid else { return nil }
        return (base, String(tail.dropFirst(tag.count)))
    }

    public static func isControlledName(_ path: String) -> Bool {
        source(of: (path as NSString).lastPathComponent) != nil
    }

    public static func make(xmpPath: String, suffix: String) -> String {
        xmpPath + marker + suffix
    }

    /// 先按盘上的文件名切后缀，再比较规范化的基名。NFD 与 NFC 的 UTF-16 长度可能不同。
    public static func suffix(ofBackupFile name: String, forXMPPath xmpPath: String) -> String? {
        guard let candidate = source(of: name), candidate.base.lowercased().hasSuffix(".xmp"),
              fold(candidate.base) == fold((xmpPath as NSString).lastPathComponent) else { return nil }
        return candidate.suffix
    }

    /// 只有旧 XMP 同目录的受控备份随文件迁移。
    public static func relocated(backupPath: String, oldXMPPath: String, newXMPPath: String) -> String {
        guard !backupPath.isEmpty else { return backupPath }
        let backupDir = (backupPath as NSString).deletingLastPathComponent
        let oldDir = (oldXMPPath as NSString).deletingLastPathComponent
        guard fold(backupDir) == fold(oldDir) else { return backupPath }
        guard let suffix = suffix(
            ofBackupFile: (backupPath as NSString).lastPathComponent, forXMPPath: oldXMPPath)
        else { return backupPath }
        return make(xmpPath: newXMPPath, suffix: suffix)
    }

    public static func fold(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.lowercased()
    }
}
