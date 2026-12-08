package com.tapgo.terminal;

import java.util.Set;

/** Curated Chinese presentation and grouping for DSH optional and experimental plugin bundles. */
final class PluginCatalog {
    enum Category {
        VOICE_AND_SPEECH("语音与朗读"),
        IM_AND_CONNECTORS("IM 与连接器"),
        PRODUCTIVITY("效率与协作"),
        OTHER("其他插件");

        final String title;
        Category(String title) { this.title = title; }
    }

    static final class Presentation {
        final String title;
        final String summary;
        final Category category;
        final boolean experimental;
        final String configHint;

        Presentation(String title, String summary, Category category, boolean experimental, String configHint) {
            this.title = title;
            this.summary = summary;
            this.category = category;
            this.experimental = experimental;
            this.configHint = configHint;
        }
    }

    static final String VOICE_INPUT_BUNDLE = "@deepseek-ai/dsh-experimental-voice-input-bundle";
    static final String READ_ALOUD_BUNDLE = "@deepseek-ai/dsh-read-aloud-bundle";
    static final String IM_BUNDLE = "@deepseek-ai/dsh-im-bundle";
    static final String CONNECTORS_BUNDLE = "@deepseek-ai/dsh-client-ui-connectors";

    private PluginCatalog() {}

    static Presentation presentation(String packageName, String rawDescription) {
        if (VOICE_INPUT_BUNDLE.equals(packageName)) {
            return new Presentation(
                    "云端与本地语音输入",
                    "支持 DeepSeek 云端语音识别（账号或 API Key）及本地 SenseVoice，启用后手机端可直接调用云端识别",
                    Category.VOICE_AND_SPEECH, true, null);
        }
        if (READ_ALOUD_BUNDLE.equals(packageName)) {
            return new Presentation(
                    "助手回复语音朗读",
                    "使用 DeepSeek 云端语音合成按段朗读助手回复，支持海星（女声）与暗潮（男声）音色",
                    Category.VOICE_AND_SPEECH, true, null);
        }
        if (IM_BUNDLE.equals(packageName)) {
            return new Presentation(
                    "IM 机器人接入（飞书 / QQ）",
                    "将飞书/Lark 与 QQ 聊天接入共享智能体会话，支持 /stop、/clear、/status、/compact 等群聊指令",
                    Category.IM_AND_CONNECTORS, true,
                    "需在电脑端设置 DSH_FEISHU_APP_ID / DSH_FEISHU_APP_SECRET（或 DSH_QQ_APP_ID / DSH_QQ_APP_SECRET）并在 cordis.patch.yml 配置 sources 与 defaultDispatch。");
        }
        if (CONNECTORS_BUNDLE.equals(packageName)) {
            return new Presentation(
                    "连接器中心",
                    "在电脑端插件页管理飞书、企微、钉钉、Notion、Linear 等官方连接器与自定义 MCP 服务",
                    Category.IM_AND_CONNECTORS, true, null);
        }
        if ("@deepseek-ai/dsh-office-frame-forwarding-bundle".equals(packageName)) {
            return new Presentation(
                    "Office 文档原生预览",
                    "在桌面端渲染原生高分辨率 Office 文档预览帧",
                    Category.PRODUCTIVITY, true, null);
        }
        if ("@deepseek-ai/dsh-experimental-forge-bundle".equals(packageName)) {
            return new Presentation(
                    "GitHub / GitLab 代码评审",
                    "支持在对话中拉取、审阅 PR/MR 与 Worktree 并行开发",
                    Category.PRODUCTIVITY, true, null);
        }
        if ("@deepseek-ai/dsh-experimental-liveshare".equals(packageName)) {
            return new Presentation(
                    "LiveShare 实时分享",
                    "生成只读实时链接，与他人同步查看当前会话进展",
                    Category.PRODUCTIVITY, true, null);
        }
        if ("@deepseek-ai/dsh-deepseek-chat-import".equals(packageName)) {
            return new Presentation(
                    "DeepSeek 会话导入",
                    "将 DeepSeek App 或网页版历史会话导入当前工作区继续对话",
                    Category.PRODUCTIVITY, true, null);
        }
        if ("@deepseek-ai/dsh-cua-bundle".equals(packageName)) {
            return new Presentation(
                    "桌面操控（Computer Use）",
                    "允许智能体观察并操作电脑屏幕与原生应用窗口",
                    Category.PRODUCTIVITY, true, null);
        }
        String name = packageName == null ? "" : packageName;
        String shortName = name
                .replace("@deepseek-ai/dsh-experimental-", "")
                .replace("@deepseek-ai/dsh-", "");
        return new Presentation(
                shortName.isEmpty() ? name : shortName,
                rawDescription == null ? "" : rawDescription,
                Category.OTHER,
                name.contains("experimental"),
                null);
    }

    static boolean shouldOfferImInstall(Set<String> installedNames) {
        return installedNames == null || !installedNames.contains(IM_BUNDLE);
    }
}
