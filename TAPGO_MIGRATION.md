# 点点够终端 Desktop 升级记录

本项目最初以 DeepSeek Harness `0.1.7-rc.2` 源码取代旧版 SwiftUI 与 Codex app-server 实现，现已将源码更新至上游 `0.3.0-rc.5`（[发布标签](https://github.com/deepseek-ai/deepseek-harness/releases/tag/dsh-v0.3.0-rc.5)）。应用沿用 `com.tapgo.aicoding`，公开版本及安装包以 [GitHub Releases](https://github.com/chenlaiyi/TapgoAICoding/releases) 为准；旧版源码保留在 Git 标签 `v0.5.319`。

## 上游 0.3.0-rc.5

- 优化 pwsh 工具参数兼容性，执行时支持省略 `description` 参数直接运行命令，并改进前台命令超时转入后台时的状态显示。
- 保留 Tapgo 手机配对、局域网/中继接入、Live Activity、Next Prompts、DeepSeek API Key 余额查询与原生 Cua Driver 电脑控制。上游新增的首次使用提示、30 秒审批超时与 CUA 投屏虚拟指针属于 `ui-cua` / `cua-macos` 路径；Tapgo Desktop 为使用自研 `cua-driver-native` 提供者而默认关闭上游 `ui-cua`。如需启用上游提供者，须同时停用 Tapgo 的 `computer-use` 与 `computer-use-cua-driver-native` 行，避免重复注册 `computerUse`。

## 上游 0.3.0-rc.4

- 优化 Bash 工具参数兼容性，执行时支持省略 `description` 参数直接运行命令。

## 上游 0.3.0-rc.3

- 上游默认启用自动电脑操作（CUA）插件，并优化智能体与用户引导提醒；CUA 投屏预览新增虚拟指针，显示操作移动轨迹和点击位置。Tapgo Desktop 保持上游 `ui-cua` 默认关闭，继续使用自研 `cua-driver-native` 提供者。
- 修复聊天模式在启用插件时额外带入非预期工具的问题，以及 macOS CUA 窗口截图可能选中虚拟指针或流光提示面板的问题。
- 修复 Windows 上 CUA 在操作失败或取消时未完整释放已按下按键和鼠标按钮、将 UWP 临时窗口当作可操作窗口及缩放截图误报尺寸失败的问题。

## 上游 0.3.0-rc.2

- Computer Use 可在插件页的「内置插件配置」中开启，并提供可通过 `dsh --profile cua-mcp` 直接启动的 cua-mcp 官方模板。
- 修复旧版 profile 中弃用的 `agents` 配置导致的启动失败，以及会话面板展开行为可能非预期的问题。

## 上游 0.3.0-rc.1

- 新增代码审阅页面、MCP 与 CLI 连接器（Linear、Notion、腾讯文档、飞书、企业微信、腾讯会议和钉钉）、Web 远程连接设置、会话状态面板、会话已读/未读、DeepSeek 对话导入与聊天模式、插件市场 Git 仓库来源、云端语音输入与朗读、会话续跑、时间线、侧栏对话与 IM 即时通讯插件。
- 改进会话与文件引用、侧栏文件目录树、工作树与本地变更、子智能体体验、PTC 展示、插件管理、通用与模型设置，以及首页、会话加载、流式输出、长会话滚动等整体性能。

## 上游 0.2.3-alpha.4

- 模型目录与默认模型初始化拆分为独立 `models` 远程命名空间（`models/catalog`、`models/initializeDefaultModel`），通用设置新增公开的「开发版」（`develop`）更新渠道并与隐藏的「每日构建」（`nightly`）解耦。
- 目录选择器改为自适应选择与常驻工厂组件，移动远程访问覆盖文件移除旧目录选择器替换项并保留 15 秒 WebSocket 心跳配置；新增 `@deepseek-ai/dsh-remote-config` 远程配置与工具远程执行环境支持。
- 引入会话自动续跑可选扩展（`session-auto-resume`）、IM Telegram 适配器与状态存储、`pi-ai` 1.8.0、会话数据结构 v2 与 macOS Computer Use 前台用户输入仲裁，并保留 Tapgo 手机配对、局域网/中继接入、Live Activity、Next Prompts 与 DeepSeek API Key 余额查询。

## 上游 0.2.3-alpha.3

- 引入实验性 DeepSeek 云端语音识别（`@deepseek-ai/dsh-experimental-voice-input-bundle`）与云端语音朗读（`@deepseek-ai/dsh-read-aloud-bundle`），iOS 配套应用同步接入 `speech/*` 与 `readAloud/*` 远程接口。
- 引入实验性 IM 自动化插件（`@deepseek-ai/dsh-im-bundle`，支持飞书/Lark 与 QQ）以及连接器标签页（`@deepseek-ai/dsh-client-ui-connectors`），可在桌面端与 iOS 插件管理中查看和启停。
- 可续接子智能体（continuable subagent）支持在对话中切换模型、携带图片附件与统一的发送/停止操作，iOS 端同步支持直接进入子智能体完整交互会话。
- 更新桌面端共享纹理帧转发、更新渠道解锁与组合式 Native/PTC 工具注册表，保留 Tapgo 手机配对、局域网/中继接入、Live Activity 推送与 DeepSeek API Key 余额查询。

## 上游 0.2.3-alpha.2

- 浏览器连接使用统一的来源检查和认证提供方。桌面端继续支持手机配对、撤销和本地网络接入。
- DeepSeek API Key 余额查询通过统一凭据服务读取当前配置的密钥，仍使用同一 API 部署读取余额。
- 从源码构建需要 Node.js `^24.22.3 || >=26.13.1`。

## 上游 0.2.2-rc.5

- DeepSeek 模型的内容安全拒答改用 `CONTENT_REFUSED` 错误码并附带拒答原因，此前会显示为 `MALFORMED_RESPONSE`；模型设置新增 `safetyCheck` 开关。
- DeepSeek 模型的网页搜索改为 DeepSeek 服务端搜索，不按次收费；其他模型与未指定路由仍使用 DeepSeek Search API，设置页的搜索提供方新增「自动」。
- 新增实验性「DeepSeek 会话导入」插件，可将 DeepSeek App 或网页版的历史会话导入工作区继续对话；默认不启用，可从插件市场安装。
- 修复桌面端无法创建 LiveShare 分享，以及 Windows 应用内更新失败后无法自动重新打开的问题。

## 新版行为

- 桌面应用、网页入口、图标、URL scheme 和更新源使用 Tapgo 标识。DeepSeek 账户登录及计费仍由 DeepSeek 提供，也可使用独立 API Key。
- 新版会话使用 DSH 的持久化格式与 `$DSH_HOME`。旧版 Tapgo 的 `~/Library/Application Support/Tapgo AICoding/state` 不会被安装程序修改，但旧对话不会自动出现在新版会话列表。
- 当前手机配对、远程对话和公网中继由新的 iOS 配套应用与 Desktop Host 提供。保留旧 App 与数据备份可供查看历史或回退。
- 本次 macOS 发布使用现有 Developer ID 身份签名，尚无 Apple 公证票据。首次从网络下载时，macOS Gatekeeper 可能阻止启动。

## 验证与发布

派生版在隔离的 DSH home 和 Electron 用户数据目录完成真实主界面启动与品牌检查。桌面发布包必须通过打包脚本的运行时自检、签名验证和更新配置校验，再用于安装及更新通道。每台机器安装前保存旧 App；安装后回读版本、签名、进程与真实界面。发布状态以 GitHub Release 和线上更新源回读为准。

上游源码采用 MIT 许可证；分发派生版时保留 `LICENSE` 和第三方声明。
