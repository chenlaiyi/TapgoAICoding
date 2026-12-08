import AVFoundation
import Combine
import Speech

/// Thread-safe accumulator for 16 kHz mono PCM16 samples captured on the audio render thread.
private final class MobilePCM16Buffer: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [Int16] = []
    private let maxSamples: Int

    init(maxSamples: Int) {
        self.maxSamples = max(1, maxSamples)
        self.samples.reserveCapacity(min(maxSamples, 16_000 * 15))
    }

    /// Appends PCM16 samples up to `maxSamples`.
    /// - Parameter pointer: source Int16 samples.
    /// - Parameter count: number of samples to append.
    /// - Returns: `true` when the buffer has reached `maxSamples`.
    func append(_ pointer: UnsafePointer<Int16>, count: Int) -> Bool {
        guard count > 0 else { return false }
        lock.lock()
        defer { lock.unlock() }
        let remaining = maxSamples - samples.count
        guard remaining > 0 else { return true }
        let take = min(remaining, count)
        samples.append(contentsOf: UnsafeBufferPointer(start: pointer, count: take))
        return samples.count >= maxSamples
    }

    /// Atomically returns and clears all accumulated samples.
    func drain() -> [Int16] {
        lock.lock()
        defer { lock.unlock() }
        let out = samples
        samples.removeAll(keepingCapacity: false)
        return out
    }
}

/// Dictation for the composer supporting both Host/DeepSeek cloud STT (`speech/transcribe`) and Apple on-device dictation.
@MainActor
final class MobileVoiceInput: ObservableObject {
    @Published private(set) var recording = false
    @Published private(set) var starting = false
    @Published private(set) var finalizing = false
    @Published private(set) var startedAt: Date?
    @Published private(set) var activeSourceLabel = "本机识别"
    @Published private(set) var activeIsCloud = false
    private(set) var transcript = ""
    @Published private(set) var error: String?
    /// Invoked when recognition finishes on its own (dictation timeout or max duration) without an explicit stop().
    var onAutoFinalized: ((String) -> Void)?
    /// Latest microphone levels, oldest first; only the recording bar reads this window.
    private(set) var samples: [CGFloat] = Array(repeating: 0, count: 32)

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var finalContinuation: CheckedContinuation<String, Never>?
    private var buffersSinceLevel = 0
    private var cancelled = false

    private var hostSession: (computer: SavedComputer, catalog: MobileSpeechCatalog)?
    private var pcmBuffer: MobilePCM16Buffer?
    private var maxDurationTask: Task<Void, Never>?

    /// Clears any displayed speech-recognition error banner.
    func clearError() {
        error = nil
    }

    /// Starts dictation using either the paired Host's `speech/transcribe` service or Apple on-device recognition.
    /// - Parameters:
    ///   - computer: paired computer to query/transcribe with when Host STT is preferred or required.
    ///   - enginePreference: user's configured `MobileVoiceEngine`.
    ///   - cachedCatalog: optional pre-fetched `speech/catalog` snapshot to avoid startup latency.
    func start(computer: SavedComputer? = nil,
               enginePreference: MobileVoiceEngine = .auto,
               cachedCatalog: MobileSpeechCatalog? = nil) async {
        guard !recording, !starting, !finalizing else { return }
        starting = true
        cancelled = false
        error = nil
        defer { starting = false }

        var catalog = cachedCatalog
        if enginePreference != .onDevice, catalog == nil, let computer {
            catalog = await fetchCatalogQuietly(computer: computer)
        }
        guard !cancelled else { return }

        switch MobileSpeechCatalog.resolveRoute(preference: enginePreference, catalog: catalog) {
        case .unavailable(let reason):
            error = reason
            return
        case .host(let resolvedCatalog):
            guard let computer else {
                await startOnDevice()
                return
            }
            await startHostCapture(computer: computer, catalog: resolvedCatalog)
        case .onDevice:
            await startOnDevice()
        }
    }

    private func fetchCatalogQuietly(computer: SavedComputer) async -> MobileSpeechCatalog? {
        do {
            let transport = try await MobileComposerTransport.open(computer: computer)
            defer { transport.session.invalidateAndCancel() }
            return try await transport.fetchSpeechCatalog(timeout: 4)
        } catch {
            return nil
        }
    }

    private func startHostCapture(computer: SavedComputer, catalog: MobileSpeechCatalog) async {
        guard await requestMicrophonePermission() else {
            error = "需要允许麦克风权限才能语音输入"
            return
        }
        guard !cancelled else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let input = engine.inputNode
            let inputFormat = input.inputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
                  let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                   sampleRate: Double(MobileWaveEncoder.sampleRate),
                                                   channels: 1,
                                                   interleaved: true),
                  let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
                throw NSError(domain: "MobileVoiceInput", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "麦克风格式初始化失败"])
            }
            converter.primeMethod = .none
            let maxByDuration = Int(floor(catalog.maxDurationSeconds * Double(MobileWaveEncoder.sampleRate)))
            let maxByBytes = max(1, (catalog.maxAudioBytes - MobileWaveEncoder.headerBytes) / 2)
            let buffer = MobilePCM16Buffer(maxSamples: max(1, min(maxByDuration, maxByBytes)))
            self.pcmBuffer = buffer
            self.hostSession = (computer, catalog)
            self.activeSourceLabel = catalog.selectedProvider?.shortBadge ?? "DeepSeek 云端"
            self.activeIsCloud = catalog.selectedProvider?.isCloud ?? true
            self.transcript = ""
            self.buffersSinceLevel = 0
            let sampleRatio = Double(MobileWaveEncoder.sampleRate) / inputFormat.sampleRate

            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] inputBuffer, _ in
                let capacity = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * sampleRatio)) + 32
                if let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: max(1, capacity)) {
                    var supplied = false
                    var convError: NSError?
                    let status = converter.convert(to: converted, error: &convError) { _, outStatus in
                        if supplied {
                            outStatus.pointee = .noDataNow
                            return nil
                        }
                        supplied = true
                        outStatus.pointee = .haveData
                        return inputBuffer
                    }
                    if status != .error, convError == nil,
                       converted.frameLength > 0,
                       let channel = converted.int16ChannelData?[0] {
                        _ = buffer.append(channel, count: Int(converted.frameLength))
                    }
                }
                guard let self else { return }
                let level = Self.level(of: inputBuffer)
                Task { @MainActor in
                    self.buffersSinceLevel += 1
                    guard self.buffersSinceLevel % 2 == 0 else { return }
                    self.pushLevel(level)
                }
            }
            engine.prepare()
            try engine.start()
            recording = true
            startedAt = Date()
            MobileHaptics.impact(.medium)
            samples = Array(repeating: 0, count: 32)

            let durationCap = max(2.0, catalog.maxDurationSeconds)
            maxDurationTask?.cancel()
            maxDurationTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(durationCap))
                guard !Task.isCancelled, let self, self.recording, self.hostSession != nil else { return }
                let text = await self.stop()
                if !self.cancelled {
                    self.onAutoFinalized?(text)
                }
            }
        } catch {
            self.error = "无法开始录音：\(error.localizedDescription)"
            finish(keep: false)
        }
    }

    private func startOnDevice() async {
        guard await authorized() else {
            error = "需要允许麦克风与语音识别权限才能语音输入"
            return
        }
        guard !cancelled else { return }
        let recognizer = Self.preferredRecognizer()
        guard let recognizer, recognizer.isAvailable else {
            error = "当前设备暂时无法使用语音识别"
            return
        }
        guard !cancelled else { return }
        activeSourceLabel = "本机识别"
        activeIsCloud = false
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.taskHint = .dictation
            self.request = request
            transcript = ""
            buffersSinceLevel = 0
            let input = engine.inputNode
            let format = input.inputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw NSError(domain: "MobileVoiceInput", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "麦克风输入不可用"])
            }
            input.removeTap(onBus: 0)
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
                request.append(buffer)
                guard let self else { return }
                let level = Self.level(of: buffer)
                Task { @MainActor in
                    self.buffersSinceLevel += 1
                    guard self.buffersSinceLevel % 2 == 0 else { return }
                    self.pushLevel(level)
                }
            }
            engine.prepare()
            try engine.start()
            recording = true
            startedAt = Date()
            MobileHaptics.impact(.medium)
            samples = Array(repeating: 0, count: 32)
            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let result {
                        let transcription = result.bestTranscription
                        self.transcript = MobileVoicePunctuation.punctuated(
                            transcription.segments.map { ($0.substring, $0.timestamp, $0.duration) },
                            fallback: transcription.formattedString)
                        if result.isFinal {
                            let waitingOnStop = self.finalContinuation != nil
                            self.finish(keep: true)
                            if waitingOnStop {
                                self.deliverFinal()
                            } else if !self.cancelled {
                                self.onAutoFinalized?(self.transcript)
                            }
                        }
                    }
                    if error != nil, self.recording || self.finalizing {
                        let waitingOnStop = self.finalContinuation != nil
                        self.finish(keep: true)
                        if waitingOnStop {
                            self.deliverFinal()
                        } else if !self.cancelled {
                            self.onAutoFinalized?(self.transcript)
                        }
                    }
                }
            }
        } catch {
            self.error = "无法开始录音：\(error.localizedDescription)"
            finish(keep: false)
        }
    }

    /// Ends recording and returns the final transcript (transcribing via Host when Host capture was active).
    /// - Returns: the best transcript available when recognition settles.
    func stop() async -> String {
        if let activeHost = hostSession {
            guard recording else { return transcript }
            recording = false
            finalizing = true
            startedAt = nil
            samples = Array(repeating: 0, count: 32)
            maxDurationTask?.cancel()
            maxDurationTask = nil
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            let captured = pcmBuffer?.drain() ?? []
            pcmBuffer = nil
            hostSession = nil
            defer { finalizing = false }

            guard !cancelled else { return "" }
            guard let wav = MobileWaveEncoder.encodePCM16(
                captured,
                maxDurationSeconds: activeHost.catalog.maxDurationSeconds,
                maxAudioBytes: activeHost.catalog.maxAudioBytes) else {
                error = "未录到有效语音，请重试"
                return ""
            }
            do {
                let transport = try await MobileComposerTransport.open(computer: activeHost.computer)
                defer { transport.session.invalidateAndCancel() }
                let text = try await transport.transcribeSpeech(
                    wavData: wav,
                    providerId: activeHost.catalog.selectedProviderId,
                    language: activeHost.catalog.language)
                guard !cancelled else { return "" }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    error = "未识别到文字，请重新说话"
                    return ""
                }
                transcript = trimmed
                return trimmed
            } catch MobileComposerFailure.hostRejected(let code, let message, let detailCode) {
                if !cancelled {
                    error = MobileSpeechCatalog.localizedFailure(
                        errorCode: code, detailCode: detailCode, fallback: message)
                }
                return ""
            } catch {
                if !cancelled {
                    self.error = "语音转写失败，请检查网络连接或切换为本机识别"
                }
                return ""
            }
        }

        guard recording || task != nil else { return transcript }
        recording = false
        finalizing = true
        samples = Array(repeating: 0, count: 32)
        request?.endAudio()
        let text = await withCheckedContinuation { (continuation: CheckedContinuation<String, Never>) in
            finalContinuation = continuation
            Task {
                try? await Task.sleep(for: .milliseconds(1500))
                self.deliverFinal()
            }
        }
        finish(keep: true)
        finalizing = false
        return text
    }

    private func deliverFinal() {
        guard let continuation = finalContinuation else { return }
        finalContinuation = nil
        continuation.resume(returning: transcript)
    }

    /// Ends recording or a pending start and discards the transcript.
    func cancel() {
        cancelled = true
        starting = false
        finalizing = false
        finish(keep: false)
        deliverFinal()
    }

    private func finish(keep: Bool) {
        maxDurationTask?.cancel()
        maxDurationTask = nil
        let wasActive = recording || task != nil || hostSession != nil || pcmBuffer != nil
        guard wasActive else { return }
        recording = false
        startedAt = nil
        samples = Array(repeating: 0, count: 32)
        hostSession = nil
        _ = pcmBuffer?.drain()
        pcmBuffer = nil
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        if !keep { transcript = "" }
    }

    /// Prefers Chinese dictation and falls back to the device locale when unavailable.
    private static func preferredRecognizer() -> SFSpeechRecognizer? {
        if let chinese = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")), chinese.isAvailable {
            return chinese
        }
        return SFSpeechRecognizer()
    }

    /// Level of one tap buffer, normalized between silence and loud speech.
    /// - Parameter buffer: captured microphone buffer.
    /// - Returns: a value between 0 and 1.
    private static func level(of buffer: AVAudioPCMBuffer) -> CGFloat {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }
        var sum: Float = 0
        if let channels = buffer.floatChannelData {
            for index in 0..<frames {
                let sample = channels[0][index]
                sum += sample * sample
            }
        } else if let channels = buffer.int16ChannelData {
            for index in 0..<frames {
                let sample = Float(channels[0][index]) / 32_768
                sum += sample * sample
            }
        } else {
            return 0
        }
        let rms = sqrt(sum / Float(frames))
        // -50 dBFS is silence, -10 dBFS is loud speech.
        let decibels = 20 * log10(max(rms, 1e-7))
        return CGFloat(min(1, max(0, (decibels + 50) / 40)))
    }

    /// Appends one smoothed level to the scrolling waveform.
    /// - Parameter level: normalized level from the current buffer.
    private func pushLevel(_ level: CGFloat) {
        guard recording else { return }
        let previous = samples.last ?? 0
        let smoothed = previous * 0.35 + level * 0.65
        samples.removeFirst()
        samples.append(smoothed)
    }

    private func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            AVAudioSession.sharedInstance().requestRecordPermission { allowed in
                continuation.resume(returning: allowed)
            }
        }
    }

    private func authorized() async -> Bool {
        let speech = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
        guard speech else { return false }
        return await requestMicrophonePermission()
    }
}
