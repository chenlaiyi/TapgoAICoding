import XCTest

private final class ComposerURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> [String: Any])?
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "composer.example" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.badServerResponse) }
            let data = try JSONSerialization.data(withJSONObject: handler(request))
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@MainActor
final class MobileComposerSubmissionTests: XCTestCase {
    private var session: URLSession!
    private var transport: MobileComposerTransport!
    override func setUp() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ComposerURLProtocol.self]
        session = URLSession(configuration: configuration)
        transport = MobileComposerTransport(session: session, origin: URL(string: "https://composer.example")!)
    }
    override func tearDown() async throws {
        session.invalidateAndCancel()
        ComposerURLProtocol.handler = nil
        session = nil
        transport = nil
    }

    func testFileReceiptAndPhotoReachThePromptInSelectionOrder() async throws {
        var paths: [String] = []
        ComposerURLProtocol.handler = { request in
            paths.append(request.url!.path)
            if request.url!.path.hasSuffix("uploadFileBinary") {
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
                XCTAssertEqual(query.first { $0.name == "sessionId" }?.value, "session-one")
                XCTAssertEqual(query.first { $0.name == "name" }?.value, "测试 & notes.txt")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
                XCTAssertEqual(try Self.bodyData(request), Data("hello".utf8))
                return ["ok": true, "value": ["receiptId": "receipt-one"]]
            }
            let args = try Self.arguments(request)
            let prompt = args["request"] as! [String: Any]
            XCTAssertEqual(prompt["sessionId"] as? String, "session-one")
            let content = prompt["content"] as! [[String: Any]]
            XCTAssertEqual(content.map { $0["type"] as! String }, ["file", "image", "text"])
            XCTAssertEqual(content[0]["receiptId"] as? String, "receipt-one")
            XCTAssertEqual(content[1]["data"] as? String, Data([1, 2, 3]).base64EncodedString())
            XCTAssertEqual(content[2]["text"] as? String, "检查附件")
            XCTAssertEqual(prompt["requestId"] as? String, "request-one")
            return ["result": ["ok": true, "value": [:]]]
        }
        try await transport.submit(text: "检查附件", attachments: [
            MobileDraftAttachment(name: "测试 & notes.txt", data: Data("hello".utf8), image: false),
            MobileDraftAttachment(name: "photo.jpg", data: Data([1, 2, 3]), image: true)
        ], mode: .message, sessionId: "session-one", requestId: "request-one")
        XCTAssertEqual(paths, ["/api/session/uploadFileBinary", "/api/session/prompt"])
    }

    func testTimeoutRetryUsesOriginalRequestIDAndPinnedDelivery() async throws {
        var calls = 0
        let pending = MobilePendingSubmission(text: "继续", mode: .message, attachments: [],
                                              delivery: .steer, awaitingReceipt: true)
        ComposerURLProtocol.handler = { request in
            calls += 1
            let args = try Self.arguments(request)
            let prompt = try XCTUnwrap(args["request"] as? [String: Any])
            XCTAssertEqual(prompt["requestId"] as? String, pending.requestId)
            XCTAssertEqual(prompt["mode"] as? String, "steer")
            XCTAssertEqual(prompt["sessionId"] as? String, "one")
            if calls == 1 { throw URLError(.timedOut) }
            return ["result": ["ok": true, "value": ["accepted": true]]]
        }
        let restored = try PropertyListDecoder().decode(MobilePendingSubmission.self,
                                                        from: PropertyListEncoder().encode(pending))
        func send(_ submission: MobilePendingSubmission) async throws {
            try await transport.submit(text: submission.trimmedText, attachments: submission.attachments,
                                       mode: submission.mode, sessionId: "one", requestId: submission.requestId,
                                       delivery: submission.delivery)
        }
        do {
            try await send(pending)
            XCTFail("The first request should time out")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .timedOut)
        }
        try await send(restored)
        XCTAssertEqual(calls, 2)
    }

    func testFailedDraftPersistencePreventsFinalPrompt() async throws {
        ComposerURLProtocol.handler = { _ in
            XCTFail("The prompt must not reach the Host")
            throw URLError(.badServerResponse)
        }
        do {
            try await transport.submit(text: "继续", attachments: [], mode: .message,
                                       sessionId: "one", requestId: "request-one") {
                throw MobileComposerFailure.draftStorage
            }
            XCTFail("The persistence failure must reach the caller")
        } catch {
            XCTAssertEqual(error as? MobileComposerFailure, .draftStorage)
        }
    }

    func testPlanAndGoalUseCommandsWithAttachments() async throws {
        var lines: [String] = []
        ComposerURLProtocol.handler = { request in
            XCTAssertEqual(request.url!.path, "/api/commands/execute")
            let args = try Self.arguments(request)
            XCTAssertEqual(args["agentId"] as? String, "session-one")
            lines.append(args["line"] as! String)
            let attachments = args["submittedAttachments"] as! [[String: Any]]
            XCTAssertEqual(attachments.count, 1)
            XCTAssertEqual(attachments[0]["type"] as? String, "image")
            return ["result": ["ok": true, "value": ["result": ["kind": "success"]]]]
        }
        for mode in [MobileComposerMode.plan, .goal] {
            try await transport.submit(text: "检查附件", attachments: [
                MobileDraftAttachment(name: "photo.jpg", data: Data([1]), image: true)
            ], mode: mode, sessionId: "session-one", requestId: UUID().uuidString)
        }
        XCTAssertEqual(lines, ["/plan 检查附件", "/goal 检查附件"])
    }

    func testRejectedCommandAndUploadDoNotFallThroughToPrompt() async throws {
        var calls = 0
        ComposerURLProtocol.handler = { _ in
            calls += 1
            return ["result": ["ok": true, "value": ["result": ["kind": "error", "text": "command unavailable"]]]]
        }
        do {
            try await transport.submit(text: "检查", attachments: [], mode: .plan, sessionId: "one", requestId: UUID().uuidString)
            XCTFail("A rejected command must fail the submission")
        } catch { XCTAssertEqual(error.localizedDescription, "command unavailable") }
        XCTAssertEqual(calls, 1)
        ComposerURLProtocol.handler = { request in
            XCTAssertTrue(request.url!.path.hasSuffix("uploadFileBinary"))
            return ["ok": false, "error": ["code": "failed"]]
        }
        do {
            try await transport.submit(text: "检查", attachments: [
                MobileDraftAttachment(name: "a.txt", data: Data([1]), image: false)
            ], mode: .message, sessionId: "one", requestId: UUID().uuidString)
            XCTFail("A rejected upload must stop the submission")
        } catch { XCTAssertTrue(error.localizedDescription.contains("附件已保留")) }
    }

    func testModeSelectionCannotExecuteControlTextAsAnObjective() async throws {
        ComposerURLProtocol.handler = { _ in
            XCTFail("Invalid mode input must be rejected before any upload or command")
            return [:]
        }
        for (mode, text) in [(MobileComposerMode.goal, "clear"), (.goal, "pause"), (.goal, "edit objective"),
                             (.goal, ""), (.plan, "off")] {
            do {
                try await transport.submit(text: text, attachments: [], mode: mode, sessionId: "one",
                                           requestId: UUID().uuidString)
                XCTFail("Control text must not run through the objective composer")
            } catch { XCTAssertTrue(error is MobileComposerFailure) }
        }
    }

    func testContinueGenerationAndTypedHostErrorMapping() async throws {
        var receivedArgs: [String: Any]?
        ComposerURLProtocol.handler = { request in
            XCTAssertEqual(request.url!.path, "/api/session/prompt")
            receivedArgs = try Self.arguments(request)
            return ["result": ["ok": true, "value": ["accepted": true]]]
        }
        try await transport.continueGeneration(sessionId: "s-cont", requestId: "req-cont")
        let req = try XCTUnwrap(receivedArgs?["request"] as? [String: Any])
        XCTAssertEqual(req["sessionId"] as? String, "s-cont")
        XCTAssertEqual(req["requestId"] as? String, "req-cont")
        XCTAssertEqual(req["mode"] as? String, "queue")
        XCTAssertEqual((req["content"] as? [[String: Any]])?.count, 0)

        ComposerURLProtocol.handler = { _ in
            return ["result": ["ok": false, "error": [
                "code": "session/attachment-invalid",
                "message": "Model \"deepseek-chat\" does not support image input.",
            ]]]
        }
        do {
            try await transport.submit(text: "看图", attachments: [
                MobileDraftAttachment(name: "a.jpg", data: Data([1, 2]), image: true),
            ], mode: .message, sessionId: "s-cont", requestId: "req-img")
            XCTFail("Expected typed host rejection")
        } catch let failure as MobileComposerFailure {
            XCTAssertTrue(failure.localizedDescription.contains("不支持图片输入"))
        }
    }

    func testSubagentPromptInterruptModelAndSpeechReadAloudEndpoints() async throws {
        var recorded: [(String, [String: Any])] = []
        ComposerURLProtocol.handler = { request in
            let path = request.url!.path
            let args = try Self.arguments(request)
            recorded.append((path, args))
            switch path {
            case "/api/subagents/prompt":
                return ["result": ["ok": true, "value": ["messageId": "m-child"]]]
            case "/api/subagents/interruptByUser":
                return ["result": ["ok": true, "value": ["accepted": true]]]
            case "/api/subagents/selectModelByUser":
                return ["result": ["ok": true, "value": ["selected": true]]]
            case "/api/speech/catalog":
                return ["result": ["ok": true, "value": [
                    "providers": [[
                        "id": "deepseek-cloud",
                        "name": "DeepSeek",
                        "location": "cloud",
                        "preparation": ["phase": "ready"],
                    ]],
                    "selection": ["mode": "auto", "providerId": "deepseek-cloud", "language": "zh"],
                ]]]
            case "/api/speech/transcribe":
                return ["result": ["ok": true, "value": ["text": "你好世界", "audioSeconds": 1.0, "inferenceSeconds": 0.2]]]
            case "/api/readAloud/plan":
                return ["result": ["ok": true, "value": [
                    "seq": 9,
                    "segments": [["start": 0, "end": 10]],
                    "dispatchBelowMs": 15_000,
                    "sampleRate": 24_000,
                    "voice": "stella",
                ]]]
            case "/api/readAloud/configure":
                return ["result": ["ok": true, "value": NSNull()]]
            case "/api/pluginManager/installBundle":
                return ["result": ["ok": true, "value": ["application": "applied"]]]
            default:
                return ["result": ["ok": false, "error": ["code": "unknown"]]]
            }
        }

        let continuable = MobileSubagentContext(
            parentSessionId: "p-1", childSessionId: "c-1", mode: "continuable", displayName: "helper")
        try await transport.submit(
            text: "请看图",
            attachments: [MobileDraftAttachment(name: "img.jpg", data: Data([1, 2, 3]), image: true)],
            mode: .plan, // ignored for subagent
            sessionId: "c-1",
            requestId: "req-sub",
            delivery: .steer,
            subagent: continuable)
        try await transport.interruptSubagent(childSessionId: "c-1")
        try await transport.selectSubagentModel(
            childSessionId: "c-1", provider: "deepseek-account", model: "deepseek-chat", effort: "medium")
        let catalog = try await transport.fetchSpeechCatalog()
        XCTAssertTrue(catalog.canRecordOnHost)
        let wav = try XCTUnwrap(MobileWaveEncoder.encodePCM16([0, 100, -100, 0]))
        let text = try await transport.transcribeSpeech(wavData: wav, providerId: "deepseek-cloud", language: "zh")
        XCTAssertEqual(text, "你好世界")
        let plan = try await transport.planReadAloud(sessionId: "p-1", messageId: "m-1")
        XCTAssertEqual(plan.seq, 9)
        try await transport.configureReadAloud(voice: "tide")
        let installResult = try await transport.installBundle(spec: MobilePluginCatalog.imBundleName)
        XCTAssertEqual(installResult["application"] as? String, "applied")

        XCTAssertEqual(recorded.map(\.0), [
            "/api/subagents/prompt",
            "/api/subagents/interruptByUser",
            "/api/subagents/selectModelByUser",
            "/api/speech/catalog",
            "/api/speech/transcribe",
            "/api/readAloud/plan",
            "/api/readAloud/configure",
            "/api/pluginManager/installBundle",
        ])

        // Read-only subagent must refuse client-side before sending any wire request.
        let oneShot = MobileSubagentContext(
            parentSessionId: "p-1", childSessionId: "c-2", mode: "one-shot", displayName: "once")
        do {
            try await transport.submit(text: "hello", attachments: [], mode: .message,
                                       sessionId: "c-2", requestId: "req-ro", subagent: oneShot)
            XCTFail("Read-only subagent must refuse submission")
        } catch let failure as MobileComposerFailure {
            XCTAssertTrue(failure.localizedDescription.contains("仅支持查看"))
        }
    }

    private static func bodyData(_ request: URLRequest) throws -> Data {
        let data: Data
        if let body = request.httpBody { data = body }
        else {
            let stream = try XCTUnwrap(request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            data = body
        }
        return data
    }

    private static func arguments(_ request: URLRequest) throws -> [String: Any] {
        let body = try JSONSerialization.jsonObject(with: bodyData(request)) as! [String: Any]
        return (body["payload"] as! [String: Any])["args"] as! [String: Any]
    }
}
