---
description: "Show contextual next-prompt suggestions inline in the desktop composer or as touch buttons on mobile Web without auto-sending."
kind: "package-reference"
---

# @deepseek-ai/dsh-client-ui-next-prompts

English | [中文](README.zh.md)

## Summary

Show the latest completed reply's next-prompt suggestion inline in muted grey inside the empty desktop composer with a trailing Tab acceptance badge (`Press Tab to accept`), or as tappable buttons below the reply on mobile Web. Pressing Tab (or tapping on mobile Web) fills the composer without sending; the user edits and sends explicitly.

## Table of Contents

- [Use this package](#use-this-package)
- [Understand the implementation](#understand-the-implementation)
- [Model Experience](#model-experience)
- [Known Limitations and Deferred Work](#known-limitations-and-deferred-work)
- [Dev Note](#dev-note)

<a id="use-this-package"></a>
## Use this package

The Web bundle mounts this browser plugin with the [Host generator](../../session/next-prompts/README.md). Recommendations use the user's language. On desktop, the empty composer displays the suggestion inline in muted grey followed by the localized Tab hint, wraps across multiple lines without clipping, hides immediately when typing, and accepts the text into the draft on unmodified `Tab` while keeping focus in the editor. On mobile Web, buttons wrap at narrow widths, keep a 44px minimum touch height, and display a compact notice on failure.

<a id="understand-the-implementation"></a>
## Understand the implementation

On desktop, the plugin watches retained Sessions' `nextPrompts` projections and registers `NextPromptPlaceholder` in `conversation.input.placeholder` (priority 50) while the Session is idle and has a ready prompt; the element carries `data-composer-placeholder-multiline` and `data-composer-tab-accept`, which `ui-conversation` expands in place and populates as an undoable draft edit on unmodified `Tab`. On mobile Web, the plugin contributes to `conversation.chat.turnTail` and calls `conversation.input.requestDraftInitialization` with `whenDraftExists: 'append'`. Neither path sends automatically. Unloading removes every observer, slot, and locale contribution.

<a id="model-experience"></a>
## Model Experience

### User-confirmed prompt

#### What the model sees

A selected recommendation reaches the model as the text content of a `user/message` event only after explicit sending. Rendering and draft editing supply no model input; the Host owns recommendation wording.

#### Token effect

No direct token effect until the user sends the draft, when ordinary user-message tokens apply.

#### KV Cache effect

Rendering and draft edits do not change model input. Explicitly sending a suggestion appends an ordinary user message.

## Known Limitations and Deferred Work

- Disabling the Host stops new requests; an already recorded latest result can still appear. Unfinished generation or an empty result shows no recommendation.
- Clicking while a submission locks the composer leaves its draft unchanged.

<a id="dev-note"></a>
### Dev Note

Non-authoritative development notes: none.
