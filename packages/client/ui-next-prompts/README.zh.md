---
description: "在桌面端输入框内灰色展示上下文建议提示词并支持按 Tab 键接受，移动端 Web 保留点击按钮，不自动发送。"
kind: "package-reference"
---

# @deepseek-ai/dsh-client-ui-next-prompts

[English](README.md) | 中文

## 概述

在桌面端空输入框内以默认灰色展示最新已完成回复的建议提示词，并在末尾附带“按 Tab 键接受”提示；移动端 Web 仍在回复下方显示可点击按钮。按下 Tab 键（或移动端点击按钮）只会把建议填入输入框，不会自动发送，由用户编辑并明确发送。

## 目录

- [使用此包](#use-this-package)
- [理解实现](#understand-the-implementation)
- [模型体验](#model-experience)
- [已知限制与后续工作](#known-limitations-and-deferred-work)
- [开发备注](#dev-note)

<a id="use-this-package"></a>
## 使用此包

Web bundle 将此浏览器插件与[主机生成器](../../session/next-prompts/README.zh.md)一起挂载。推荐使用用户的语言。在桌面端，空输入框内以默认灰色显示建议提示词并在其后紧跟本地化 Tab 提示，长建议自动换行撑高且不截断，开始输入时立即隐藏，按下未加修饰键的 `Tab` 会将其接受为草稿并保持编辑器聚焦。在移动端 Web，按钮在窄屏下换行并保持 44px 最小触摸高度，生成失败时显示简短提示。

<a id="understand-the-implementation"></a>
## 理解实现

桌面端下，插件订阅保留会话的 `nextPrompts` 投影，在会话空闲且存在就绪建议时以优先级 50 向 `conversation.input.placeholder` 注册 `NextPromptPlaceholder`；节点携带 `data-composer-placeholder-multiline` 和 `data-composer-tab-accept`，由 `ui-conversation` 自动撑高并在按下 `Tab` 时作为可撤销草稿编辑填入。移动端 Web 下，插件注册到 `conversation.chat.turnTail`，点击后以 `whenDraftExists: 'append'` 调用 `conversation.input.requestDraftInitialization`。两种路径都不会自动发送；卸载会移除所有订阅、插槽与语言字典贡献。

<a id="model-experience"></a>
## 模型体验

### 用户确认的提示词

#### 模型看到的内容

只有用户明确发送后，选中的推荐才作为 `user/message` 事件的文字内容进入模型输入。渲染和草稿编辑不提供模型输入；推荐措辞由主机负责。

#### Token 影响

用户发送草稿前没有直接 token 影响；发送时按普通用户消息计算 token。

#### KV Cache 影响

渲染和草稿修改不改变模型输入。明确发送建议时追加普通用户消息。

<a id="known-limitations-and-deferred-work"></a>
## 已知限制与后续工作

- 禁用主机会停止新请求，但已记录的最新结果仍可展示。生成尚未完成或结果为空时不展示推荐。
- 提交过程锁定输入框时，点击不会改变草稿。

<a id="dev-note"></a>
### 开发备注

非规范性的开发备注：无。
