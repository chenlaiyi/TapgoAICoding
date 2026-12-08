import Foundation

/// Curated Chinese presentation metadata and grouping for DSH optional and experimental plugin bundles on iOS.
enum MobilePluginCatalog {
    /// Category shown in the iOS Plugins sheet.
    enum Category: Int, CaseIterable {
        case voiceAndSpeech = 0
        case imAndConnectors = 1
        case productivity = 2
        case other = 3

        var title: String {
            switch self {
            case .voiceAndSpeech: "语音与朗读"
            case .imAndConnectors: "IM 与连接器"
            case .productivity: "效率与协作"
            case .other: "其他插件"
            }
        }
    }

    /// Localized presentation for one known bundle package name.
    struct Presentation: Equatable {
        let title: String
        let summary: String
        let symbol: String
        let category: Category
        let experimental: Bool
        let configHint: String?
    }

    /// Well-known alpha.3 bundle package identifiers referenced by iOS voice, read-aloud, and IM features.
    static let voiceInputBundleName = "@deepseek-ai/dsh-experimental-voice-input-bundle"
    static let readAloudBundleName = "@deepseek-ai/dsh-read-aloud-bundle"
    static let imBundleName = "@deepseek-ai/dsh-im-bundle"
    static let connectorsBundleName = "@deepseek-ai/dsh-client-ui-connectors"

    /// Returns friendly localized presentation for known DSH bundles, falling back gracefully to raw metadata.
    /// - Parameters:
    ///   - packageName: npm bundle package name.
    ///   - rawDescription: optional description returned by `pluginManager/listBundles`.
    /// - Returns: localized presentation metadata.
    static func presentation(for packageName: String, rawDescription: String? = nil) -> Presentation {
        switch packageName {
        case voiceInputBundleName:
            return Presentation(
                title: "云端与本地语音输入",
                summary: "支持 DeepSeek 云端语音识别（账号或 API Key）及本地 SenseVoice，启用后 iPhone 端可直接调用云端识别",
                symbol: "mic.badge.plus",
                category: .voiceAndSpeech,
                experimental: true,
                configHint: nil)
        case readAloudBundleName:
            return Presentation(
                title: "助手回复语音朗读",
                summary: "使用 DeepSeek 云端语音合成按段朗读助手回复，支持海星（女声）与暗潮（男声）音色",
                symbol: "speaker.wave.2.fill",
                category: .voiceAndSpeech,
                experimental: true,
                configHint: nil)
        case imBundleName:
            return Presentation(
                title: "IM 机器人接入（飞书 / QQ）",
                summary: "将飞书/Lark 与 QQ 聊天接入共享智能体会话，支持 /stop、/clear、/status、/compact 等群聊指令",
                symbol: "bubble.left.and.bubble.right.fill",
                category: .imAndConnectors,
                experimental: true,
                configHint: "需在电脑端设置 DSH_FEISHU_APP_ID / DSH_FEISHU_APP_SECRET（或 DSH_QQ_APP_ID / DSH_QQ_APP_SECRET）并在 cordis.patch.yml 配置 sources 与 defaultDispatch。")
        case connectorsBundleName:
            return Presentation(
                title: "连接器中心",
                summary: "在电脑端插件页管理飞书、企微、钉钉、Notion、Linear 等官方连接器与自定义 MCP 服务",
                symbol: "cable.connector",
                category: .imAndConnectors,
                experimental: true,
                configHint: nil)
        case "@deepseek-ai/dsh-office-frame-forwarding-bundle":
            return Presentation(
                title: "Office 文档原生预览",
                summary: "在桌面端渲染原生高分辨率 Office 文档预览帧",
                symbol: "doc.richtext",
                category: .productivity,
                experimental: true,
                configHint: nil)
        case "@deepseek-ai/dsh-experimental-forge-bundle":
            return Presentation(
                title: "GitHub / GitLab 代码评审",
                summary: "支持在对话中拉取、审阅 PR/MR 与 Worktree 并行开发",
                symbol: "arrow.triangle.pull",
                category: .productivity,
                experimental: true,
                configHint: nil)
        case "@deepseek-ai/dsh-experimental-liveshare":
            return Presentation(
                title: "LiveShare 实时分享",
                summary: "生成只读实时链接，与他人同步查看当前会话进展",
                symbol: "person.2.wave.2",
                category: .productivity,
                experimental: true,
                configHint: nil)
        case "@deepseek-ai/dsh-deepseek-chat-import":
            return Presentation(
                title: "DeepSeek 会话导入",
                summary: "将 DeepSeek App 或网页版历史会话导入当前工作区继续对话",
                symbol: "square.and.arrow.down",
                category: .productivity,
                experimental: true,
                configHint: nil)
        case "@deepseek-ai/dsh-cua-bundle":
            return Presentation(
                title: "桌面操控（Computer Use）",
                summary: "允许智能体观察并操作电脑屏幕与原生应用窗口",
                symbol: "macwindow",
                category: .productivity,
                experimental: true,
                configHint: nil)
        default:
            let short = packageName
                .replacingOccurrences(of: "@deepseek-ai/dsh-experimental-", with: "")
                .replacingOccurrences(of: "@deepseek-ai/dsh-", with: "")
            let isExperimental = packageName.contains("experimental")
            return Presentation(
                title: short.isEmpty ? packageName : short,
                summary: rawDescription ?? "",
                symbol: "puzzlepiece.extension",
                category: .other,
                experimental: isExperimental,
                configHint: nil)
        }
    }

    /// Whether the on-demand `@deepseek-ai/dsh-im-bundle` install card should be offered when not already present in the Host list.
    /// - Parameter installedNames: bundle package names returned by `pluginManager/listBundles`.
    /// - Returns: `true` when `@deepseek-ai/dsh-im-bundle` is not yet in `installedNames`.
    static func shouldOfferImInstall(installedNames: Set<String>) -> Bool {
        !installedNames.contains(imBundleName)
    }
}
