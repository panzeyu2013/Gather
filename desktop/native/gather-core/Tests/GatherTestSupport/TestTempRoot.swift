// desktop/native/gather-core/Tests/GatherTestSupport/TestTempRoot.swift
// 测试临时根：macOS Foundation 的 FileManager.default.temporaryDirectory /
// NSTemporaryDirectory() 不读 TMPDIR（恒为 /var/folders/.../T），所以内存卷督导
// 注入 GATHER_TEMP_ROOT（经 GatherProtocol.TemporaryPaths 读取），测试侧统一走这里
// 才能把临时写入也搬进卷。未设置（GATHER_TEST_RAM=0 / 直接跑单文件）时回退系统
// 临时目录，行为与旧版一致。
import Foundation
import GatherProtocol

/// 测试临时根（目录已存在由调用方/督导器保证；未设置环境变量时回退系统临时目录）。
public func testTempRoot() -> URL {
    TemporaryPaths.directory()
}

/// 需要 String 路径的旧调用点（如 NSTemporaryDirectory() 的替换）。
public func testTempPath() -> String {
    testTempRoot().path
}
