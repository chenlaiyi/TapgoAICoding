import Foundation
import XCTest

final class MobilePluginCatalogTests: XCTestCase {
    func testLocalizesAlpha3VoiceReadAloudImAndConnectorBundles() {
        let voice = MobilePluginCatalog.presentation(for: MobilePluginCatalog.voiceInputBundleName)
        XCTAssertEqual(voice.category, .voiceAndSpeech)
        XCTAssertTrue(voice.title.contains("语音"))
        XCTAssertTrue(voice.experimental)

        let readAloud = MobilePluginCatalog.presentation(for: MobilePluginCatalog.readAloudBundleName)
        XCTAssertEqual(readAloud.category, .voiceAndSpeech)
        XCTAssertTrue(readAloud.title.contains("朗读"))

        let im = MobilePluginCatalog.presentation(for: MobilePluginCatalog.imBundleName)
        XCTAssertEqual(im.category, .imAndConnectors)
        XCTAssertTrue(im.title.contains("飞书"))
        XCTAssertNotNil(im.configHint)

        let connectors = MobilePluginCatalog.presentation(for: MobilePluginCatalog.connectorsBundleName)
        XCTAssertEqual(connectors.category, .imAndConnectors)

        let unknown = MobilePluginCatalog.presentation(for: "@deepseek-ai/dsh-custom-thing", rawDescription: "Custom desc")
        XCTAssertEqual(unknown.category, .other)
        XCTAssertEqual(unknown.title, "custom-thing")
        XCTAssertEqual(unknown.summary, "Custom desc")
        XCTAssertFalse(unknown.experimental)
    }

    func testOffersImInstallOnlyWhenImBundleIsAbsent() {
        XCTAssertTrue(MobilePluginCatalog.shouldOfferImInstall(installedNames: [
            MobilePluginCatalog.voiceInputBundleName,
            MobilePluginCatalog.readAloudBundleName,
        ]))
        XCTAssertFalse(MobilePluginCatalog.shouldOfferImInstall(installedNames: [
            MobilePluginCatalog.voiceInputBundleName,
            MobilePluginCatalog.imBundleName,
        ]))
    }
}
