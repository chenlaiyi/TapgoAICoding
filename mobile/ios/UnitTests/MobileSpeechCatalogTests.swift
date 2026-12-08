import Foundation
import XCTest

final class MobileSpeechCatalogTests: XCTestCase {
    func testParsesCatalogAndResolvesAutoHostAndOnDeviceRoutes() throws {
        let raw: [String: Any] = [
            "providers": [
                [
                    "id": "deepseek-cloud",
                    "name": "DeepSeek",
                    "location": "cloud",
                    "languages": ["auto", "zh", "en"],
                    "preparation": ["phase": "ready"],
                ],
                [
                    "id": "sensevoice",
                    "name": "SenseVoice",
                    "location": "host-local",
                    "languages": ["auto", "zh"],
                    "preparation": ["phase": "unprepared"],
                ],
            ],
            "selection": [
                "mode": "auto",
                "providerId": "deepseek-cloud",
                "language": "zh",
            ],
            "maxAudioBytes": 4_194_304,
            "maxDurationSeconds": 120,
        ]
        let catalog = try XCTUnwrap(MobileSpeechCatalog.parse(raw))
        XCTAssertEqual(catalog.providers.count, 2)
        XCTAssertTrue(catalog.canRecordOnHost)
        XCTAssertEqual(catalog.selectedProvider?.shortBadge, "DeepSeek 云端")
        XCTAssertEqual(MobileSpeechCatalog.resolveRoute(preference: .auto, catalog: catalog), .host(catalog))
        XCTAssertEqual(MobileSpeechCatalog.resolveRoute(preference: .host, catalog: catalog), .host(catalog))
        XCTAssertEqual(MobileSpeechCatalog.resolveRoute(preference: .onDevice, catalog: catalog), .onDevice)
        XCTAssertEqual(MobileSpeechCatalog.resolveRoute(preference: .auto, catalog: nil), .onDevice)

        if case .unavailable(let message) = MobileSpeechCatalog.resolveRoute(preference: .host, catalog: nil) {
            XCTAssertTrue(message.contains("语音输入"))
        } else {
            XCTFail("Host-only preference without a catalog must return unavailable")
        }

        let unreadyRaw: [String: Any] = [
            "providers": [[
                "id": "deepseek-cloud",
                "name": "DeepSeek",
                "location": "cloud",
                "preparation": ["phase": "unavailable", "reason": "sign-in-required"],
            ]],
            "selection": ["mode": "auto", "providerId": "deepseek-cloud", "language": "auto"],
        ]
        let unready = try XCTUnwrap(MobileSpeechCatalog.parse(unreadyRaw))
        XCTAssertFalse(unready.canRecordOnHost)
        XCTAssertEqual(MobileSpeechCatalog.resolveRoute(preference: .auto, catalog: unready), .onDevice)
        if case .unavailable(let message) = MobileSpeechCatalog.resolveRoute(preference: .host, catalog: unready) {
            XCTAssertTrue(message.contains("登录"))
        } else {
            XCTFail("Sign-in-required Host provider must surface sign-in message")
        }
    }

    func testWaveEncoderProducesCanonical16kHzMonoPCM16AndRespectsCaps() throws {
        XCTAssertNil(MobileWaveEncoder.encodePCM16([]))
        let samples = (0..<16_000).map { Int16(($0 % 200) - 100) }
        let wav = try XCTUnwrap(MobileWaveEncoder.encodePCM16(samples))
        XCTAssertEqual(wav.count, 44 + 32_000)
        let seconds = try XCTUnwrap(MobileWaveEncoder.validateWave(wav))
        XCTAssertEqual(seconds, 1.0, accuracy: 0.0001)

        let cappedByDuration = try XCTUnwrap(MobileWaveEncoder.encodePCM16(samples, maxDurationSeconds: 0.25))
        XCTAssertEqual(cappedByDuration.count, 44 + 8_000)
        XCTAssertNotNil(MobileWaveEncoder.validateWave(cappedByDuration, maxDurationSeconds: 0.25))

        let cappedByBytes = try XCTUnwrap(MobileWaveEncoder.encodePCM16(samples, maxAudioBytes: 144))
        XCTAssertEqual(cappedByBytes.count, 144)
        XCTAssertNotNil(MobileWaveEncoder.validateWave(cappedByBytes))

        let floatWav = try XCTUnwrap(MobileWaveEncoder.encodeFloat([-1.5, 0.0, 0.5, 1.5]))
        XCTAssertEqual(floatWav.count, 44 + 8)
        XCTAssertNotNil(MobileWaveEncoder.validateWave(floatWav))

        // Corrupt header must fail validation.
        var corrupted = wav
        corrupted[0] = 0x00
        XCTAssertNil(MobileWaveEncoder.validateWave(corrupted))
    }

    func testMapsSpeechFailureCodesToActionableChinese() {
        XCTAssertTrue(MobileSpeechCatalog.localizedFailure(errorCode: "speech/invalid-audio", detailCode: nil, fallback: nil).contains("格式或时长"))
        XCTAssertTrue(MobileSpeechCatalog.localizedFailure(errorCode: "speech/transcription-failed", detailCode: "sign-in-required", fallback: nil).contains("登录"))
        XCTAssertTrue(MobileSpeechCatalog.localizedFailure(errorCode: "speech/transcription-failed", detailCode: "quota-exceeded", fallback: nil).contains("余额不足"))
        XCTAssertTrue(MobileSpeechCatalog.localizedFailure(errorCode: "speech/transcription-failed", detailCode: "rate-limited", fallback: nil).contains("频繁"))
        XCTAssertTrue(MobileSpeechCatalog.localizedFailure(errorCode: "speech/transcription-failed", detailCode: nil, fallback: "upstream down").contains("upstream down"))
    }
}
