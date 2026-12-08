import AVFoundation
import Combine
import Foundation
import WebKit

/// Streams assistant replies and voice auditions from the Host's `readAloud/*` endpoints via `AVAudioEngine`.
@MainActor
final class MobileReadAloudPlayer: ObservableObject {
    @Published private(set) var status: MobileReadAloudStatus = .unavailable
    @Published private(set) var readingSessionId: String?
    @Published private(set) var readingMessageId: String?
    @Published private(set) var readingPhase: MobileReadAloudPhase = .idle
    @Published private(set) var sampleVoice: String?
    @Published private(set) var samplePhase: MobileReadAloudPhase = .idle
    @Published private(set) var notice: String?

    private struct KeptPlan {
        let sessionId: String
        let messageId: String
        let plan: MobileReadingPlan
        var nextIndex: Int
    }

    private struct StreamFailure: Error {
        let code: String?
        let detailCode: String?
    }

    private var statusTask: Task<Void, Never>?
    private var statusSocket: URLSessionWebSocketTask?
    private var statusSession: URLSession?
    private var statusGeneration = UUID()

    private var playbackTask: Task<Void, Never>?
    private var playbackSocket: URLSessionWebSocketTask?
    private var playbackSession: URLSession?
    private var playbackGeneration = UUID()

    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var activeSampleRate: Int = 24_000
    private var scheduledFrames: Int64 = 0
    private var completedFrames: Int64 = 0
    private var pendingBuffers: Int = 0
    private var kept: KeptPlan?

    /// Returns the playback phase for a specific message inside a Session.
    /// - Parameters:
    ///   - messageId: assistant message id.
    ///   - sessionId: owning Session id.
    /// - Returns: `.idle`, `.loading`, or `.playing`.
    func phase(forMessageId messageId: String, sessionId: String) -> MobileReadAloudPhase {
        guard readingSessionId == sessionId, readingMessageId == messageId else { return .idle }
        return readingPhase
    }

    /// Returns the audition phase for one voice identifier.
    /// - Parameter voice: provider voice identifier.
    /// - Returns: `.idle`, `.loading`, or `.playing`.
    func samplePhase(for voice: String) -> MobileReadAloudPhase {
        guard sampleVoice == voice else { return .idle }
        return samplePhase
    }

    /// Dismisses any visible read-aloud notice banner.
    func clearNotice() {
        notice = nil
    }

    /// Subscribes to `readAloud/follow` so the UI tracks whether DeepSeek TTS is ready and which voices exist.
    /// - Parameter computer: paired computer to observe.
    func observeStatus(computer: SavedComputer) {
        stopStatusObservation()
        let generation = UUID()
        statusGeneration = generation
        statusTask = Task { [weak self] in
            await self?.runStatusStream(computer: computer, generation: generation)
        }
    }

    /// Restarts `readAloud/follow` (for example after toggling plugins or switching routes).
    /// - Parameter computer: paired computer to observe.
    func refreshStatus(computer: SavedComputer) {
        observeStatus(computer: computer)
    }

    /// Starts or stops reading one completed assistant reply aloud.
    /// - Parameters:
    ///   - sessionId: owning Session id.
    ///   - messageId: assistant message id.
    ///   - computer: paired computer hosting `readAloud/*`.
    func toggle(sessionId: String, messageId: String, computer: SavedComputer) {
        if readingSessionId == sessionId, readingMessageId == messageId, readingPhase != .idle {
            kept = nil
            stopPlayback(clearNotice: true)
            return
        }
        stopPlayback(clearNotice: true)
        let generation = UUID()
        playbackGeneration = generation
        readingSessionId = sessionId
        readingMessageId = messageId
        readingPhase = .loading
        MobileHaptics.selection()
        playbackTask = Task { [weak self] in
            await self?.runMessagePlayback(sessionId: sessionId, messageId: messageId,
                                           computer: computer, generation: generation)
        }
    }

    /// Starts or stops auditioning one voice sample via `readAloud/sample`.
    /// - Parameters:
    ///   - voice: provider voice identifier (e.g. `"stella"` or `"tide"`).
    ///   - language: audition language tag (`"zh"` or `"en"`).
    ///   - computer: paired computer hosting `readAloud/*`.
    func toggleSample(voice: String, language: String = "zh", computer: SavedComputer) {
        if sampleVoice == voice, samplePhase != .idle {
            stopPlayback(clearNotice: true)
            return
        }
        kept = nil
        stopPlayback(clearNotice: true)
        let generation = UUID()
        playbackGeneration = generation
        sampleVoice = voice
        samplePhase = .loading
        MobileHaptics.selection()
        playbackTask = Task { [weak self] in
            await self?.runSamplePlayback(voice: voice, language: language,
                                          computer: computer, generation: generation)
        }
    }

    /// Persists the preferred read-aloud voice on the Host via `readAloud/configure`.
    /// - Parameters:
    ///   - voice: provider voice identifier.
    ///   - computer: paired computer.
    /// - Returns: `true` when the Host accepted the selection.
    func selectVoice(_ voice: String, computer: SavedComputer) async -> Bool {
        do {
            let transport = try await MobileComposerTransport.open(computer: computer)
            defer { transport.session.invalidateAndCancel() }
            try await transport.configureReadAloud(voice: voice)
            kept = nil
            if status.voices.contains(voice) {
                status = MobileReadAloudStatus(state: status.state, voices: status.voices,
                                               voice: voice, sampleRate: status.sampleRate)
            }
            if readingPhase != .idle || samplePhase != .idle {
                stopPlayback(clearNotice: false)
            }
            return true
        } catch {
            notice = "切换朗读音色失败，请重试"
            return false
        }
    }

    /// Stops playback if it belongs to the session the user is leaving.
    /// - Parameter sessionId: Session being dismissed.
    func leave(sessionId: String) {
        if readingSessionId == sessionId {
            kept = nil
            stopPlayback(clearNotice: true)
        }
        if kept?.sessionId == sessionId {
            kept = nil
        }
    }

    /// Stops active audio playback immediately and releases the audio session.
    func stop() {
        stopPlayback(clearNotice: false)
    }

    /// Stops playback and closes the status observer socket.
    func disconnect() {
        kept = nil
        stopPlayback(clearNotice: true)
        stopStatusObservation()
        status = .unavailable
    }

    private func stopStatusObservation() {
        statusGeneration = UUID()
        statusTask?.cancel()
        statusTask = nil
        statusSocket?.cancel(with: .normalClosure, reason: nil)
        statusSocket = nil
        statusSession?.invalidateAndCancel()
        statusSession = nil
    }

    private func stopPlayback(clearNotice: Bool) {
        playbackGeneration = UUID()
        playbackTask?.cancel()
        playbackTask = nil
        playbackSocket?.cancel(with: .normalClosure, reason: nil)
        playbackSocket = nil
        playbackSession?.invalidateAndCancel()
        playbackSession = nil
        teardownAudio()
        readingSessionId = nil
        readingMessageId = nil
        readingPhase = .idle
        sampleVoice = nil
        samplePhase = .idle
        if clearNotice { notice = nil }
    }

    private func runStatusStream(computer: SavedComputer, generation: UUID) async {
        do {
            let (session, socket) = try await openMuxSocket(computer: computer)
            guard statusGeneration == generation else {
                socket.cancel(with: .normalClosure, reason: nil)
                session.invalidateAndCancel()
                return
            }
            statusSession = session
            statusSocket = socket
            let streamId = "readaloud-follow-" + UUID().uuidString
            try await sendMuxOpen(socket: socket, streamId: streamId, endpoint: "readAloud/follow", args: [:])
            while !Task.isCancelled && statusGeneration == generation {
                let message = try await socket.receive()
                guard statusGeneration == generation else { return }
                let data = extractData(from: message)
                guard let data,
                      let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      frame["streamId"] as? String == streamId,
                      let type = frame["type"] as? String else { continue }
                if type == "item" {
                    if let parsed = MobileReadAloudStatus.parse(frame["value"]) {
                        status = parsed
                    }
                } else if type == "error" || type == "end" {
                    status = .unavailable
                    break
                }
            }
        } catch {
            if statusGeneration == generation {
                status = .unavailable
            }
        }
    }

    private func runMessagePlayback(sessionId: String, messageId: String,
                                    computer: SavedComputer, generation: UUID) async {
        do {
            let plan: MobileReadingPlan
            var startIndex = 0
            if let existing = kept,
               existing.sessionId == sessionId,
               existing.messageId == messageId,
               existing.nextIndex < existing.plan.segments.count {
                plan = existing.plan
                startIndex = existing.nextIndex
            } else {
                kept = nil
                let transport = try await MobileComposerTransport.open(computer: computer)
                defer { transport.session.invalidateAndCancel() }
                plan = try await transport.planReadAloud(sessionId: sessionId, messageId: messageId)
            }
            guard playbackGeneration == generation, !Task.isCancelled else { return }
            guard !plan.segments.isEmpty else {
                stopPlayback(clearNotice: false)
                notice = MobileReadAloudFailure.localizedNotice("no-text")
                return
            }

            try startAudio(sampleRate: plan.sampleRate)
            let (session, socket) = try await openMuxSocket(computer: computer)
            guard playbackGeneration == generation, !Task.isCancelled else {
                socket.cancel(with: .normalClosure, reason: nil)
                session.invalidateAndCancel()
                return
            }
            playbackSession = session
            playbackSocket = socket

            var currentIndex = startIndex
            var receivedAnyAudio = false
            while currentIndex < plan.segments.count {
                guard playbackGeneration == generation, !Task.isCancelled else { return }
                if currentIndex > startIndex {
                    while playbackGeneration == generation, !Task.isCancelled {
                        let buffered = currentBufferedMs
                        if MobilePCMFrameMath.shouldDispatchNext(bufferedMs: buffered,
                                                                 dispatchBelowMs: plan.dispatchBelowMs) {
                            break
                        }
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
                guard playbackGeneration == generation, !Task.isCancelled else { return }
                let segment = plan.segments[currentIndex]
                do {
                    let gotAudio = try await streamAudio(
                        socket: socket,
                        endpoint: "readAloud/synthesize",
                        args: ["request": plan.segmentRequest(sessionId: sessionId,
                                                              messageId: messageId,
                                                              segment: segment)],
                        generation: generation,
                        onFirstAudio: { [weak self] in
                            guard let self, self.playbackGeneration == generation else { return }
                            if self.readingPhase == .loading {
                                self.readingPhase = .playing
                            }
                        })
                    if gotAudio { receivedAnyAudio = true }
                } catch let failure as StreamFailure {
                    handlePlaybackFailure(failure, sessionId: sessionId, messageId: messageId,
                                          plan: plan, failedIndex: currentIndex, generation: generation)
                    return
                }
                currentIndex += 1
            }

            if !receivedAnyAudio {
                stopPlayback(clearNotice: false)
                notice = MobileReadAloudFailure.localizedNotice("no-text")
                return
            }
            await drainAudio(generation: generation)
            if playbackGeneration == generation {
                kept = nil
                stopPlayback(clearNotice: false)
            }
        } catch let failure as MobileComposerFailure {
            guard playbackGeneration == generation else { return }
            let mapped: MobileReadAloudFailure
            if case .hostRejected(let code, _, let detailCode) = failure {
                mapped = MobileReadAloudFailure.classify(errorCode: code, detailCode: detailCode)
            } else {
                mapped = MobileReadAloudFailure.classify(errorCode: nil, detailCode: nil)
            }
            kept = nil
            stopPlayback(clearNotice: false)
            notice = mapped.message
        } catch {
            guard playbackGeneration == generation, !Task.isCancelled else { return }
            stopPlayback(clearNotice: false)
            notice = MobileReadAloudFailure.localizedNotice("failed")
        }
    }

    private func handlePlaybackFailure(_ failure: StreamFailure, sessionId: String, messageId: String,
                                       plan: MobileReadingPlan, failedIndex: Int, generation: UUID) {
        guard playbackGeneration == generation else { return }
        let classified = MobileReadAloudFailure.classify(errorCode: failure.code, detailCode: failure.detailCode)
        if classified.resumable {
            kept = KeptPlan(sessionId: sessionId, messageId: messageId, plan: plan, nextIndex: failedIndex)
        } else {
            kept = nil
        }
        stopPlayback(clearNotice: false)
        notice = classified.message
    }

    private func runSamplePlayback(voice: String, language: String,
                                   computer: SavedComputer, generation: UUID) async {
        do {
            try startAudio(sampleRate: status.sampleRate)
            let (session, socket) = try await openMuxSocket(computer: computer)
            guard playbackGeneration == generation, !Task.isCancelled else {
                socket.cancel(with: .normalClosure, reason: nil)
                session.invalidateAndCancel()
                return
            }
            playbackSession = session
            playbackSocket = socket
            _ = try await streamAudio(
                socket: socket,
                endpoint: "readAloud/sample",
                args: ["request": ["voice": voice, "language": language]],
                generation: generation,
                onFirstAudio: { [weak self] in
                    guard let self, self.playbackGeneration == generation else { return }
                    if self.samplePhase == .loading {
                        self.samplePhase = .playing
                    }
                })
            await drainAudio(generation: generation)
            if playbackGeneration == generation {
                stopPlayback(clearNotice: false)
            }
        } catch let failure as StreamFailure {
            guard playbackGeneration == generation else { return }
            let classified = MobileReadAloudFailure.classify(errorCode: failure.code, detailCode: failure.detailCode)
            stopPlayback(clearNotice: false)
            notice = classified.message
        } catch {
            guard playbackGeneration == generation, !Task.isCancelled else { return }
            stopPlayback(clearNotice: false)
            notice = MobileReadAloudFailure.localizedNotice("failed")
        }
    }

    private func streamAudio(socket: URLSessionWebSocketTask, endpoint: String, args: [String: Any],
                             generation: UUID, onFirstAudio: @escaping @MainActor () -> Void) async throws -> Bool {
        let streamId = "readaloud-" + UUID().uuidString
        try await sendMuxOpen(socket: socket, streamId: streamId, endpoint: endpoint, args: args)
        var receivedAny = false
        while !Task.isCancelled && playbackGeneration == generation {
            let message = try await socket.receive()
            guard playbackGeneration == generation else { return receivedAny }
            guard let data = extractData(from: message),
                  let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  frame["streamId"] as? String == streamId,
                  let type = frame["type"] as? String else { continue }
            if type == "item" {
                if let value = frame["value"] as? [String: Any],
                   let pcmBase64 = value["pcm"] as? String {
                    let samples = MobilePCMFrameMath.decodePCM16ToFloat(pcmBase64)
                    if !samples.isEmpty {
                        scheduleSamples(samples, generation: generation)
                        if !receivedAny {
                            receivedAny = true
                            onFirstAudio()
                        }
                    }
                }
            } else if type == "end" {
                return receivedAny
            } else if type == "error" {
                let err = frame["error"] as? [String: Any]
                let code = err?["code"] as? String
                let details = err?["details"] as? [String: Any]
                let detailCode = details?["code"] as? String
                throw StreamFailure(code: code, detailCode: detailCode)
            }
        }
        return receivedAny
    }

    private var currentBufferedMs: Double {
        let remaining = max(0, scheduledFrames - completedFrames)
        guard activeSampleRate > 0 else { return 0 }
        return (Double(remaining) / Double(activeSampleRate)) * 1000.0
    }

    private func startAudio(sampleRate: Int) throws {
        teardownAudio()
        activeSampleRate = max(8_000, sampleRate)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        try session.setActive(true, options: [])
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: Double(activeSampleRate),
                                         channels: 1,
                                         interleaved: false) else {
            throw NSError(domain: "MobileReadAloudPlayer", code: 1)
        }
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        node.play()
        audioEngine = engine
        playerNode = node
        scheduledFrames = 0
        completedFrames = 0
        pendingBuffers = 0
    }

    private func scheduleSamples(_ samples: [Float], generation: UUID) {
        guard playbackGeneration == generation,
              let node = playerNode,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: Double(activeSampleRate),
                                         channels: 1,
                                         interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            guard let base = source.baseAddress else { return }
            channel.update(from: base, count: samples.count)
        }
        let count = Int64(samples.count)
        scheduledFrames += count
        pendingBuffers += 1
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playbackGeneration == generation else { return }
                self.completedFrames += count
                self.pendingBuffers = max(0, self.pendingBuffers - 1)
            }
        }
        if !node.isPlaying {
            node.play()
        }
    }

    private func drainAudio(generation: UUID) async {
        while playbackGeneration == generation && !Task.isCancelled && pendingBuffers > 0 {
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    private func teardownAudio() {
        playerNode?.stop()
        audioEngine?.stop()
        if let node = playerNode, let engine = audioEngine {
            engine.detach(node)
        }
        playerNode = nil
        audioEngine = nil
        scheduledFrames = 0
        completedFrames = 0
        pendingBuffers = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func openMuxSocket(computer: SavedComputer) async throws -> (URLSession, URLSessionWebSocketTask) {
        guard let origin = URL(string: computer.origin),
              let pairing = URL(string: computer.connectionURL) else {
            throw MobileComposerFailure.unavailable
        }
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpShouldSetCookies = true
        let cookies = await withCheckedContinuation { continuation in
            WKWebsiteDataStore.default().httpCookieStore.getAllCookies {
                continuation.resume(returning: $0)
            }
        }
        for cookie in cookies where cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")) == origin.host {
            configuration.httpCookieStorage?.setCookie(cookie)
        }
        let session = URLSession(configuration: configuration)
        do {
            var pairingRequest = URLRequest(url: pairing)
            pairingRequest.timeoutInterval = 8
            let (_, response) = try await session.data(for: pairingRequest)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw MobileComposerFailure.unavailable
            }
            guard var components = URLComponents(url: origin, resolvingAgainstBaseURL: false) else {
                throw MobileComposerFailure.unavailable
            }
            components.scheme = MobileConnectionAddress.webSocketScheme(for: origin)
            components.path = "/api/remote.mux"
            guard let socketURL = components.url else { throw MobileComposerFailure.unavailable }
            var request = URLRequest(url: socketURL)
            let availableCookies = configuration.httpCookieStorage?.cookies(for: origin) ?? []
            request.setValue(availableCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "),
                             forHTTPHeaderField: "Cookie")
            let socket = session.webSocketTask(with: request)
            socket.maximumMessageSize = 16 * 1_024 * 1_024
            socket.resume()
            return (session, socket)
        } catch {
            session.invalidateAndCancel()
            throw error
        }
    }

    private func sendMuxOpen(socket: URLSessionWebSocketTask, streamId: String,
                             endpoint: String, args: [String: Any]) async throws {
        let opening: [String: Any] = [
            "type": "open",
            "streamId": streamId,
            "endpoint": endpoint,
            "payload": ["args": args],
        ]
        let data = try JSONSerialization.data(withJSONObject: opening)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func extractData(from message: URLSessionWebSocketTask.Message) -> Data? {
        switch message {
        case .string(let text): return Data(text.utf8)
        case .data(let bytes): return bytes
        @unknown default: return nil
        }
    }
}
