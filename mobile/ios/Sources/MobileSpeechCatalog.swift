import Foundation

/// User preference for which speech-to-text engine the iOS voice button uses.
enum MobileVoiceEngine: String, CaseIterable, Codable, Equatable {
    /// Prefer Host speech-to-text (DeepSeek cloud / local SenseVoice) when ready, otherwise iPhone dictation.
    case auto
    /// Require the paired computer's `speech/transcribe` service (DeepSeek cloud or SenseVoice).
    case host
    /// Always use Apple on-device `SFSpeechRecognizer`.
    case onDevice

    var title: String {
        switch self {
        case .auto: "自动（优先云端）"
        case .host: "仅宿主机 / 云端"
        case .onDevice: "仅 iPhone 本地"
        }
    }

    var subtitle: String {
        switch self {
        case .auto: "电脑已启用语音输入插件时优先使用 DeepSeek 云端识别，否则自动使用 iPhone 本地听写"
        case .host: "通过已配对电脑的语音输入插件（DeepSeek 云端或 SenseVoice）转写录音"
        case .onDevice: "始终使用 iPhone 本机系统语音识别，不向电脑发送音频"
        }
    }
}

/// One transcription provider reported by the Host's `speech/catalog` endpoint.
struct MobileSpeechProviderView: Equatable {
    let id: String
    let name: String
    /// `"cloud"` or `"host-local"`.
    let location: String
    let languages: [String]
    /// `"ready"`, `"standby"`, `"waking"`, `"unprepared"`, `"unavailable"`, `"downloading"`, `"checking"`, `"loading"`, `"failed"`, etc.
    let phase: String
    let unavailableReason: String?

    var isCloud: Bool { location == "cloud" }

    /// Matches upstream `canRecord(provider)`: ready, standby, or waking can accept recordings without setup.
    var canRecord: Bool {
        phase == "ready" || phase == "standby" || phase == "waking"
    }

    var shortBadge: String {
        if isCloud { return "\(name) 云端" }
        return "\(name) 宿主机"
    }
}

/// Snapshot decoded from `speech/catalog` or `speech/follow`.
struct MobileSpeechCatalog: Equatable {
    let providers: [MobileSpeechProviderView]
    let selectionMode: String
    let selectedProviderId: String
    let language: String
    let maxAudioBytes: Int
    let maxDurationSeconds: Double

    /// Currently active Host provider matching `selectedProviderId`.
    var selectedProvider: MobileSpeechProviderView? {
        providers.first(where: { $0.id == selectedProviderId })
    }

    /// Whether the Host can accept a `speech/transcribe` recording right now.
    var canRecordOnHost: Bool {
        selectedProvider?.canRecord == true
    }

    /// Parses one `speech/catalog` JSON dictionary.
    /// - Parameter wire: raw JSON value returned by `speech/catalog`.
    /// - Returns: decoded catalog, or `nil` when malformed.
    static func parse(_ wire: Any?) -> MobileSpeechCatalog? {
        guard let object = wire as? [String: Any],
              let rawProviders = object["providers"] as? [[String: Any]],
              let selection = object["selection"] as? [String: Any],
              let selectedProviderId = selection["providerId"] as? String,
              !selectedProviderId.isEmpty else {
            return nil
        }
        let providers: [MobileSpeechProviderView] = rawProviders.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty,
                  let name = row["name"] as? String, !name.isEmpty,
                  let location = row["location"] as? String else { return nil }
            let languages = row["languages"] as? [String] ?? ["auto"]
            let preparation = row["preparation"] as? [String: Any]
            let phase = preparation?["phase"] as? String ?? "unprepared"
            let reason = preparation?["reason"] as? String
            return MobileSpeechProviderView(
                id: id, name: name, location: location, languages: languages,
                phase: phase, unavailableReason: reason)
        }
        let mode = selection["mode"] as? String ?? "auto"
        let language = selection["language"] as? String ?? "auto"
        let maxAudioBytes = (object["maxAudioBytes"] as? Int)
            ?? (object["maxAudioBytes"] as? Double).map(Int.init)
            ?? (4 * 1024 * 1024)
        let maxDurationSeconds = (object["maxDurationSeconds"] as? Double)
            ?? (object["maxDurationSeconds"] as? Int).map(Double.init)
            ?? 120
        return MobileSpeechCatalog(
            providers: providers,
            selectionMode: mode,
            selectedProviderId: selectedProviderId,
            language: language,
            maxAudioBytes: max(46, maxAudioBytes),
            maxDurationSeconds: max(1, maxDurationSeconds))
    }

    /// Decides whether voice recording should use Host transcription or Apple on-device dictation.
    /// - Parameters:
    ///   - preference: user's configured `MobileVoiceEngine`.
    ///   - catalog: latest Host `speech/catalog` snapshot, or `nil` when the plugin is absent or unreachable.
    /// - Returns: `.host(catalog)` when Host STT should be used, `.onDevice` for local dictation, or `.unavailable(reason)` when `.host` was explicitly forced but unavailable.
    enum Route: Equatable {
        case host(MobileSpeechCatalog)
        case onDevice
        case unavailable(String)
    }

    static func resolveRoute(preference: MobileVoiceEngine, catalog: MobileSpeechCatalog?) -> Route {
        switch preference {
        case .onDevice:
            return .onDevice
        case .auto:
            if let catalog, catalog.canRecordOnHost {
                return .host(catalog)
            }
            return .onDevice
        case .host:
            guard let catalog else {
                return .unavailable("电脑端尚未启用语音输入插件，请在插件中开启「语音输入」或切换为自动/本机识别")
            }
            if catalog.canRecordOnHost {
                return .host(catalog)
            }
            if catalog.selectedProvider?.unavailableReason == "sign-in-required" {
                return .unavailable("DeepSeek 云端语音识别需要登录 DeepSeek 账号或配置 API Key")
            }
            return .unavailable("电脑端语音识别服务尚未就绪，请在电脑端完成准备或切换为本机识别")
        }
    }

    /// Maps Host `speech/transcription-failed` / `speech/invalid-audio` errors to localized Chinese messages.
    /// - Parameters:
    ///   - errorCode: top-level RemoteError code (e.g., `"speech/transcription-failed"`).
    ///   - detailCode: optional nested `details.code` from `SpeechFailureCode`.
    ///   - fallback: optional server message.
    /// - Returns: actionable Chinese message.
    static func localizedFailure(errorCode: String, detailCode: String?, fallback: String?) -> String {
        if errorCode == "speech/invalid-audio" {
            return "录音格式或时长超出服务限制，请缩短录音后重试"
        }
        switch detailCode {
        case "sign-in-required":
            return "DeepSeek 云端识别需要登录账号或配置 API Key"
        case "api-key-invalid":
            return "DeepSeek API Key 无效，请在电脑端模型设置中更换"
        case "rate-limited":
            return "语音识别请求过于频繁，请稍后重试"
        case "quota-exceeded":
            return "DeepSeek 账户余额不足，请充值或改用本机识别"
        case "service-unavailable":
            return "云端语音识别服务暂时不可用，请稍后重试或改用本机识别"
        case "invalid-audio":
            return "录音内容无法识别，请重新录制"
        case "timeout":
            return "云端语音识别超时，请稍后重试"
        case "service-error":
            return "云端语音识别出错，请稍后重试"
        default:
            if let fallback, !fallback.isEmpty {
                return "语音识别失败：\(fallback)"
            }
            return "语音识别失败，请重试"
        }
    }
}

/// Encodes 16 kHz mono PCM16 samples into the canonical 44-byte RIFF WAV format verified by `dsh-experimental-speech-to-text`.
enum MobileWaveEncoder {
    /// Canonical sample rate accepted by `validateWave`.
    static let sampleRate: UInt32 = 16_000
    /// Canonical byte rate (16000 Hz * 1 channel * 2 bytes/sample).
    static let byteRate: UInt32 = 32_000
    /// Canonical WAV header size in bytes.
    static let headerBytes = 44

    /// Encodes 16 kHz mono Int16 samples into canonical little-endian WAV bytes.
    /// - Parameters:
    ///   - samples: 16 kHz mono signed 16-bit PCM samples.
    ///   - maxDurationSeconds: optional upper duration cap matching `SpeechCatalog.maxDurationSeconds`.
    ///   - maxAudioBytes: optional upper byte cap matching `SpeechCatalog.maxAudioBytes`.
    /// - Returns: complete WAV bytes, or `nil` when there are no samples.
    static func encodePCM16(_ samples: [Int16], maxDurationSeconds: Double? = nil, maxAudioBytes: Int? = nil) -> Data? {
        guard !samples.isEmpty else { return nil }
        var limit = samples.count
        if let maxDurationSeconds, maxDurationSeconds > 0 {
            let maxByDuration = Int(floor(maxDurationSeconds * Double(sampleRate)))
            limit = min(limit, max(1, maxByDuration))
        }
        if let maxAudioBytes, maxAudioBytes >= headerBytes + 2 {
            let maxByBytes = (maxAudioBytes - headerBytes) / 2
            limit = min(limit, max(1, maxByBytes))
        }
        guard limit > 0 else { return nil }
        let dataBytes = UInt32(limit * 2)
        let chunkSize = UInt32(36) + dataBytes
        var data = Data()
        data.reserveCapacity(headerBytes + Int(dataBytes))
        data.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendUInt32LE(chunkSize, to: &data)
        data.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        data.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendUInt32LE(16, to: &data)         // PCM fmt subchunk size
        appendUInt16LE(1, to: &data)          // PCM format
        appendUInt16LE(1, to: &data)          // mono
        appendUInt32LE(sampleRate, to: &data) // 16000 Hz
        appendUInt32LE(byteRate, to: &data)   // 32000 bytes/sec
        appendUInt16LE(2, to: &data)          // block align
        appendUInt16LE(16, to: &data)         // bits per sample
        data.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendUInt32LE(dataBytes, to: &data)
        for index in 0..<limit {
            var le = samples[index].littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        return data
    }

    /// Converts mono floating-point samples in `[-1, 1]` to Int16 PCM and encodes canonical WAV bytes.
    /// - Parameters:
    ///   - samples: 16 kHz mono Float samples.
    ///   - maxDurationSeconds: optional duration cap.
    ///   - maxAudioBytes: optional total WAV byte cap.
    /// - Returns: complete WAV bytes, or `nil` when empty.
    static func encodeFloat(_ samples: [Float], maxDurationSeconds: Double? = nil, maxAudioBytes: Int? = nil) -> Data? {
        guard !samples.isEmpty else { return nil }
        let pcm: [Int16] = samples.map { raw in
            let clamped = max(-1.0, min(1.0, raw))
            let scaled = (clamped * (clamped < 0 ? 32_768.0 : 32_767.0)).rounded()
            return Int16(max(Float(Int16.min), min(Float(Int16.max), scaled)))
        }
        return encodePCM16(pcm, maxDurationSeconds: maxDurationSeconds, maxAudioBytes: maxAudioBytes)
    }

    /// Validates that `data` matches the exact Host `validateWave` contract.
    /// - Parameters:
    ///   - data: candidate WAV bytes.
    ///   - maxDurationSeconds: maximum admitted recording duration in seconds.
    /// - Returns: duration in seconds when valid, otherwise `nil`.
    static func validateWave(_ data: Data, maxDurationSeconds: Double = 120) -> Double? {
        guard data.count >= 46 else { return nil }
        let bytes = [UInt8](data)
        guard Array(bytes[0..<4]) == Array("RIFF".utf8),
              Array(bytes[8..<12]) == Array("WAVE".utf8),
              Array(bytes[12..<16]) == Array("fmt ".utf8),
              Array(bytes[36..<40]) == Array("data".utf8) else { return nil }
        let riffSize = readUInt32LE(bytes, at: 4)
        let fmtSize = readUInt32LE(bytes, at: 16)
        let audioFormat = readUInt16LE(bytes, at: 20)
        let channels = readUInt16LE(bytes, at: 22)
        let rate = readUInt32LE(bytes, at: 24)
        let byteRate = readUInt32LE(bytes, at: 28)
        let blockAlign = readUInt16LE(bytes, at: 32)
        let bits = readUInt16LE(bytes, at: 34)
        let dataSize = readUInt32LE(bytes, at: 40)
        guard fmtSize == 16, audioFormat == 1, channels == 1,
              rate == sampleRate, byteRate == self.byteRate,
              blockAlign == 2, bits == 16,
              Int(riffSize) == bytes.count - 8,
              Int(dataSize) == bytes.count - 44,
              (bytes.count - 44) % 2 == 0 else { return nil }
        let seconds = Double(bytes.count - 44) / Double(self.byteRate)
        guard seconds <= maxDurationSeconds else { return nil }
        return seconds
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readUInt16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }
}
