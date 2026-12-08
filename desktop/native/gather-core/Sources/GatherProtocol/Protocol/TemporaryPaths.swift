// desktop/native/gather-core/Sources/GatherProtocol/Protocol/TemporaryPaths.swift
// 运行时临时根。默认是系统临时目录；测试督导（scripts/lib/test_ram.py）通过
// GATHER_TEMP_ROOT 指向一次性 APFS 内存卷，从而把 /var/folders 下的运行时写入
// （跨进程锁、导出钩子 stdout/stderr、打印预览等）也搬进卷。生产未设置时行为不变。
//
// 注意：不能只改 TMPDIR —— macOS Foundation 的 FileManager.default.temporaryDirectory
// 不读 TMPDIR（恒为 /var/folders/.../T），所以这里显式读环境变量。
import Foundation

public enum TemporaryPaths {
    /// 当前临时根（目录已存在由调用方/督导器保证）。
    ///
    /// 只接受绝对路径且目录真实存在；异常 env（相对路径/拼错/被删）回退系统临时目录，
    /// 避免把 replay 锁等运行时文件写进一个不存在的位置（跨进程互斥会静默失效）。
    public static func directory() -> URL {
        if let raw = ProcessInfo.processInfo.environment["GATHER_TEMP_ROOT"],
           !raw.isEmpty,
           raw.hasPrefix("/") {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: raw, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return URL(fileURLWithPath: raw, isDirectory: true)
            }
        }
        return FileManager.default.temporaryDirectory
    }
}
