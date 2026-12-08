# Tapgo Android

[English](README.md) | 中文

Android 应用支持 Android 8.0 及以上版本。原生欢迎页使用桌面端的小点点形象、名称、标语和浅色／深色配色。通过 Mac 或 Windows 提供的 HTTPS 或局域网 HTTP 二维码、粘贴链接或 `dsh-mobile` 深链接配对，并支持可选 HTTPS 中继 `fallback` 自动故障切换与局域网直连自动恢复。扫码在设备本地运行，无需 Google Play 服务。配对链接和自定义电脑名称使用 Android Keystore 密钥加密，保存在应用私有目录，并禁用备份。Web 登录 Cookie 另存于 WebView 存储。重新配对同一来源会保留自定义名称。移除连接只移除保存的配对记录，不删除 Host 数据或已经签发的 Host Cookie。

原生首页展示 Host 的真实会话，支持多电脑快捷切换、搜索、仅看运行中筛选、置顶会话、可折叠项目分组与快速新建、按项目／最近／优先级排序、长按重命名／置顶／归档及连接管理。前台每 15 秒刷新。首页确认使用与 iOS 相同的 `$events` 流：允许一次、拒绝、交给电脑处理，或回答单选／多选问题并填写其他答案。连接每 20 秒发送心跳，重连等待最多 30 秒。进入后台或完整工作区接管交互流时停止该连接。

对话采用原生消息界面，支持 Markdown、流式回复、更早历史分页加载、对话内搜索、带实时作业输出的按轮次执行详情、代码统一 Diff 与交付文件预览、原生工作区文件浏览器、回复赞／踩反馈、分支对话、队列／插话管理、方案与目标模式状态条及草稿持久化。附件支持拍照、多选照片、任意文件上传、历史图片缩略图与全屏查看分享。语音输入支持宿主机／DeepSeek 云端识别（16 kHz 单声道 PCM16 WAV）与安卓本机 `SpeechRecognizer` 回退；助手回复支持流式语音朗读及音色试听切换。子智能体会话原生进入，可续接子智能体支持发送图文文件、停止与独立切模型，单次任务以只读方式展示。插件管理支持启停扩展包并一键安装 `@deepseek-ai/dsh-im-bundle` 接入飞书与 QQ 机器人。完整工作区仍通过限制来源的 WebView 提供。公网明文 HTTP、跨站跳转、混合内容、本地文件加载和原生 JavaScript 桥接均禁用，TLS 错误不会被忽略。

回复完成后，原生对话展示配对 Host 提供的最多三条下一步提示词。点击会追加到已有草稿，保留已选附件并弹出输入键盘，不自动发送。新轮次清除旧建议。任务运行时发送按钮始终可见，可将补充提示词排队或插话；停止按钮独立取消当前轮次。发送成功后，只有尚未改变的已提交文字与附件会被清空。需同时更新手机应用和配对 Host 以启用[生成器](../../packages/session/next-prompts/README.zh.md)；旧 Host 不提供建议。

## 构建

使用 JDK 17、Android SDK 平台 36／构建工具 36.0.0 与固定版本的 Gradle wrapper。配置 `ANDROID_HOME`，或在忽略的 `local.properties` 中填写 `sdk.dir`。运行 `./gradlew testDebugUnitTest assembleDebug lintDebug`。调试 APK 位于 `app/build/outputs/apk/debug/app-debug.apk`，属于测试构建，并非正式发布。`assembleRelease` 从 `TAPGO_ANDROID_SIGNING_PROPERTIES` 指向的外部 Java properties 文件读取 `storeFile`、`storePassword`、`keyAlias` 和 `keyPassword`；未设置该变量时生成未签名 APK，不能作为可安装的正式版本分发。该文件及 keystore 应放在 Git 之外，且仅允许所有者读取。禁止提交签名密钥或密码。应用标识为 `com.tapgo.terminal`。

## 隔离模拟器测试

使用未保存真实配对数据的专用模拟器。仅调试版的网络配置在 `localhost` 信任公开夹具证书；正式构建不包含该证书及信任配置。生成 DNS SAN 包含 `localhost`，IP SAN 包含 `10.0.2.2`、`127.0.0.1` 的自签名夹具证书及私钥，将证书放在 `app/src/debug/res/raw/fixture_ca.pem`，私钥留在 Git 之外。设置 `TAPGO_ANDROID_FIXTURE_KEY` 为私钥路径，并在本目录运行 `node tests/fixture-server.mjs`。服务自动分配主机回环端口，输出就绪状态和已分配端口，使用虚拟令牌与会话。使用 `adb -s <serial> reverse tcp:9443 tcp:<printed-port>` 转发专用模拟器端口，然后运行 `./gradlew connectedDebugAndroidTest`；独立单元测试覆盖链接校验、语音 WAV 编码、朗读规划、子智能体路由、插件目录、队列与投影状态及 Multipart 解析。测试后停止夹具和模拟器。夹具验证 Android 传输与交互回复，不等于真实账号模型执行或实体相机扫码验收。

原生设置分别显示账号余额和 DeepSeek 官方 API 余额，账号未登录时仍可查询 API 余额。API 查询使用已配对 Host 的配置凭据，手机不会接收 API Key。输入框余额随所选提供方切换：账号路由显示账号钱包，其他路由查询各自余额，不回退到账号钱包。凭据缺失、不支持查询或读取失败时显示余额不可用。返回前台、读取设置及对话轮次完成时刷新余额；更换电脑时清除上一台的金额。

连接管理为每台已配对电脑提供明确的编辑、删除入口，断开连接后仍可管理。编辑仅修改本手机显示的名称；连接信息变化时使用新链接重新配对。删除需要确认，只移除本手机保存的配对。编辑或删除其他电脑保留当前连接；删除当前电脑返回连接页面。

新会话和已有会话共用固定的输入框下排操作栏：添加、权限、模型（含思考强度）与余额、语音输入、发送或停止。键盘展开和收起不改变模型与余额的位置；创建会话前即可预览、切换记忆模型及其余额。
