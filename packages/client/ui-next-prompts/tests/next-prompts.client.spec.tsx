// @vitest-environment jsdom
/** Desktop mounts inline Tab-accepted placeholders; mobile Web mounts touch buttons without auto-sending. */
import type { ComponentProps } from 'react'
import { Context } from '@deepseek-ai/cordis'
import { SlotRegistry } from '@deepseek-ai/dsh-client-ui-renderer/client'
import { LocaleRuntime } from '@deepseek-ai/dsh-client-locale/client'
import { createSnapshotStore } from '@deepseek-ai/dsh-client-store'
import * as uiPrimitives from '@deepseek-ai/dsh-client-ui-primitives/client'
import { SessionId, SessionSeq } from '@deepseek-ai/dsh-session/types'
import type { DraftInitializationOptions, InputState } from '@deepseek-ai/dsh-client-ui-conversation/client'
import { makeTranslate } from '@deepseek-ai/dsh-client-test-runtime'
import { fireEvent, render, screen, cleanup } from '@testing-library/react'
import { afterEach, expect, it, onTestFinished, vi } from 'vitest'
import { SessionInputShell } from '../../../client/ui-conversation/src/client/input/facade.ts'
import { NextPromptPlaceholder, NextPrompts, type NextPromptsInjected } from '../src/client/NextPrompts.tsx'
import { apply as hostApply } from '../src/index.ts'
import * as Client from '../src/client/index.ts'
import type { NextPromptsView } from '@deepseek-ai/dsh-next-prompts/types'

afterEach(() => {
  vi.restoreAllMocks()
  cleanup()
})
type Props = ComponentProps<typeof NextPrompts>
const end = { type: 'turn/end', seq: SessionSeq(1), time: 0, data: { turn: 1, reason: { kind: 'completed' } } } as const
const inputState: InputState = { draft: '', attachmentIds: [], draftRev: 0, phase: 'plain', occurrences: [], queue: [] }

function props(view: NextPromptsView | undefined): Props {
  return {
    turn: { turn: 1, status: 'closed', start: undefined, end, steps: [], data: { get: () => undefined,
      source: () => ({ getSnapshot: () => undefined, subscribe: () => () => {} }) } },
    useInput: selector => selector(inputState),
    useProjection: vi.fn().mockReturnValue(view),
    t: makeTranslate({ label: '下一步建议', error: '暂时无法生成建议，可直接输入继续对话', tabHint: '按 Tab 键接受' }),
    fillPrompt: vi.fn(),
  }
}

it('renders inline placeholder suggestion with multiline and Tab-accept metadata', () => {
  const { container } = render(
    <NextPromptPlaceholder
      matched="帮我再回一下工单，让华为云技术明确完整 URL。"
      t={makeTranslate({ label: '下一步建议', error: '暂时无法生成建议，可直接输入继续对话', tabHint: '按 Tab 键接受' })}
    />,
  )
  const el = container.querySelector<HTMLElement>('[data-composer-placeholder-multiline][data-composer-tab-accept]')
  expect(el?.dataset.composerTabAccept).toBe('帮我再回一下工单，让华为云技术明确完整 URL。')
  expect(el?.textContent).toContain('帮我再回一下工单，让华为云技术明确完整 URL。')
  expect(el?.querySelector('kbd')?.textContent).toBe('按 Tab 键接受')
})

it('renders 1–3 suggestions as keyboard-accessible draft actions and hides stale turns', () => {
  const p = props({ turn: 1, status: 'ready', prompts: ['实施方案二', '列出步骤', '比较成本'] })
  const { rerender } = render(<NextPrompts {...p} />)
  expect(screen.getAllByRole('button')).toHaveLength(3)
  fireEvent.click(screen.getByRole('button', { name: '实施方案二' }))
  expect(p.fillPrompt).toHaveBeenCalledExactlyOnceWith('实施方案二')
  rerender(<NextPrompts {...props({ turn: 2, status: 'ready', prompts: ['new'] })} />)
  expect(screen.queryByRole('group')).toBeNull()
  rerender(<NextPrompts {...props({ turn: 1, status: 'ready', prompts: [] })} />)
  expect(screen.queryByRole('group')).toBeNull()
  rerender(<NextPrompts {...props(undefined)} />)
  expect(screen.queryByRole('group')).toBeNull()
})

it.each(['adjudicating', 'submitting', 'sending'] as const)('disables recommendations while the composer is %s', (phase) => {
  const p: Props = { ...props({ turn: 1, status: 'ready', prompts: ['实施方案二'] }), useInput: selector => selector({ ...inputState, phase }) }
  render(<NextPrompts {...p} />)
  const button = screen.getByRole('button', { name: '实施方案二' })
  expect(button.hasAttribute('disabled')).toBe(true)
  fireEvent.click(button)
  expect(p.fillPrompt).not.toHaveBeenCalled()
})

it('shows an isolated failure notice without blocking input', () => {
  render(<NextPrompts {...props({ turn: 1, status: 'error', prompts: [] })} />)
  expect(screen.getByRole('status').textContent).toContain('可直接输入')
  expect(screen.queryByRole('button')).toBeNull()
})

it('registers inline composer placeholders on desktop and updates reactively with session and projection changes', async () => {
  vi.spyOn(uiPrimitives, 'isMobileDevice').mockReturnValue(false)
  hostApply()
  const ctx = new Context()
  onTestFinished(() => ctx.fiber.dispose())
  await ctx.plugin(SlotRegistry)
  ctx.provide('locale', new LocaleRuntime(ctx))
  const disposeRoot = ctx.slots.register({
    name: 'root',
    children: {
      'conversation.input.placeholder': { kind: 'chain', scope: 'session', inline: true },
      'conversation.chat.turnTail': { kind: 'list', scope: 'session' },
    },
  }, (_props: { renderSlot?: unknown; renderSlotChain?: unknown }) => null)
  const sessionId = SessionId('desktop-session')
  const sessionCtx = new Context()
  onTestFinished(() => sessionCtx.fiber.dispose())
  const sessionStore = createSnapshotStore({ running: false, removed: false })
  const projectionStore = createSnapshotStore<NextPromptsView | undefined>(undefined)
  const binding = {
    sessionId,
    ctx: sessionCtx,
    session: {
      getSnapshot: () => sessionStore.getSnapshot(),
      subscribe: (fn: () => void) => sessionStore.subscribe(fn),
      projections: { faceOf: () => projectionStore },
    },
  }
  const bindings = new Map<SessionId, typeof binding>([[sessionId, binding]])
  ctx.provide('sessions', { binding: (id: SessionId) => bindings.get(id) })
  ctx.provide('conversation', { input: {} })
  let resolver: ((b: typeof binding) => object) | undefined
  ctx.provide('uiSession', {
    provide: (descriptor: { resolve: (b: typeof binding) => object }) => {
      resolver = descriptor.resolve
      return () => { resolver = undefined }
    },
  })

  const fiber = await ctx.plugin(Client)
  expect(ctx.slots.entries('conversation.chat.turnTail')).toHaveLength(0)
  const currentSelect = (): ((owner: { sessionId: SessionId }) => string | null) =>
    ctx.slots.entries('conversation.input.placeholder')[0]!.select as (owner: { sessionId: SessionId }) => string | null

  // Before any binding or ready prompt, selector declines.
  expect(currentSelect()({ sessionId })).toBeNull()
  expect(resolver!(binding)).toEqual({})
  // Duplicate resolve on the same binding is a no-op.
  expect(resolver!(binding)).toEqual({})

  // Projection arrives asynchronously and refreshes the chain slot.
  const versionBefore = ctx.slots.getVersion('conversation.input.placeholder')
  projectionStore.set({ turn: 1, status: 'ready', prompts: ['实施方案二', '列出步骤'] })
  // Duplicate identical update does not schedule an extra refresh.
  projectionStore.set({ turn: 1, status: 'ready', prompts: ['实施方案二'] })
  await Promise.resolve()
  expect(ctx.slots.getVersion('conversation.input.placeholder')).toBeGreaterThan(versionBefore)
  expect(currentSelect()({ sessionId })).toBe('实施方案二')
  expect(currentSelect()({ sessionId: SessionId('other') })).toBeNull()

  // Running hides the suggestion; completing restores it.
  sessionStore.set({ running: true, removed: false })
  await Promise.resolve()
  expect(currentSelect()({ sessionId })).toBeNull()
  sessionStore.set({ running: false, removed: false })
  await Promise.resolve()
  expect(currentSelect()({ sessionId })).toBe('实施方案二')

  // Removed session or non-ready/empty projection hides the suggestion.
  sessionStore.set({ running: false, removed: true })
  await Promise.resolve()
  expect(currentSelect()({ sessionId })).toBeNull()
  sessionStore.set({ running: false, removed: false })
  await Promise.resolve()
  expect(currentSelect()({ sessionId })).toBe('实施方案二')
  projectionStore.set({ turn: 1, status: 'error', prompts: [] })
  await Promise.resolve()
  expect(currentSelect()({ sessionId })).toBeNull()
  projectionStore.set({ turn: 2, status: 'ready', prompts: [] })
  await Promise.resolve()
  expect(currentSelect()({ sessionId })).toBeNull()
  projectionStore.set({ turn: 2, status: 'ready', prompts: ['继续排查'] })
  await Promise.resolve()
  expect(currentSelect()({ sessionId })).toBe('继续排查')

  // A stale binding update after the session is no longer retained is ignored, and scope disposal clears its prompt.
  bindings.delete(sessionId)
  projectionStore.set({ turn: 3, status: 'ready', prompts: ['stale'] })
  expect(currentSelect()({ sessionId })).toBe('继续排查')
  await sessionCtx.fiber.dispose()
  await Promise.resolve()
  expect(currentSelect()({ sessionId })).toBeNull()

  // Unmounting the placeholder slot and plugin cleans up cleanly, including an active watched binding.
  const secondCtx = new Context()
  const secondBinding = { ...binding, sessionId: SessionId('second'), ctx: secondCtx }
  bindings.set(secondBinding.sessionId, secondBinding)
  resolver!(secondBinding)
  projectionStore.set({ turn: 4, status: 'ready', prompts: ['cleanup check'] })
  disposeRoot()
  await fiber.dispose()
  expect(ctx.slots.entries('conversation.input.placeholder')).toHaveLength(0)
  // Calling resolve after plugin disposal is a no-op and disposing the second session stays clean.
  await secondCtx.fiber.dispose()
})

it('appends into the displayed session draft on mobile Web, preserves existing text and waits for explicit send', async () => {
  vi.spyOn(uiPrimitives, 'isMobileDevice').mockReturnValue(true)
  hostApply()
  const ctx = new Context()
  onTestFinished(() => ctx.fiber.dispose())
  await ctx.plugin(SlotRegistry)
  ctx.provide('locale', new LocaleRuntime(ctx))
  ctx.slots.register({ name: 'root', children: { 'conversation.chat.turnTail': { kind: 'list', scope: 'session' } } }, (_props: { renderSlot?: unknown }) => null)
  const send = vi.fn(async () => ({ kind: 'success' as const }))
  const shell = new SessionInputShell({ actx: ctx, defaultSink: send,
    commandAttachments: { serialize: async () => [], release: () => {}, unsupportedNotice: token => token } })
  onTestFinished(() => { shell.dispose() })
  shell.setDraft('已有草稿')
  const binding = { ctx }
  const resolveBinding = vi.fn((): typeof binding | undefined => binding)
  ctx.provide('sessions', { binding: resolveBinding })
  ctx.provide('uiSession', { provide: () => () => {} })
  ctx.provide('conversation', { input: {
    requestDraftInitialization: vi.fn((_binding: object, options: DraftInitializationOptions) => shell.requestDraftInitialization(options)),
    for: () => shell,
  } })
  const fiber = await ctx.plugin(Client)
  const entry = ctx.slots.entries('conversation.chat.turnTail')[0]!
  const resolve = entry.inject as NonNullable<typeof entry.inject> & ((sessionId: SessionId) => NextPromptsInjected)
  const bound = resolve(SessionId('displayed-session'))
  render(<NextPrompts {...props({ turn: 1, status: 'ready', prompts: ['实施方案二'] })} {...bound} />)
  fireEvent.click(screen.getByRole('button', { name: '实施方案二' }))
  expect(resolveBinding).toHaveBeenCalledWith('displayed-session')
  expect(shell.snapshot.draft).toBe('已有草稿\n实施方案二')
  expect(send).not.toHaveBeenCalled()
  const focus = vi.spyOn(shell, 'focus')
  resolveBinding.mockReturnValueOnce(undefined)
  bound.fillPrompt('missing session')
  expect(focus).not.toHaveBeenCalled()
  shell.dispose()
  bound.fillPrompt('locked input')
  expect(focus).not.toHaveBeenCalled()
  await fiber.dispose()
  expect(ctx.slots.entries('conversation.chat.turnTail')).toHaveLength(0)
})
