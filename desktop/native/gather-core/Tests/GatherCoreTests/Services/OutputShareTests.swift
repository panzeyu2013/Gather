// desktop/native/gather-core/Tests/GatherCoreTests/Services/OutputShareTests.swift
// Wave3 / task-17：交付分享（S3 兼容传输 + 口令/到期）的纯逻辑与传输分派测试。
//
// 全部离线：SigV4 固定向量 / PBKDF2 固定向量 / 假 HTTP 传输；
// 不连真实网络、不依赖 Keychain（凭据在测试里直接注入）。

import Foundation
import Testing
import GatherProtocol
import GatherTestSupport
@testable import GatherApplication

// MARK: - 假传输

private actor FakeS3Transport: S3HTTPTransport {
    private(set) var requests: [S3HTTPRequest] = []
    private var responses: [Result<S3HTTPResponse, Error>]

    init(_ responses: [Result<S3HTTPResponse, Error>] = []) {
        self.responses = responses
    }

    func send(_ request: S3HTTPRequest) async throws -> S3HTTPResponse {
        requests.append(request)
        guard !responses.isEmpty else { return S3HTTPResponse(status: 200) }
        switch responses.removeFirst() {
        case .success(let response): return response
        case .failure(let error): throw error
        }
    }
}

private actor FakeWebDAVTransport: WebDAVTransport {
    private(set) var requests: [WebDAVRequest] = []
    private var responses: [Result<WebDAVResponse, Error>]

    init(_ responses: [Result<WebDAVResponse, Error>] = []) {
        self.responses = responses
    }

    func send(_ request: WebDAVRequest) async throws -> WebDAVResponse {
        requests.append(request)
        guard !responses.isEmpty else { return WebDAVResponse(status: 200) }
        switch responses.removeFirst() {
        case .success(let response): return response
        case .failure(let error): throw error
        }
    }
}

/// Wave5：WebDAV HEAD 差分探针（假实现，返回预设元信息；不触网）。
private actor FakeWebDAVProbe: WebDAVRemoteProbe {
    private(set) var urls: [URL] = []
    private var responses: [WebDAVRemoteMetadata]

    init(_ responses: [WebDAVRemoteMetadata] = []) {
        self.responses = responses
    }

    func head(url: URL, headers: [String: String]) async throws -> WebDAVRemoteMetadata {
        urls.append(url)
        guard !responses.isEmpty else { return WebDAVRemoteMetadata(status: 200) }
        return responses.removeFirst()
    }
}

/// 通道分派用的记录型传输（actor 天然 Sendable，不用 @unchecked）。
private actor RecordingShareTransport: OutputShareTransport {
    private(set) var requests: [OutputSharePublishRequest] = []

    func publish(
        _ request: OutputSharePublishRequest,
        onProgress: (@Sendable (Int, Int) -> Void)?
    ) async throws -> OutputSharePublishResult {
        requests.append(request)
        return OutputSharePublishResult(
            uploaded: 1, failed: [], remoteRoot: "fake", abortedOnAuth: false)
    }
}

// MARK: - 测试

@Suite("Wave3 交付分享（S3 传输 / 口令 / 到期）")
struct OutputShareTests {
    private func makeTree() throws -> String {
        let root = testTempRoot()
            .appendingPathComponent("gather-share-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("thumbs"), withIntermediateDirectories: true)
        try Data("index".utf8).write(to: root.appendingPathComponent("index.html"))
        try Data("thumb".utf8).write(to: root.appendingPathComponent("thumbs/0001.jpg"))
        return root.path
    }

    private func futureExpiry() -> String {
        OutputShareManifest.iso8601Now(Date().addingTimeInterval(7 * 24 * 3600))
    }

    // MARK: 口令哈希 / 校验（PBKDF2-HMAC-SHA256）

    @Test("PBKDF2-HMAC-SHA256：RFC 8018 固定向量 + 错误口令被拒")
    func pbkdf2VectorsAndVerify() throws {
        let salt = Data("salt".utf8)
        let one = OutputSharePassword.pbkdf2SHA256(
            password: "password", salt: salt, iterations: 1)
        #expect(OutputSharePassword.hex(one)
                == "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
        let two = OutputSharePassword.pbkdf2SHA256(
            password: "password", salt: salt, iterations: 2)
        #expect(OutputSharePassword.hex(two)
                == "ae4d0c95af6b46d32d0adff928f06dd02a303f8ef3c251dfd6e2d85a95474c43")

        // 默认 100k 由 share.json 值断言端到端覆盖（S3 发布用例）；本表派生/校验用 1k 次
        // （向量正确性已由上面 1/2 次覆盖），避免重复付 2×100k 的 CPU。
        #expect(OutputSharePassword.defaultIterations == 100_000)
        let derived = OutputSharePassword.derive(password: "wedding-2026", iterations: 1_000)
        #expect(derived.algorithm == "pbkdf2-sha256")
        #expect(derived.saltHex.count == 32)
        #expect(derived.hashHex.count == 64)
        #expect(derived.iterations == 1_000)
        #expect(OutputSharePassword.verify(password: "wedding-2026", derived: derived))
        #expect(!OutputSharePassword.verify(password: "wedding-2027", derived: derived))
        // 盐/哈希的 hex 解析必须拒绝奇数长度与非法字符。
        #expect(OutputSharePassword.data(fromHex: "abc") == nil)
        #expect(OutputSharePassword.data(fromHex: "zz") == nil)
    }

    // MARK: 分享参数强校验

    @Test("到期边界：到期必须晚于现在；格式非法单独报")
    func expiryValidationBoundaries() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let future = OutputShareOptions(
            expiresAt: formatter.string(from: now.addingTimeInterval(1)))
        #expect(future.validationIssue(now: now) == nil)
        let exact = OutputShareOptions(expiresAt: formatter.string(from: now))
        #expect(exact.validationIssue(now: now) == .expiresAtInPast)
        let past = OutputShareOptions(
            expiresAt: formatter.string(from: now.addingTimeInterval(-60)))
        #expect(past.validationIssue(now: now) == .expiresAtInPast)
        let invalid = OutputShareOptions(expiresAt: "2026-13-01")
        #expect(invalid.validationIssue(now: now) == .expiresAtInvalid)
        let empty = OutputShareOptions(expiresAt: "   ")
        #expect(empty.validationIssue(now: now) == nil)
    }

    @Test("口令长度 4-128；远端目录拒绝绝对路径/穿越/空段")
    func passwordAndSubfolderValidation() {
        #expect(OutputShareOptions(password: "abc").validationIssue() == .passwordLengthInvalid)
        #expect(OutputShareOptions(password: String(repeating: "a", count: 129))
            .validationIssue() == .passwordLengthInvalid)
        #expect(OutputShareOptions(password: "abcd").validationIssue() == nil)
        #expect(OutputShareOptions(remoteSubfolder: "/abs").validationIssue()
            == .remoteSubfolderInvalid)
        #expect(OutputShareOptions(remoteSubfolder: "a/../b").validationIssue()
            == .remoteSubfolderInvalid)
        #expect(OutputShareOptions(remoteSubfolder: "a//b").validationIssue()
            == .remoteSubfolderInvalid)
        #expect(OutputShareOptions(remoteSubfolder: "client/wedding").validationIssue() == nil)
    }

    // MARK: S3 SigV4 纯逻辑

    @Test("SigV4：空载荷哈希 / 签名密钥链 / AWS 文档完整签名向量 / Authorization 头格式")
    func sigV4Vectors() {
        #expect(S3SigV4.sha256Hex(Data())
                == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        // 签名密钥派生（独立参考实现计算：HMAC 链 kSecret→kDate→kRegion→kService→kSigning）。
        let key = S3SigV4.signingKey(
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            date: "20130524", region: "us-east-1", service: "s3")
        // 期望值是签名密钥本身的十六进制（不是它的 sha256）：
        // HMAC 链 kSecret→kDate→kRegion→kService→kSigning 的终值。
        let signingKeyHex = key.map { String(format: "%02x", $0) }.joined()
        #expect(signingKeyHex
                == "dbb893acc010964918f1fd433add87c70e8b0db6be30c1fbeafefa5ec6ba8378")

        let headers = [
            "host": "examplebucket.s3.amazonaws.com",
            "x-amz-content-sha256": S3SigV4.sha256Hex(Data()),
            "x-amz-date": "20261111T000000Z",
        ]
        let scope = S3SigV4.scope(date: "20261111", region: "us-east-1")
        let signature = S3SigV4.signature(
            secretAccessKey: "secret", date: "20261111", region: "us-east-1",
            timestamp: "20261111T000000Z", method: "PUT",
            canonicalURI: "/test.txt", headers: headers,
            payloadHash: S3SigV4.sha256Hex(Data()))
        #expect(signature.count == 64)
        #expect(signature.allSatisfy { $0.isHexDigit })
        let header = S3SigV4.authorizationHeader(
            accessKeyID: "AKIAIOSFODNN7EXAMPLE", scope: scope, signature: signature)
        #expect(header == "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/"
                + "20261111/us-east-1/s3/aws4_request, SignedHeaders="
                + "host;x-amz-content-sha256;x-amz-date, Signature=" + signature)
        // AWS 文档 "Example: GET Object" 完整固定向量（host/range/x-amz-* 参与签名）。
        let awsHeaders = [
            "host": "examplebucket.s3.amazonaws.com",
            "range": "bytes=0-9",
            "x-amz-content-sha256": S3SigV4.sha256Hex(Data()),
            "x-amz-date": "20130524T000000Z",
        ]
        let awsSignature = S3SigV4.signature(
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            date: "20130524", region: "us-east-1",
            timestamp: "20130524T000000Z", method: "GET",
            canonicalURI: "/test.txt", headers: awsHeaders,
            signedHeaders: ["host", "range", "x-amz-content-sha256", "x-amz-date"],
            payloadHash: S3SigV4.sha256Hex(Data()))
        #expect(awsSignature
                == "f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")

        // 同一输入稳定，换载荷/密钥必须变。
        let sameAgain = S3SigV4.signature(
            secretAccessKey: "secret", date: "20261111", region: "us-east-1",
            timestamp: "20261111T000000Z", method: "PUT",
            canonicalURI: "/test.txt", headers: headers,
            payloadHash: S3SigV4.sha256Hex(Data()))
        #expect(sameAgain == signature)
        let different = S3SigV4.signature(
            secretAccessKey: "secret", date: "20261111", region: "us-east-1",
            timestamp: "20261111T000000Z", method: "PUT",
            canonicalURI: "/test.txt", headers: headers,
            payloadHash: S3SigV4.sha256Hex(Data("x".utf8)))
        #expect(different != signature)
    }

    @Test("S3 寻址：显式 endpoint 走 path-style；空 endpoint 走 AWS 虚拟主机默认")
    func s3Addressing() throws {
        let explicit = try #require(S3ShareAddressing.address(
            baseURL: "https://minio.local:9000", bucket: "photos",
            region: "us-east-1", key: "client/wedding/0001.jpg"))
        #expect(explicit.url.absoluteString
                == "https://minio.local:9000/photos/client/wedding/0001.jpg")
        #expect(explicit.host == "minio.local:9000")
        #expect(explicit.canonicalURI == "/photos/client/wedding/0001.jpg")
        #expect(explicit.endpoint == "https://minio.local:9000")

        let derived = try #require(S3ShareAddressing.address(
            baseURL: "", bucket: "photos", region: nil, key: "a b.jpg"))
        #expect(derived.url.absoluteString
                == "https://photos.s3.us-east-1.amazonaws.com/a%20b.jpg")
        #expect(derived.canonicalURI == "/a%20b.jpg")

        #expect(S3ShareAddressing.sanitizedKeyPrefix("/a//b/") == "a/b")
        #expect(S3ShareAddressing.sanitizedKeyPrefix("a/../b") == nil)
        #expect(S3ShareAddressing.sanitizedKeyPrefix("  ") == "")
        #expect(S3ShareAddressing.canonicalEndpoint(
            baseURL: "", bucket: "photos", region: nil)
                == "https://photos.s3.us-east-1.amazonaws.com")
    }

    // MARK: S3 发布

    @Test("S3 发布：先探针后 share.json/文件；Authorization/哈希头正确；manifest 不落明文口令")
    func s3PublishUploadsWithSignedRequests() async throws {
        let tree = try makeTree()
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        let transport = FakeS3Transport()
        let publisher = S3ShareTransport(transport: transport, sleep: { _ in })
        let share = OutputShareOptions(
            allowDownload: false, expiresAt: futureExpiry(),
            remoteSubfolder: "client/wedding", password: "wedding-pass")
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .s3, endpoint: "",
            accessKeyID: "AKIAIOSFODNN7EXAMPLE", secret: "TOP-SECRET-KEY",
            remoteFolder: "client/wedding", bucket: "photos", region: nil,
            includePrefixes: ["thumbs"], share: share)
        let result = try await publisher.publish(request, onProgress: nil)
        #expect(result.isSuccess)
        #expect(result.uploaded == 2, "share.json + thumbs/0001.jpg")

        let requests = await transport.requests
        let methods = requests.map(\.method)
        #expect(Array(methods.prefix(2)) == ["PUT", "DELETE"], "先发可写探针，再清理")
        let puts = requests.filter { $0.method == "PUT" }
        #expect(puts.count == 3, "探针 + share.json + 1 个文件")
        for put in puts {
            #expect(put.headers["Authorization"]?.hasPrefix("AWS4-HMAC-SHA256 Credential=")
                    == true)
            #expect(put.headers["x-amz-content-sha256"] != nil)
            #expect(put.headers["x-amz-date"] != nil)
            #expect(put.headers["host"] != nil)
        }
        let manifestPut = try #require(puts.first {
            $0.url.absoluteString.hasSuffix("/share.json")
        })
        let manifestText = try #require(
            manifestPut.body.flatMap { String(data: $0, encoding: .utf8) })
        #expect(manifestText.contains("\"passwordHash\""))
        #expect(manifestText.contains("\"passwordSalt\""))
        #expect(manifestText.contains("\"passwordIterations\""))
        // 默认 100k 的端到端值断言（派生本身走 1k 的表内单测，发布仍用生产默认）。
        #expect(manifestText.range(
            of: "\"passwordIterations\"\\s*:\\s*100000(?:[^0-9]|$)", options: .regularExpression) != nil,
            "share.json 必须写生产默认 iterations=100000")
        #expect(!manifestText.contains("wedding-pass"), "share.json 绝不能出现明文口令")
        #expect(!manifestText.contains("TOP-SECRET-KEY"), "share.json 绝不能出现 secret")
        #expect(manifestText.contains("client/wedding"))
        // 对象默认私有：不携带 ACL/public-read。
        for put in puts {
            #expect(put.headers["x-amz-acl"] == nil)
        }
    }

    @Test("S3 失败分类：403 立即中止为 auth；404 为 notFound；5xx 可重试")
    func s3FailureClassification() async throws {
        let tree = try makeTree()
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        // 探针 PUT/DELETE 成功 → share.json 成功 → 文件 PUT 返回 403。
        let authTransport = FakeS3Transport([
            .success(S3HTTPResponse(status: 201)),
            .success(S3HTTPResponse(status: 204)),
            .success(S3HTTPResponse(status: 200)),
            .success(S3HTTPResponse(status: 403)),
        ])
        let authPublisher = S3ShareTransport(transport: authTransport, sleep: { _ in })
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .s3, endpoint: "https://s3.example.com",
            accessKeyID: "AK", secret: "SK", remoteFolder: "p",
            bucket: "photos", region: "us-east-1",
            includePrefixes: ["thumbs"],
            share: OutputShareOptions(expiresAt: futureExpiry()))
        let authResult = try await authPublisher.publish(request, onProgress: nil)
        #expect(authResult.abortedOnAuth)
        #expect(authResult.failed.first?.category == .auth)

        // 探针返回 404 → 发布前中止，且分类为目标不存在。
        let notFoundTransport = FakeS3Transport([
            .success(S3HTTPResponse(status: 404)),
        ])
        let notFoundPublisher = S3ShareTransport(transport: notFoundTransport, sleep: { _ in })
        let notFoundResult = try await notFoundPublisher.publish(request, onProgress: nil)
        #expect(!notFoundResult.abortedOnAuth)
        #expect(notFoundResult.uploaded == 0)
        #expect(notFoundResult.failed.first?.category == .notFound)

        // 探针 503 → 503 → 201：按可重试语义成功。
        let retryTransport = FakeS3Transport([
            .success(S3HTTPResponse(status: 503)),
            .success(S3HTTPResponse(status: 201)),
            .success(S3HTTPResponse(status: 204)),
            .success(S3HTTPResponse(status: 200)),
            .success(S3HTTPResponse(status: 200)),
        ])
        let retryPublisher = S3ShareTransport(transport: retryTransport, sleep: { _ in })
        let retryResult = try await retryPublisher.publish(request, onProgress: nil)
        #expect(retryResult.isSuccess, "503 应重试而不是立刻失败")
        #expect(retryResult.uploaded == 2)
    }

    // MARK: 通道分派

    @Test("OutputSharePublisher：按 transport 分派；分享参数非法/缺 bucket 时拒绝")
    func publisherDispatchesAndValidates() async throws {
        let webdav = RecordingShareTransport()
        let s3 = RecordingShareTransport()
        let publisher = OutputSharePublisher(transports: [.webdav: webdav, .s3: s3])
        let request = OutputSharePublishRequest(
            localPath: "/tmp", transport: .s3, endpoint: "",
            accessKeyID: "AK", secret: "SK", remoteFolder: "p",
            bucket: "photos", region: nil, includePrefixes: ["thumbs"],
            share: OutputShareOptions(expiresAt: futureExpiry()))
        _ = try await publisher.publish(request, onProgress: nil)
        #expect(await s3.requests.count == 1)
        #expect(await webdav.requests.isEmpty)

        var pastRequest = request
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        pastRequest.share = OutputShareOptions(
            expiresAt: formatter.string(from: Date().addingTimeInterval(-3600)))
        do {
            _ = try await publisher.publish(pastRequest, onProgress: nil)
            Issue.record("过期时间必须被拒绝")
        } catch let error as GatherError {
            #expect(error.params["field"] == "share.expiresAt")
            #expect(error.params["reason"] == "expiresAtInPast")
        }

        var missingBucket = request
        missingBucket.bucket = "  "
        do {
            _ = try await publisher.publish(missingBucket, onProgress: nil)
            Issue.record("S3 缺 bucket 必须被拒绝")
        } catch let error as GatherError {
            #expect(error.params["field"] == "bucket")
        }
    }

    @Test("WebDAV 适配：失败原因映射到分类（401/403 = auth）")
    func webDAVAdapterMapsCategories() async throws {
        let tree = try makeTree()
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        // 探针 PUT 403：WebDAVPublisher 视为非认证中止 but failure reason "HTTP 403"。
        // 逐级 MKCOL 各一次（base / client / Wedding），随后探针 PUT 返回 403。
        let transport = FakeWebDAVTransport([
            .success(WebDAVResponse(status: 201)),
            .success(WebDAVResponse(status: 201)),
            .success(WebDAVResponse(status: 201)),
            .success(WebDAVResponse(status: 403)),
        ])
        let webdavPublisher = WebDAVPublisher(transport: transport, sleep: { _ in })
        let adapter = WebDAVShareTransport(publisher: webdavPublisher)
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .webdav,
            endpoint: "https://dav.example.com/dav/",
            accessKeyID: "alice", secret: "secret", remoteFolder: "client/Wedding",
            includePrefixes: ["thumbs"],
            share: OutputShareOptions(expiresAt: futureExpiry()))
        let result = try await adapter.publish(request, onProgress: nil)
        #expect(result.uploaded == 0)
        let failure = try #require(result.failed.first)
        #expect(failure.category == .auth, "reason: \(failure.reason)")
    }

    @Test("S3：share.json 写失败即中止，不再上传文件（Wave4a-C1 fail-closed）")
    func s3ShareManifestFailureAbortsUpload() async throws {
        let tree = try makeTree()
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        // 探针 PUT 201 → DELETE 204 → share.json 500（maxAttempts=2，重试一次后返回）。
        let transport = FakeS3Transport([
            .success(S3HTTPResponse(status: 201)),
            .success(S3HTTPResponse(status: 204)),
            .success(S3HTTPResponse(status: 500)),
            .success(S3HTTPResponse(status: 500)),
        ])
        let publisher = S3ShareTransport(
            transport: transport, maxAttempts: 2, sleep: { _ in })
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .s3, endpoint: "https://s3.example.com",
            accessKeyID: "AK", secret: "SK", remoteFolder: "p",
            bucket: "photos", region: "us-east-1",
            includePrefixes: ["thumbs"],
            share: OutputShareOptions(expiresAt: futureExpiry()))
        let result = try await publisher.publish(request, onProgress: nil)
        #expect(result.uploaded == 0)
        #expect(!result.abortedOnAuth)
        #expect(result.failed.contains { $0.path == "share.json" })
        let requests = await transport.requests
        #expect(requests.count == 4, "只应有探针 PUT/DELETE + share.json 两次重试")
        #expect(!requests.contains { $0.url.absoluteString.contains("/thumbs/") },
                "share.json 失败后不得上传任何文件")
        let puts = requests.filter { $0.method == "PUT" }
        #expect(puts.allSatisfy {
            $0.url.absoluteString.contains("share.json")
                || $0.url.absoluteString.contains(".gather-write-probe")
        }, "share.json 失败后不得出现任何成片/画廊 PUT")
    }

    @Test("S3 STS：session token 参与签名并作为 x-amz-security-token 上送（Wave4a-C4）")
    func s3SessionTokenParticipatesInSignature() async throws {
        let tree = try makeTree()
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        let transport = FakeS3Transport()
        let publisher = S3ShareTransport(transport: transport, sleep: { _ in })
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .s3, endpoint: "",
            accessKeyID: "AK", secret: "SK", remoteFolder: "p",
            bucket: "photos", region: "us-east-1",
            sessionToken: "TOKEN-XYZ",
            includePrefixes: ["thumbs"],
            share: OutputShareOptions(expiresAt: futureExpiry()))
        _ = try await publisher.publish(request, onProgress: nil)
        let puts = await transport.requests.filter { $0.method == "PUT" }
        #expect(!puts.isEmpty)
        for put in puts {
            #expect(put.headers["x-amz-security-token"] == "TOKEN-XYZ")
            let authorization = put.headers["Authorization"] ?? ""
            #expect(authorization.contains("x-amz-security-token"),
                    "SignedHeaders 必须包含 session token: \(authorization)")
        }
        // 固定输入下：带 token 的签名与不带 token 的签名不同（token 确实参与计算）。
        let headers = [
            "host": "photos.s3.us-east-1.amazonaws.com",
            "x-amz-content-sha256": S3SigV4.sha256Hex(Data()),
            "x-amz-date": "20261111T000000Z",
        ]
        var tokenHeaders = headers
        tokenHeaders["x-amz-security-token"] = "TOKEN-XYZ"
        let baseSignature = S3SigV4.signature(
            secretAccessKey: "SK", date: "20261111", region: "us-east-1",
            timestamp: "20261111T000000Z", method: "PUT",
            canonicalURI: "/p/share.json", headers: headers,
            payloadHash: S3SigV4.sha256Hex(Data()))
        let tokenSignature = S3SigV4.signature(
            secretAccessKey: "SK", date: "20261111", region: "us-east-1",
            timestamp: "20261111T000000Z", method: "PUT",
            canonicalURI: "/p/share.json", headers: tokenHeaders,
            signedHeaders: S3SigV4.signedHeaderNames + ["x-amz-security-token"],
            payloadHash: S3SigV4.sha256Hex(Data()))
        #expect(baseSignature != tokenSignature)
    }

    @Test("SigV4：canonical header 去首尾/折叠连续空白（Wave4a-C4 规范对齐）")
    func sigV4CanonicalHeaderWhitespace() {
        #expect(S3SigV4.canonicalHeaderValue("  a   b  ") == "a b")
        #expect(S3SigV4.canonicalHeaderValue("a\tb\nc") == "a b c")
        let cleanHost = "examplebucket.s3.amazonaws.com"
        let spacedHost = "  examplebucket.s3.amazonaws.com  "
        let payloadHash = S3SigV4.sha256Hex(Data())
        let cleanHeaders = [
            "host": cleanHost,
            "x-amz-content-sha256": payloadHash,
            "x-amz-date": "20261111T000000Z",
        ]
        var spacedHeaders = cleanHeaders
        spacedHeaders["host"] = spacedHost
        let cleanRequest = S3SigV4.canonicalRequest(
            method: "GET", canonicalURI: "/test.txt", headers: cleanHeaders,
            payloadHash: payloadHash)
        let spacedRequest = S3SigV4.canonicalRequest(
            method: "GET", canonicalURI: "/test.txt", headers: spacedHeaders,
            payloadHash: payloadHash)
        #expect(cleanRequest.contains("host:\(cleanHost)\n"))
        #expect(cleanRequest == spacedRequest, "首尾空白必须归一后再参与签名")
    }

    @Test("S3 显式 endpoint（path-style）：canonical URI 含 bucket/前缀，签名可复算（Wave4b）")
    func s3ExplicitEndpointSignatureRoundTrip() async throws {
        let tree = try makeTree()
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        let transport = FakeS3Transport()
        let publisher = S3ShareTransport(transport: transport, sleep: { _ in })
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .s3,
            endpoint: "https://minio.example.com:9000",
            accessKeyID: "AK", secret: "SK", remoteFolder: "client/wedding",
            bucket: "photos", region: "us-east-1",
            includePrefixes: ["thumbs"],
            share: OutputShareOptions(expiresAt: futureExpiry()))
        _ = try await publisher.publish(request, onProgress: nil)
        let requests = await transport.requests
        let puts = requests.filter { $0.method == "PUT" }
        #expect(!puts.isEmpty)
        for put in puts {
            #expect(put.url.absoluteString
                    .hasPrefix("https://minio.example.com:9000/photos/client/wedding/"))
            #expect(put.headers["host"] == "minio.example.com:9000")
            let authorization = try #require(put.headers["Authorization"])
            let timestamp = try #require(put.headers["x-amz-date"])
            let payloadHash = try #require(put.headers["x-amz-content-sha256"])
            let date = String(timestamp.prefix(8))
            let signature = S3SigV4.signature(
                secretAccessKey: "SK", date: date, region: "us-east-1",
                timestamp: timestamp, method: "PUT",
                canonicalURI: put.url.path, headers: put.headers,
                payloadHash: payloadHash)
            let expected = S3SigV4.authorizationHeader(
                accessKeyID: "AK",
                scope: S3SigV4.scope(date: date, region: "us-east-1"),
                signature: signature)
            #expect(authorization == expected,
                    "显式 endpoint 的签名必须可按实际请求复算：\(authorization)")
        }
    }

    @Test("S3 错误分类：非法 endpoint→INVALID 不重试；真实网络错误→NETWORK 不被吞（Wave4b）")
    func s3FailureClassificationKeepsNetworkErrors() async throws {
        let tree = try makeTree()
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        // 1) 非法 endpoint：配置错误（不重试，requests 保持 0）。
        let badTransport = FakeS3Transport()
        let badPublisher = S3ShareTransport(transport: badTransport, sleep: { _ in })
        let badRequest = OutputSharePublishRequest(
            localPath: tree, transport: .s3, endpoint: "ftp://bad-endpoint",
            accessKeyID: "AK", secret: "SK", remoteFolder: "p",
            bucket: "photos", region: "us-east-1",
            includePrefixes: ["thumbs"],
            share: OutputShareOptions(expiresAt: futureExpiry()))
        let badResult = try await badPublisher.publish(badRequest, onProgress: nil)
        let badFailure = try #require(badResult.failed.first)
        #expect(badFailure.reason.hasPrefix("INVALID:"), "reason: \(badFailure.reason)")
        #expect(badFailure.category == .validation)
        #expect(await badTransport.requests.isEmpty, "配置错误不应发起网络请求")

        // 2) 真实网络错误：探针重试后仍按 NETWORK 上报（不能被吞成通用/本地错误）。
        let offline = URLError(.notConnectedToInternet)
        let netTransport = FakeS3Transport([
            .failure(offline), .failure(offline),
        ])
        let netPublisher = S3ShareTransport(
            transport: netTransport, maxAttempts: 2, sleep: { _ in })
        let netRequest = OutputSharePublishRequest(
            localPath: tree, transport: .s3, endpoint: "https://s3.example.com",
            accessKeyID: "AK", secret: "SK", remoteFolder: "p",
            bucket: "photos", region: "us-east-1",
            includePrefixes: ["thumbs"],
            share: OutputShareOptions(expiresAt: futureExpiry()))
        let netResult = try await netPublisher.publish(netRequest, onProgress: nil)
        let netFailure = try #require(netResult.failed.first)
        #expect(netFailure.reason.hasPrefix("NETWORK:"), "reason: \(netFailure.reason)")
        #expect(netFailure.category == .network)
        #expect(await netTransport.requests.count == 2, "真实网络错误应按重试策略尝试")
    }

    @Test("S3 本地文件读失败：LOCAL_IO 而不是 NETWORK，且不重试/不上传（Wave4b）")
    func s3LocalReadFailureIsLocalIO() async throws {
        let tree = try makeTree()
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        // 用"存在但不可读"的文件（权限 000）构造本地读失败：文件系统枚举仍能列出它，
        // 读取时才失败 → LOCAL_IO，而不是像坏符号链接那样在收集阶段被跳过。
        let broken = URL(fileURLWithPath: tree)
            .appendingPathComponent("thumbs/0001.jpg")
        do {
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o000], ofItemAtPath: broken.path)
        } catch {
            Issue.record("构造不可读文件失败：\(error)")
            return
        }
        defer {
            do {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o644], ofItemAtPath: broken.path)
            } catch {
                // 恢复失败只影响临时目录清理。
            }
        }
        let transport = FakeS3Transport()
        let publisher = S3ShareTransport(transport: transport, sleep: { _ in })
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .s3, endpoint: "https://s3.example.com",
            accessKeyID: "AK", secret: "SK", remoteFolder: "p",
            bucket: "photos", region: "us-east-1",
            includePrefixes: ["thumbs"],
            share: OutputShareOptions(expiresAt: futureExpiry()))
        let result = try await publisher.publish(request, onProgress: nil)
        let failure = try #require(result.failed.first)
        #expect(failure.reason.hasPrefix("LOCAL_IO:"), "reason: \(failure.reason)")
        #expect(failure.category == .localIO, "actual=\(failure.category.rawValue) reason=\(failure.reason)")
        let requests = await transport.requests
        let filePuts = requests.filter { $0.method == "PUT" && $0.url.absoluteString.contains("/thumbs/") }
        #expect(filePuts.isEmpty, "本地读失败不得上传该文件")
    }

    @Test("失败分类：生产者前缀优先于错误串里的数字（UUID 含 401 不得误判 auth）")
    func failureCategoryHonorsProducerPrefix() {
        // 回归：临时路径/UUID 里碰巧出现 401/403 时，LOCAL_IO 仍必须是 localIO。
        #expect(OutputShareFailureCategory.infer(
            fromReason: "LOCAL_IO: /tmp/gather-share-EC403A0D-401B/thumbs/0001.jpg") == .localIO)
        #expect(OutputShareFailureCategory.infer(
            fromReason: "NETWORK: -1009 offline 401B") == .network)
        #expect(OutputShareFailureCategory.infer(fromReason: "HTTP 403") == .auth)
        #expect(OutputShareFailureCategory.infer(
            fromReason: "VALIDATION: EXPORT_PARAMS_INVALID") == .validation)
    }

    // MARK: AWS 官方固定向量 + clock skew/重复头失败用例（Wave4c / task-51）

    @Test("SigV4：AWS 官方 PUT Object 固定向量（canonical request / 签名密钥逐步 / 签名）")
    func sigV4AWSPutObjectFixedVector() {
        let payloadHash = "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072"
        // 官方向量里的 body 哈希必须由 S3SigV4.sha256Hex 复算得到（CryptoKit 快路径同输出）。
        #expect(S3SigV4.sha256Hex(Data("Welcome to Amazon S3.".utf8)) == payloadHash)
        let headers = [
            "date": "Fri, 24 May 2013 00:00:00 GMT",
            "host": "examplebucket.s3.amazonaws.com",
            "x-amz-content-sha256": payloadHash,
            "x-amz-date": "20130524T000000Z",
            "x-amz-storage-class": "REDUCED_REDUNDANCY",
        ]
        let signedHeaders = [
            "date", "host", "x-amz-content-sha256", "x-amz-date", "x-amz-storage-class",
        ]
        let expectedCanonical = #"""
PUT
/test%24file.text

date:Fri, 24 May 2013 00:00:00 GMT
host:examplebucket.s3.amazonaws.com
x-amz-content-sha256:44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072
x-amz-date:20130524T000000Z
x-amz-storage-class:REDUCED_REDUNDANCY

date;host;x-amz-content-sha256;x-amz-date;x-amz-storage-class
44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072
"""#
        let canonical = S3SigV4.canonicalRequest(
            method: "PUT", canonicalURI: "/test%24file.text",
            headers: headers, signedHeaders: signedHeaders, payloadHash: payloadHash)
        #expect(canonical == expectedCanonical)
        #expect(S3SigV4.sha256Hex(Data(canonical.utf8))
                == "9e0e90d9c76de8fa5b200d8c849cd5b8dc7a3be3951ddb7f6a76b4158342019d")

        let steps = S3SigV4.signingKeySteps(
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            date: "20130524", region: "us-east-1", service: "s3")
        func hex(_ data: Data) -> String {
            data.map { String(format: "%02x", $0) }.joined()
        }
        #expect(hex(steps.dateKey)
                == "68896419206d6240ad4cd7dc8ba658efbf3b43b53041950083a10833824fcfbb")
        #expect(hex(steps.regionKey)
                == "0506335cc36b4a971f6beddf0adbd976ee71222cb42c131487e0c12c5c47a025")
        #expect(hex(steps.serviceKey)
                == "05602c14e8b6aad30e7f6dec4b544071f6e4a742934bc5e36415733c47a67d44")
        #expect(hex(steps.signingKey)
                == "dbb893acc010964918f1fd433add87c70e8b0db6be30c1fbeafefa5ec6ba8378")

        let signature = S3SigV4.signature(
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            date: "20130524", region: "us-east-1",
            timestamp: "20130524T000000Z", method: "PUT",
            canonicalURI: "/test%24file.text", headers: headers,
            signedHeaders: signedHeaders, payloadHash: payloadHash)
        #expect(signature
                == "98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd")
    }

    @Test("SigV4：x-amz-security-token + header 空白折叠固定向量（Wave4c）")
    func sigV4TokenWhitespaceFixedVector() {
        let payloadHash = "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072"
        let headers = [
            "host": "examplebucket.s3.amazonaws.com",
            "x-amz-content-sha256": payloadHash,
            "x-amz-date": "20130524T000000Z",
            "x-amz-security-token": "TOKEN-EXAMPLE-123",
            "x-amz-storage-class": "  REDUCED   REDUNDANCY  ",
        ]
        let signedHeaders = [
            "host", "x-amz-content-sha256", "x-amz-date",
            "x-amz-security-token", "x-amz-storage-class",
        ]
        #expect(S3SigV4.canonicalHeaderValue("  a   b  ") == "a b")
        #expect(S3SigV4.canonicalHeaderValue("  REDUCED   REDUNDANCY  ")
                == "REDUCED REDUNDANCY")
        let expectedCanonical = #"""
PUT
/test%24file.text

host:examplebucket.s3.amazonaws.com
x-amz-content-sha256:44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072
x-amz-date:20130524T000000Z
x-amz-security-token:TOKEN-EXAMPLE-123
x-amz-storage-class:REDUCED REDUNDANCY

host;x-amz-content-sha256;x-amz-date;x-amz-security-token;x-amz-storage-class
44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072
"""#
        let canonical = S3SigV4.canonicalRequest(
            method: "PUT", canonicalURI: "/test%24file.text",
            headers: headers, signedHeaders: signedHeaders, payloadHash: payloadHash)
        #expect(canonical == expectedCanonical)
        #expect(S3SigV4.sha256Hex(Data(canonical.utf8))
                == "74599c6f94ad77a462abf520fafa6517387d0846846b505d694d95924e63a53d")
        let signature = S3SigV4.signature(
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            date: "20130524", region: "us-east-1",
            timestamp: "20130524T000000Z", method: "PUT",
            canonicalURI: "/test%24file.text", headers: headers,
            signedHeaders: signedHeaders, payloadHash: payloadHash)
        #expect(signature
                == "d63da51aa08b7349b33cdc14fcf6e6b86302982035c2559ac7863551e39deecd")
    }

    @Test("SigV4：clock skew / 重复头 / 非法时间戳失败用例（Wave4c）")
    func sigV4ValidationFailures() {
        let now = Date()
        let fresh = S3SigV4.timestamp(now)
        #expect(S3SigV4.validationFailure(timestamp: fresh, now: now) == nil)
        #expect(S3SigV4.validationFailure(
            timestamp: "2026-11-11T00:00:00Z", now: now) == .invalidTimestamp)
        #expect(S3SigV4.validationFailure(
            timestamp: S3SigV4.timestamp(now.addingTimeInterval(3600)),
            now: now) == .clockSkew)
        #expect(S3SigV4.validationFailure(
            timestamp: fresh, signedHeaders: ["host", "host"],
            now: now) == .duplicateSignedHeader)
        #expect(S3SigV4.validationFailure(
            timestamp: fresh, signedHeaders: [], now: now) == .emptySignedHeader)
        #expect(S3SigV4.validationFailure(
            timestamp: fresh, signedHeaders: ["host", ""],
            now: now) == .emptySignedHeader)
        #expect(S3SigV4.validationFailure(
            timestamp: fresh, signedHeaders: ["Host"],
            now: now) == .uppercaseSignedHeader)
    }

    // MARK: Wave5：客户入口链接（S3 预签名 / WebDAV 静态入口）

    /// 带 `gallery/index.html` 的本地发布树；withEntry=false 时故意不给入口文件。
    private func makeGalleryTree(withEntry: Bool) throws -> String {
        let root = testTempRoot()
            .appendingPathComponent("gather-gallery-" + UUID().uuidString, isDirectory: true)
        let gallery = root.appendingPathComponent("gallery")
        try FileManager.default.createDirectory(
            at: gallery.appendingPathComponent("thumbs"), withIntermediateDirectories: true)
        if withEntry {
            try Data("<html>gallery</html>".utf8)
                .write(to: gallery.appendingPathComponent("index.html"))
        }
        try Data("thumb".utf8).write(to: gallery.appendingPathComponent("thumbs/0001.jpg"))
        return root.path
    }

    @Test("Wave5 SigV4 预签名：AWS 官方 GET Object 固定向量 + 有效期/凭据边界")
    func presignedGETURLMatchesAWSVector() throws {
        // AWS 文档 "Authenticating Requests: Using Query Parameters (AWS Signature
        // Version 4)" 的 GET Object 示例（20130524T000000Z / us-east-1 / 86400）：
        // https://docs.aws.amazon.com/AmazonS3/latest/API/sigv4-query-string-auth.html
        let fixedNow = Date(timeIntervalSince1970: 1_369_353_600) // 2013-05-24T00:00:00Z
        let url = try #require(S3SigV4.presignedGETURL(
            url: URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!,
            host: "examplebucket.s3.amazonaws.com",
            canonicalURI: "/test.txt",
            accessKeyID: "AKIAIOSFODNN7EXAMPLE",
            secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
            region: "us-east-1",
            expiresInSeconds: 86_400,
            now: fixedNow))
        #expect(url.absoluteString == "https://examplebucket.s3.amazonaws.com/test.txt"
            + "?X-Amz-Algorithm=AWS4-HMAC-SHA256"
            + "&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request"
            + "&X-Amz-Date=20130524T000000Z"
            + "&X-Amz-Expires=86400"
            + "&X-Amz-SignedHeaders=host"
            + "&X-Amz-Signature="
            + "aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404")

        // 有效期边界：0 / 超过 7 天都拒绝；7 天（上限）允许。
        let base = URL(string: "https://examplebucket.s3.amazonaws.com/test.txt")!
        #expect(S3SigV4.presignedGETURL(
            url: base, host: "examplebucket.s3.amazonaws.com", canonicalURI: "/test.txt",
            accessKeyID: "AK", secretAccessKey: "SK", region: "us-east-1",
            expiresInSeconds: 0, now: fixedNow) == nil)
        #expect(S3SigV4.presignedGETURL(
            url: base, host: "examplebucket.s3.amazonaws.com", canonicalURI: "/test.txt",
            accessKeyID: "AK", secretAccessKey: "SK", region: "us-east-1",
            expiresInSeconds: S3SigV4.maximumPresignExpirySeconds + 1, now: fixedNow) == nil)
        #expect(S3SigV4.presignedGETURL(
            url: base, host: "examplebucket.s3.amazonaws.com", canonicalURI: "/test.txt",
            accessKeyID: "AK", secretAccessKey: "SK", region: "us-east-1",
            expiresInSeconds: S3SigV4.maximumPresignExpirySeconds, now: fixedNow) != nil)
        #expect(S3SigV4.presignedGETURL(
            url: base, host: "examplebucket.s3.amazonaws.com", canonicalURI: "/test.txt",
            accessKeyID: "", secretAccessKey: "SK", region: "us-east-1",
            expiresInSeconds: 60, now: fixedNow) == nil)

        // STS 临时凭据：token 进 query 并改变签名；secret 不出现在 URL 里。
        let withToken = try #require(S3SigV4.presignedGETURL(
            url: base, host: "examplebucket.s3.amazonaws.com", canonicalURI: "/test.txt",
            accessKeyID: "AK", secretAccessKey: "SK", region: "us-east-1",
            sessionToken: "TOKEN-123",
            expiresInSeconds: 60, now: fixedNow))
        #expect(withToken.absoluteString.contains("X-Amz-Security-Token=TOKEN-123"))
        #expect(withToken.absoluteString != url.absoluteString)
        #expect(!withToken.absoluteString.contains("SK"))
    }

    @Test("Wave5 S3 发布：入口 index.html 生成预签名链接（含到期；secret 不进 URL）")
    func s3PublishReturnsPresignedEntryLink() async throws {
        let tree = try makeGalleryTree(withEntry: true)
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)
        let transport = FakeS3Transport()
        let publisher = S3ShareTransport(
            transport: transport, sleep: { _ in }, now: { fixedNow })
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .s3, endpoint: "",
            accessKeyID: "AKIAIOSFODNN7EXAMPLE", secret: "TOP-SECRET-KEY",
            remoteFolder: "client/wedding", bucket: "photos", region: nil,
            includePrefixes: ["gallery"])
        let result = try await publisher.publish(request, onProgress: nil)
        #expect(result.isSuccess)
        let entry = try #require(result.entryURL)
        #expect(!entry.contains("TOP-SECRET-KEY"), "预签名 URL 不能包含 secret")
        let components = try #require(URLComponents(string: entry))
        #expect(components.host == "photos.s3.us-east-1.amazonaws.com")
        #expect(components.path == "/client/wedding/gallery/index.html")
        let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map {
            ($0.name, $0.value ?? "")
        })
        #expect(query["X-Amz-Algorithm"] == "AWS4-HMAC-SHA256")
        #expect(query["X-Amz-Expires"] == "86400")
        #expect(query["X-Amz-Date"] == S3SigV4.timestamp(fixedNow))
        #expect(query["X-Amz-Credential"]?.hasPrefix("AKIAIOSFODNN7EXAMPLE/") == true)
        #expect((query["X-Amz-Signature"] ?? "").count == 64)
        #expect(result.entryURLExpiresAt
                == OutputShareManifest.iso8601Now(fixedNow.addingTimeInterval(86_400)))
        // 对象仍默认私有：不携带 ACL/public-read 头。
        let requests = await transport.requests
        #expect(requests.allSatisfy { $0.headers["x-amz-acl"] == nil })
    }

    @Test("Wave5 S3 发布：没有画廊入口时不给链接（不伪造 404 链接）")
    func s3PublishWithoutGalleryEntryHasNoLink() async throws {
        let tree = try makeGalleryTree(withEntry: false)
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        let transport = FakeS3Transport()
        let publisher = S3ShareTransport(transport: transport, sleep: { _ in })
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .s3, endpoint: "",
            accessKeyID: "AK", secret: "SK",
            remoteFolder: "client/wedding", bucket: "photos", region: nil,
            includePrefixes: ["gallery"])
        let result = try await publisher.publish(request, onProgress: nil)
        #expect(result.isSuccess)
        #expect(result.entryURL == nil)
        #expect(result.entryURLExpiresAt == nil)
    }

    @Test("Wave5 S3 发布：入口文件上传失败时不给链接（防 404）")
    func s3PublishEntryUploadFailureHasNoLink() async throws {
        let tree = try makeGalleryTree(withEntry: true)
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        // 探针 PUT 201 / 清理 204；index.html PUT 返回 400（非瞬态，不重试）；
        // 其余文件 200。入口没传成功 → 不给客户链接。
        let transport = FakeS3Transport([
            .success(S3HTTPResponse(status: 201)),
            .success(S3HTTPResponse(status: 204)),
            .success(S3HTTPResponse(status: 400)),
            .success(S3HTTPResponse(status: 200)),
        ])
        let publisher = S3ShareTransport(transport: transport, sleep: { _ in })
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .s3, endpoint: "",
            accessKeyID: "AK", secret: "SK",
            remoteFolder: "client/wedding", bucket: "photos", region: nil,
            includePrefixes: ["gallery"])
        let result = try await publisher.publish(request, onProgress: nil)
        #expect(!result.isSuccess)
        #expect(result.entryURL == nil, "入口失败时不能给客户链接")
        #expect(result.entryURLExpiresAt == nil)
    }

    @Test("Wave5 WebDAV 发布：入口链接 = endpoint + 远端目录 + index.html")
    func webDAVPublishReturnsStaticEntryLink() async throws {
        let tree = try makeGalleryTree(withEntry: true)
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        let publisher = WebDAVPublisher(
            transport: FakeWebDAVTransport([]), sleep: { _ in })
        let adapter = WebDAVShareTransport(publisher: publisher)
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .webdav,
            endpoint: "https://dav.example.com/dav/",
            accessKeyID: "alice", secret: "secret",
            remoteFolder: "client/Wedding", includePrefixes: ["gallery"])
        let result = try await adapter.publish(request, onProgress: nil)
        #expect(result.isSuccess)
        #expect(result.entryURL
                == "https://dav.example.com/dav/client/Wedding/gallery/index.html")
        #expect(result.entryURLExpiresAt == nil, "WebDAV 静态链接不过期")
    }

    // MARK: Wave5（Batch3）：发布记录 / HEAD 差分

    @Test("Wave5 发布记录：round-trip / 最多 5 条 / endpoint 摘要无凭据")
    func publishRecordRoundTrip() throws {
        let root = testTempRoot()
            .appendingPathComponent("gather-record-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(atPath: root.path) } catch {
                // 清理失败不影响断言。
            }
        }
        func entry(_ minute: Int) -> OutputSharePublishEntry {
            OutputSharePublishEntry(
                publishedAt: OutputShareManifest.iso8601Now(
                    Date(timeIntervalSince1970: 1_800_000_000 + Double(minute * 60))),
                transport: .s3,
                endpointSummary: "https://photos.s3.us-east-1.amazonaws.com",
                remoteFolder: "client",
                bucket: "photos",
                entryURL: "https://example.com/index.html",
                uploaded: 1, skipped: minute, failed: 0,
                files: [OutputSharePublishFileRecord(
                    relative: "index.html", size: 10, mtime: 100,
                    etag: "\"abc\"")])
        }
        for minute in 1...6 {
            try OutputSharePublishRecordStore.append(entry(minute), atDirectory: root.path)
        }
        let record = try #require(OutputSharePublishRecordStore.load(atDirectory: root.path))
        #expect(record.history.count == 5, "历史最多保留 5 条")
        #expect(record.history.first?.skipped == 6, "最新在前")
        #expect(record.history.last?.skipped == 2)
        let matched = OutputSharePublishRecordStore.matchingEntry(
            in: record, transport: .s3,
            endpointSummary: "https://photos.s3.us-east-1.amazonaws.com",
            remoteFolder: "client/", bucket: "photos")
        #expect(matched != nil)
        #expect(OutputSharePublishRecordStore.matchingEntry(
            in: record, transport: .webdav,
            endpointSummary: "https://dav.example.com", remoteFolder: "client",
            bucket: nil) == nil)

        #expect(OutputSharePublishRecordStore.endpointSummary(
            "https://alice:secret@dav.example.com/dav/?token=abc#frag")
                == "https://dav.example.com/dav")
        #expect(OutputSharePublishRecordStore.endpointSummary("") == "")

        // 缺记录 / 损坏记录 → nil（保守全量发布，不误跳过）。
        #expect(OutputSharePublishRecordStore.load(
            atDirectory: root.appendingPathComponent("missing").path) == nil)
        try Data("{not json".utf8).write(
            to: OutputSharePublishRecordStore.fileURL(atDirectory: root.path))
        #expect(OutputSharePublishRecordStore.load(atDirectory: root.path) == nil)
    }

    @Test("Wave5 HEAD 差分判定：本地+远端都未变才跳过；ETag 优先、长度兜底")
    func headDiffMatrix() {
        let local = OutputSharePublishFileRecord(
            relative: "a.jpg", size: 5, mtime: 10)
        let previous = OutputSharePublishFileRecord(
            relative: "a.jpg", size: 5, mtime: 10, etag: "\"abc\"")
        #expect(OutputSharePublishDiff.shouldSkip(
            previous: previous, local: local,
            remoteContentLength: 5, remoteETag: "\"abc\""))
        #expect(!OutputSharePublishDiff.shouldSkip(
            previous: previous, local: local,
            remoteContentLength: 5, remoteETag: "\"other\""),
            "ETag 不一致必须重传")
        let mtimeChanged = OutputSharePublishFileRecord(
            relative: "a.jpg", size: 5, mtime: 11)
        #expect(!OutputSharePublishDiff.shouldSkip(
            previous: previous, local: mtimeChanged,
            remoteContentLength: 5, remoteETag: "\"abc\""),
            "本地 mtime 变了必须重传")
        let noETag = OutputSharePublishFileRecord(
            relative: "a.jpg", size: 5, mtime: 10)
        #expect(OutputSharePublishDiff.shouldSkip(
            previous: noETag, local: local,
            remoteContentLength: 5, remoteETag: "\"whatever\""),
            "没有记录 ETag 时 Content-Length 相同即可跳过")
        #expect(!OutputSharePublishDiff.shouldSkip(
            previous: noETag, local: local,
            remoteContentLength: 6, remoteETag: nil))
        #expect(OutputSharePublishDiff.normalizedETag("W/\"x\"") == "x")
        #expect(OutputSharePublishDiff.normalizedETag("  ") == nil)
    }

    @Test("历史记录索引保持重复路径的首条记录和 Unicode 路径语义")
    func publishRecordIndex() {
        let original = OutputSharePublishFileRecord(relative: "café.jpg", size: 5, mtime: 10)
        let duplicate = OutputSharePublishFileRecord(relative: "cafe\u{301}.jpg", size: 7, mtime: 15)
        let entry = OutputSharePublishEntry(
            publishedAt: "2026-01-01T00:00:00Z", transport: .webdav,
            endpointSummary: "https://example.com", remoteFolder: "album", uploaded: 1, skipped: 0, failed: 0,
            files: [original, duplicate])
        #expect(entry.fileRecordsByRelative[duplicate.relative] == entry.fileRecord(duplicate.relative))
        #expect(entry.fileRecordsByRelative[duplicate.relative] == original)
        #expect(entry.fileRecordsByRelative["missing.jpg"] == nil)
    }

    @Test("Wave5 S3 发布：HEAD 差分跳过未变文件、部分变更/远端缺失照常上传、写历史")
    func s3PublishHeadDiffAndHistory() async throws {
        let tree = try makeTree()
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .s3, endpoint: "",
            accessKeyID: "AK", secret: "SK",
            remoteFolder: "client/wedding", bucket: "photos", region: nil)

        // 第一次：无记录 → 全量（探针 201/204 + 2 个 PUT）。
        let firstTransport = FakeS3Transport()
        let first = try await S3ShareTransport(
            transport: firstTransport, sleep: { _ in }).publish(request, onProgress: nil)
        #expect(first.isSuccess)
        #expect(first.uploaded == 2)
        #expect(first.skipped == 0)
        let recordAfterFirst = try #require(
            OutputSharePublishRecordStore.load(atDirectory: tree))
        #expect(recordAfterFirst.history.count == 1)
        #expect(recordAfterFirst.history.first?.files.count == 2)
        #expect(recordAfterFirst.history.first?.entryURL != nil)

        // 第二次：探针 + 2 个 HEAD 全同 → 全部跳过（只有探针 PUT 一次）。
        let headIndex = S3HTTPResponse(
            status: 200, headers: ["etag": "\"i\"", "content-length": "5"])
        let headThumb = S3HTTPResponse(
            status: 200, headers: ["etag": "\"t\"", "content-length": "5"])
        let skipTransport = FakeS3Transport([
            .success(S3HTTPResponse(status: 201)),
            .success(S3HTTPResponse(status: 204)),
            .success(headIndex),
            .success(headThumb),
        ])
        let skippedResult = try await S3ShareTransport(
            transport: skipTransport, sleep: { _ in }).publish(request, onProgress: nil)
        #expect(skippedResult.isSuccess)
        #expect(skippedResult.uploaded == 0)
        #expect(skippedResult.skipped == 2)
        #expect(skippedResult.skipReasons[.remoteUnchanged] == 2)
        #expect(skippedResult.entryURL != nil, "跳过的入口文件仍可生成预签名链接")
        let skipRequests = await skipTransport.requests
        let skipPuts = skipRequests.filter { $0.method == "PUT" }
        #expect(skipPuts.count == 1, "只有可写探针 PUT，文件全跳过")
        let afterSkip = try #require(
            OutputSharePublishRecordStore.load(atDirectory: tree))
        #expect(afterSkip.history.count == 2)
        #expect(afterSkip.history.first?.skipped == 2)

        // 第三次：本地改一个文件 → 只重传它；另一个仍跳过。
        try Data("index-changed".utf8).write(
            to: URL(fileURLWithPath: tree).appendingPathComponent("index.html"))
        let partialTransport = FakeS3Transport([
            .success(S3HTTPResponse(status: 201)),
            .success(S3HTTPResponse(status: 204)),
            .success(S3HTTPResponse(status: 200)),
            .success(S3HTTPResponse(
                status: 200, headers: ["content-length": "5", "etag": "\"t\""])),
        ])
        let partial = try await S3ShareTransport(
            transport: partialTransport, sleep: { _ in }).publish(request, onProgress: nil)
        #expect(partial.isSuccess)
        #expect(partial.uploaded == 1)
        #expect(partial.skipped == 1)
        let partialRequests = await partialTransport.requests
        let partialHeadPaths = partialRequests.filter { $0.method == "HEAD" }.map(\.url.path)
        #expect(partialHeadPaths.count == 1)
        #expect(partialHeadPaths.first?.hasSuffix("/thumbs/0001.jpg") == true)

        // 第四次：远端缺 index → 重传；thumbs 仍跳过。
        let missingTransport = FakeS3Transport([
            .success(S3HTTPResponse(status: 201)),
            .success(S3HTTPResponse(status: 204)),
            .success(S3HTTPResponse(status: 404)),
            .success(S3HTTPResponse(status: 200)),
            .success(S3HTTPResponse(
                status: 200, headers: ["content-length": "5", "etag": "\"t\""])),
        ])
        let missing = try await S3ShareTransport(
            transport: missingTransport, sleep: { _ in }).publish(request, onProgress: nil)
        #expect(missing.isSuccess)
        #expect(missing.uploaded == 1)
        #expect(missing.skipped == 1)
    }

    @Test("Wave5 WebDAV 发布：HEAD 差分跳过未变文件、写发布记录")
    func webDAVPublishHeadDiffAndRecord() async throws {
        let tree = try makeTree()
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        let configuration = WebDAVConfiguration(
            baseURL: URL(string: "https://dav.example.com/dav/")!,
            username: "alice", password: "secret",
            remoteFolder: "client/Wedding")
        let first = try await WebDAVPublisher(
            transport: FakeWebDAVTransport([]), sleep: { _ in })
            .publish(localPath: tree, configuration: configuration)
        #expect(first.isSuccess)
        #expect(first.uploaded == 2)
        let record = try #require(
            OutputSharePublishRecordStore.load(atDirectory: tree))
        #expect(record.history.count == 1)
        #expect(record.history.first?.transport == OutputShareTransportKind.webdav)

        let probe = FakeWebDAVProbe([
            WebDAVRemoteMetadata(status: 200, contentLength: 5, etag: "\"i\""),
            WebDAVRemoteMetadata(status: 200, contentLength: 5, etag: "\"t\""),
        ])
        let skipTransport = FakeWebDAVTransport([])
        let skipped = try await WebDAVPublisher(
            transport: skipTransport, sleep: { _ in })
            .publish(localPath: tree, configuration: configuration, remoteProbe: probe)
        #expect(skipped.isSuccess)
        #expect(skipped.uploaded == 0)
        #expect(skipped.skipped == 2)
        #expect(skipped.entryURL != nil)
        #expect(await skipTransport.requests.isEmpty, "全跳过时不应发 MKCOL/PUT")
        #expect(await probe.urls.count == 2)
        let afterSkip = try #require(
            OutputSharePublishRecordStore.load(atDirectory: tree))
        #expect(afterSkip.history.count == 2)
        #expect(afterSkip.history.first?.skipped == 2)
    }

    @Test("Wave5 WebDAV 发布：远端缺失 → 只重传缺的文件")
    func webDAVPublishHeadDiffRemoteMissingUploads() async throws {
        let tree = try makeTree()
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        let configuration = WebDAVConfiguration(
            baseURL: URL(string: "https://dav.example.com/dav/")!,
            username: "alice", password: "secret",
            remoteFolder: "client/Wedding")
        _ = try await WebDAVPublisher(
            transport: FakeWebDAVTransport([]), sleep: { _ in })
            .publish(localPath: tree, configuration: configuration)
        let probe = FakeWebDAVProbe([
            WebDAVRemoteMetadata(status: 404, contentLength: nil, etag: nil),
            WebDAVRemoteMetadata(status: 200, contentLength: 5, etag: "\"t\""),
        ])
        let transport = FakeWebDAVTransport([])
        let result = try await WebDAVPublisher(
            transport: transport, sleep: { _ in })
            .publish(localPath: tree, configuration: configuration, remoteProbe: probe)
        #expect(result.isSuccess)
        #expect(result.uploaded == 1)
        #expect(result.skipped == 1)
        let puts = await transport.requests.filter { $0.method == .put }
        #expect(puts.count == 1)
        #expect(puts.first?.url.path.contains("index.html") == true)
    }

    @Test("Wave5 WebDAV 发布：没有画廊入口时 entryURL 为 nil")
    func webDAVPublishWithoutGalleryEntryHasNoLink() async throws {
        let tree = try makeGalleryTree(withEntry: false)
        defer {
            do { try FileManager.default.removeItem(atPath: tree) } catch {
                // 清理失败不影响断言。
            }
        }
        let publisher = WebDAVPublisher(
            transport: FakeWebDAVTransport([]), sleep: { _ in })
        let adapter = WebDAVShareTransport(publisher: publisher)
        let request = OutputSharePublishRequest(
            localPath: tree, transport: .webdav,
            endpoint: "https://dav.example.com/dav",
            accessKeyID: "alice", secret: "secret",
            remoteFolder: "client/Wedding", includePrefixes: ["gallery"])
        let result = try await adapter.publish(request, onProgress: nil)
        #expect(result.isSuccess)
        #expect(result.entryURL == nil)
    }
}
