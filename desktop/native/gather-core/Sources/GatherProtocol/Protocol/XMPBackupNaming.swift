import Foundation

/// 侧车与 JPEG 备份共用的命名、校验和路径迁移规则。
package enum XMPBackupNaming {
    package static let marker = ".gather-backup-"
    private static let headerMarker = ".gather-header-"
    package static let controlledMarkers = [marker, headerMarker]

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

    package static func isControlledName(_ path: String) -> Bool { source(of: TSPath.basename(path)) != nil }

    package static func make(xmpPath: String, suffix: String) -> String {
        xmpPath + marker + suffix
    }

    /// 先按盘上的文件名切后缀，再比较规范化的基名。NFD 与 NFC 的 UTF-16 长度可能不同。
    package static func suffix(ofBackupFile name: String, forXMPPath xmpPath: String) -> String? {
        guard let candidate = source(of: name), candidate.base.lowercased().hasSuffix(".xmp"),
              fold(candidate.base) == fold((xmpPath as NSString).lastPathComponent) else { return nil }
        return candidate.suffix
    }

    /// 内嵌交付的键是 JPEG 自身。只迁移同目录、同载体且类型对应的备份。
    package static func relocated(backupPath: String, oldXMPPath: String, newXMPPath: String) -> String {
        guard !backupPath.isEmpty else { return backupPath }
        guard fold(TSPath.dirname(backupPath)) == fold(TSPath.dirname(oldXMPPath)),
              let candidate = source(of: TSPath.basename(backupPath)),
              fold(candidate.base) == fold(TSPath.basename(oldXMPPath)) else { return backupPath }
        if MetadataTargetPolicy.isJPEG(candidate.base) {
            guard MetadataTargetPolicy.isJPEG(newXMPPath) else { return backupPath }
            return newXMPPath + headerMarker + candidate.suffix
        }
        return make(xmpPath: newXMPPath, suffix: candidate.suffix)
    }

    package static func fold(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.lowercased()
    }
}
