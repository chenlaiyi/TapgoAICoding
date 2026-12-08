import Foundation

/// Live state of one read-aloud control (message or voice audition).
enum MobileReadAloudPhase: String, Equatable {
    case idle
    case loading
    case playing
}

/// Availability and voice roster reported by `readAloud/follow`.
struct MobileReadAloudStatus: Equatable {
    enum Availability: String, Equatable {
        case ready
        case signInRequired = "sign-in-required"
        case unavailable
    }

    let state: Availability
    let voices: [String]
    let voice: String
    let sampleRate: Int

    var isReady: Bool { state == .ready }

    static let unavailable = MobileReadAloudStatus(state: .unavailable, voices: [], voice: "", sampleRate: 24_000)

    /// Parses a `readAloud/follow` snapshot dictionary.
    /// - Parameter wire: raw JSON value yielded by the `readAloud/follow` stream.
    /// - Returns: decoded status, or `nil` when malformed.
    static func parse(_ wire: Any?) -> MobileReadAloudStatus? {
        guard let object = wire as? [String: Any],
              let rawState = object["state"] as? String,
              let state = Availability(rawValue: rawState) else {
            return nil
        }
        let synthesis = object["synthesis"] as? [String: Any]
        let voices = synthesis?["voices"] as? [String] ?? []
        let voice = synthesis?["voice"] as? String ?? voices.first ?? ""
        let sampleRate = (synthesis?["sampleRate"] as? Int)
            ?? (synthesis?["sampleRate"] as? Double).map(Int.init)
            ?? 24_000
        return MobileReadAloudStatus(
            state: state,
            voices: voices,
            voice: voice,
            sampleRate: max(8_000, sampleRate))
    }

    /// Localized Chinese label matching upstream `client-ui-read-aloud/src/client/locales.ts`.
    /// - Parameter id: provider voice identifier (for example `"stella"` or `"tide"`).
    /// - Returns: user-facing Chinese voice label.
    static func localizedVoiceName(_ id: String) -> String {
        switch id {
        case "stella": return "海星（女声）"
        case "tide": return "暗潮（男声）"
        default: return id
        }
    }
}

/// Half-open UTF-16 segment range returned by `readAloud/plan`.
struct MobileReadingSegment: Equatable {
    let start: Int
    let end: Int
}

/// Complete reading plan returned by `readAloud/plan`.
struct MobileReadingPlan: Equatable {
    let seq: Int
    let segments: [MobileReadingSegment]
    let dispatchBelowMs: Double
    let sampleRate: Int
    let voice: String

    /// Parses one `readAloud/plan` response dictionary.
    /// - Parameter wire: raw JSON value from `readAloud/plan`.
    /// - Returns: decoded reading plan, or `nil` when malformed.
    static func parse(_ wire: Any?) -> MobileReadingPlan? {
        guard let object = wire as? [String: Any],
              let seq = (object["seq"] as? Int) ?? (object["seq"] as? Double).map(Int.init),
              let rawSegments = object["segments"] as? [[String: Any]],
              let voice = object["voice"] as? String, !voice.isEmpty else {
            return nil
        }
        let segments: [MobileReadingSegment] = rawSegments.compactMap { row in
            guard let start = (row["start"] as? Int) ?? (row["start"] as? Double).map(Int.init),
                  let end = (row["end"] as? Int) ?? (row["end"] as? Double).map(Int.init),
                  end > start else { return nil }
            return MobileReadingSegment(start: start, end: end)
        }
        let dispatchBelowMs = (object["dispatchBelowMs"] as? Double)
            ?? (object["dispatchBelowMs"] as? Int).map(Double.init)
            ?? 15_000
        let sampleRate = (object["sampleRate"] as? Int)
            ?? (object["sampleRate"] as? Double).map(Int.init)
            ?? 24_000
        return MobileReadingPlan(
            seq: seq,
            segments: segments,
            dispatchBelowMs: max(500, dispatchBelowMs),
            sampleRate: max(8_000, sampleRate),
            voice: voice)
    }

    /// Builds the `readAloud/synthesize` wire arguments for one segment of this plan.
    /// - Parameters:
    ///   - sessionId: owning Session id.
    ///   - messageId: assistant message id.
    ///   - segment: one segment from `self.segments`.
    /// - Returns: `request` payload dictionary for `readAloud/synthesize`.
    func segmentRequest(sessionId: String, messageId: String, segment: MobileReadingSegment) -> [String: Any] {
        [
            "sessionId": sessionId,
            "messageId": messageId,
            "seq": seq,
            "start": segment.start,
            "end": segment.end,
            "voice": voice,
        ]
    }
}

/// Failure classification and localized notices matching `packages/experimental/client-ui-read-aloud`.
struct MobileReadAloudFailure: Equatable {
    let kind: String
    /// Whether the failure may pass on retry, so the interrupted segment index should be kept for continuation.
    let resumable: Bool
    let message: String

    private static let passingCodes: Set<String> = [
        "rate-limited", "service-unavailable", "timeout", "service-error",
    ]

    /// Classifies a RemoteError from `readAloud/plan`, `readAloud/synthesize`, or `readAloud/sample`.
    /// - Parameters:
    ///   - errorCode: RemoteError code, or `nil` for transport/network interruption.
    ///   - detailCode: optional `SynthesisFailureCode` in `error.details.code`.
    /// - Returns: structured notice and resumability flag.
    static func classify(errorCode: String?, detailCode: String?) -> MobileReadAloudFailure {
        if let errorCode, errorCode != "readAloud/synthesis-failed" {
            return MobileReadAloudFailure(kind: "failed", resumable: false, message: localizedNotice("failed"))
        }
        guard let detailCode, !detailCode.isEmpty else {
            return MobileReadAloudFailure(kind: "failed", resumable: true, message: localizedNotice("failed"))
        }
        return MobileReadAloudFailure(
            kind: detailCode,
            resumable: passingCodes.contains(detailCode),
            message: localizedNotice(detailCode))
    }

    static func localizedNotice(_ kind: String) -> String {
        switch kind {
        case "no-text": return "这条回复没有可朗读的文字"
        case "rate-limited": return "语音合成请求过于频繁，稍后再次点击朗读按钮可继续"
        case "service-unavailable": return "语音合成服务暂时不可用，稍后再次点击朗读按钮可继续"
        case "timeout": return "语音合成超时，再次点击朗读按钮可继续"
        case "service-error": return "语音合成出错，再次点击朗读按钮可继续"
        case "sign-in-required": return "朗读需要登录 DeepSeek 账号或配置 API Key"
        case "api-key-invalid": return "DeepSeek API Key 无效，请在电脑端模型设置中更换"
        case "quota-exceeded": return "DeepSeek 账户余额不足，无法继续朗读"
        case "text-rejected": return "这段内容无法朗读"
        default: return "朗读中断，再次点击朗读按钮可继续"
        }
    }
}

/// Pure math helpers for streaming 16-bit little-endian mono PCM playback and segment pacing.
enum MobilePCMFrameMath {
    /// Bytes per mono 16-bit PCM sample.
    static let sampleBytes = 2

    /// Number of complete Int16 samples in a raw PCM chunk (ignores any trailing odd byte safely).
    /// - Parameter byteCount: decoded byte length.
    /// - Returns: whole sample frame count.
    static func frameCount(byteCount: Int) -> Int {
        max(0, byteCount) / sampleBytes
    }

    /// Playback duration in milliseconds of one mono PCM16 chunk.
    /// - Parameters:
    ///   - byteCount: decoded PCM byte count.
    ///   - sampleRate: samples per second (typically 24,000 Hz for DeepSeek TTS).
    /// - Returns: duration in milliseconds.
    static func durationMs(byteCount: Int, sampleRate: Int) -> Double {
        guard sampleRate > 0 else { return 0 }
        let frames = frameCount(byteCount: byteCount)
        return (Double(frames) / Double(sampleRate)) * 1000.0
    }

    /// Whether the reader should dispatch the next synthesis segment based on remaining unplayed audio.
    /// - Parameters:
    ///   - bufferedMs: milliseconds of received audio not yet played.
    ///   - dispatchBelowMs: plan pacing threshold in milliseconds.
    /// - Returns: `true` when unplayed audio is at or below the dispatch threshold.
    static func shouldDispatchNext(bufferedMs: Double, dispatchBelowMs: Double) -> Bool {
        bufferedMs <= dispatchBelowMs
    }

    /// Decodes a base64 `AudioFrame.pcm` payload into normalized Float32 mono samples in `[-1, 1]`.
    /// - Parameter base64: base64 string of signed 16-bit little-endian PCM bytes.
    /// - Returns: Float32 samples, or empty array when invalid/empty.
    static func decodePCM16ToFloat(_ base64: String) -> [Float] {
        guard let data = Data(base64Encoded: base64) else { return [] }
        let count = frameCount(byteCount: data.count)
        guard count > 0 else { return [] }
        var output = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for index in 0..<count {
                let lo = UInt16(base[index * 2])
                let hi = UInt16(base[index * 2 + 1]) << 8
                let sample = Int16(bitPattern: lo | hi)
                output[index] = Float(sample) / 32_768.0
            }
        }
        return output
    }
}
