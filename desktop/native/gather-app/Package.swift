// swift-tools-version: 6.2
// Gather 原生宿主 app。
//
// Cut 3 / 3b-2+3 拆分、3b-6 收口：从单 target 拆成 GatherUI（页面/视图模型，
// 只依赖 GatherProtocol）+ GatherHost（组合根/Live API/启动装配，依赖 core 各层）
// + GatherApp（只剩 @main 与 Scene 的可执行）。过渡伞 GatherCore 已删除，app 包
// 只依赖 core 的分层 product；依赖方向严格单向：
//
//   GatherApp → GatherHost → GatherUI → GatherProtocol
//                    ↘ GatherPersistence / GatherAnalysis / GatherApplication /
//                      GatherDelivery / GatherMetadataIO → GatherProtocol
//
// （GatherMetadataIO 是 #1 从 GatherHost 抽出的写盘实现；GatherPreviewData 是 #13
//   从 GatherUI 拆出的 DEBUG-only 预览数据。）
//
// GatherUI **不得** import GatherPersistence / GatherApplication / GatherAnalysis /
// GatherHost：跨域能力一律经 GatherProtocol 的 API 协议或 GatherUI 内的端口
// 协议注入（编译期由 build.sh / CI 的 --explicit-target-dependency-import-check
// error 守住）。Info.plist 在 GatherUI/Support（由 build.sh 拷入 app bundle），
// 本地化表在 GatherUI/Resources（gather-app_GatherUI.bundle）。
import PackageDescription
import Foundation

// Swift 6 语言模式：与 gather-core 一致（tools 6.0 + 显式 language mode），
// 使并发诊断在 app 与 core 之间保持同一严格度。
let swift6Settings: [SwiftSetting] = [.swiftLanguageMode(.v6)]

/// 部署目标：只支持 macOS 26+（2026-10-29；也是 Liquid Glass 起效的最低系统）。
let macOSDeploymentTarget = "26.0"

/// 默认 SDK 版本 = 部署目标 26.0：manifest 不探测 SDK（求值是纯声明、
/// 无外部进程），直接 `swift build/test` 时 Mach-O 的 LC_BUILD_VERSION.sdk
/// 记 26.0 即满足 Liquid Glass 的 linked-on-or-after 判定；真实 SDK 版本由
/// `desktop/native/build.sh` 探测后 export，CI 也显式注入。
///
/// **WP7：manifest 求值是纯声明、无外部进程**；值只来自环境变量
/// `GATHER_SDK_VERSION` 或这个常量。
let defaultSDKVersion = macOSDeploymentTarget

/// 真实 SDK 版本，写进 Mach-O 的 LC_BUILD_VERSION.sdk。
///
/// **为什么需要显式传**：SwiftPM 用 -target arm64-apple-macosx26.0 驱动编译，
/// Swift driver 于是把 -platform_version macos 26.0 26.0 交给 ld —— 二进制里
/// 记下的「SDK 版本」其实是**部署目标**，不是真实 SDK。
///
/// 从 macOS 26 起 AppKit 用这个字段做 linked-on-or-after 判定：
/// 记成 sdk <26 的 app 会被**强制渲染旧外观**（矩形按钮、不透明侧栏、
/// 旧窗口圆角、Toolbar 不进玻璃），Liquid Glass 一个都拿不到 ——
/// 哪怕链接的是 MacOSX27.0.sdk、运行在 macOS 27 上。
///
/// 这里显式补上，等同 Xcode 工程自动生成的
/// -platform_version macos <部署目标> <SDK 版本>。开发时可覆盖：
/// `GATHER_SDK_VERSION=27.0 swift build`。
let designSDKVersion: String = {
    let raw = ProcessInfo.processInfo.environment["GATHER_SDK_VERSION"]?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return raw.isEmpty ? defaultSDKVersion : raw
}()

/// 每个参数都要 -Xlinker 前缀：SwiftPM 经 swiftc 链接，
/// -platform_version 是 ld 的参数，swiftc 自己不认（会报
/// unknown argument: '-platform_version'）。
let liquidGlassLinkerSettings: [LinkerSetting] = [
    .unsafeFlags([
        "-Xlinker", "-platform_version",
        "-Xlinker", "macos",
        "-Xlinker", macOSDeploymentTarget,
        "-Xlinker", designSDKVersion,
    ]),
]

let package = Package(
    name: "gather-app",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v26),
    ],
    products: [
        .executable(name: "gather-app", targets: ["GatherApp"]),
    ],
    dependencies: [
        .package(path: "../gather-core"),
    ],
    targets: [
        // DEBUG-only 预览数据与 API 替身（#13）：从 GatherUI 拆出，让 1.5k 行
        // 预览脚手架不再属于生产 UI 模块。只依赖 GatherProtocol（不能依赖 GatherUI：
        // 预览数据 → UI 会成环）。整目录被 #if DEBUG 包裹，Release 下是空模块。
        .target(
            name: "GatherPreviewData",
            dependencies: [
                .product(name: "GatherProtocol", package: "gather-core"),
            ],
            path: "Sources/GatherPreviewData",
            swiftSettings: swift6Settings
        ),
        // 页面层：SwiftUI 视图 + 视图模型 + 本地化资源。
        // 只依赖 GatherProtocol（+ DEBUG 预览数据）；资源 bundle 名为 gather-app_GatherUI.bundle。
        .target(
            name: "GatherUI",
            dependencies: [
                .product(name: "GatherProtocol", package: "gather-core"),
                "GatherPreviewData",
            ],
            path: "Sources/GatherUI",
            exclude: ["Support/Info.plist", "DesignSystem/README.md", "Interaction/README.md"],
            resources: [
                // en.lproj / zh-Hans.lproj（Localizable.strings）。
                .process("Resources"),
            ],
            swiftSettings: swift6Settings
        ),
        // 宿主编排层：AppBootstrap / AppComposition / Live API / RootView / C1 桥。
        // 可 import core 各层（含 MetadataIO），并向上只暴露给 GatherApp（同包内 package）。
        .target(
            name: "GatherHost",
            dependencies: [
                "GatherUI",
                .product(name: "GatherProtocol", package: "gather-core"),
                .product(name: "GatherPersistence", package: "gather-core"),
                .product(name: "GatherAnalysis", package: "gather-core"),
                .product(name: "GatherDelivery", package: "gather-core"),
                .product(name: "GatherApplication", package: "gather-core"),
                // #1：元数据写盘（XMP/JPEG/IPTC）已搬到 core，宿主只装配。
                .product(name: "GatherMetadataIO", package: "gather-core"),
            ],
            path: "Sources/GatherHost",
            swiftSettings: swift6Settings
        ),
        // 可执行：@main + Scene/WindowGroup/Settings/Commands。
        // Liquid Glass 的 linker flags 只对最终可执行生效。
        .executableTarget(
            name: "GatherApp",
            dependencies: ["GatherHost", "GatherUI"],
            path: "Sources/GatherApp",
            swiftSettings: swift6Settings,
            linkerSettings: liquidGlassLinkerSettings
        ),
        .testTarget(
            name: "GatherAppTests",
            dependencies: [
                "GatherUI", "GatherHost",
                .product(name: "GatherProtocol", package: "gather-core"),
                .product(name: "GatherPersistence", package: "gather-core"),
                .product(name: "GatherAnalysis", package: "gather-core"),
                .product(name: "GatherDelivery", package: "gather-core"),
                .product(name: "GatherApplication", package: "gather-core"),
                // WP7：复用 core 的测试夹具（makeTestDB / AsyncGate / LockedBox），
                // 不再在 app 侧复制。product 只链接进测试，不进 app 运行时。
                // 评审补：GatherMetadataIO 的测试已全部迁回 core，app 测试不再 import 它，
                // 这条 product 依赖是死的——删掉，避免依赖声明与 import 不一致。
                .product(name: "GatherTestSupport", package: "gather-core"),
            ],
            swiftSettings: swift6Settings
        ),
    ]
)

// CI 的 build 和 test 使用同一组 Swift 编译参数，复用已构建的模块。
// 用 SwiftPM 原生设置限定到非测试 target，避免全局 -Xswiftc 也提升测试诊断。
if ProcessInfo.processInfo.environment["GATHER_STRICT_SOURCES"] == "1" {
    for target in package.targets where target.type != .test {
        target.swiftSettings = (target.swiftSettings ?? []) + [.treatAllWarnings(as: .error)]
    }
}
