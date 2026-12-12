// 挑片视图模型共享夹具。每次调用创建独立端口，仅注入用例需要观察的替身。
import GatherProtocol
@testable import GatherUI
@testable import GatherHost

@MainActor
func makeCullingTestModel(
    sessionId: String = "s1",
    culling: B8CullingAPIStub = B8CullingAPIStub(),
    navigation: B8NavigationAPIStub = B8NavigationAPIStub(),
    metadata: B6bMetadataAPIStub = B6bMetadataAPIStub()
) -> CullingViewModel {
    CullingViewModel(
        sessionId: sessionId, culling: culling, navigation: navigation, metadata: metadata,
        jobs: B5bJobAPIStub(), quality: B5bQualityAPIStub(), captureOne: CaptureOneBridge())
}
