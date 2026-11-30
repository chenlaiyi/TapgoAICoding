/** Mount inline Tab-accepted recommendations on desktop and touch buttons on mobile Web. */
import type {} from '@deepseek-ai/dsh-client-ui-renderer/client'
import type { Context } from '@deepseek-ai/cordis'
import type {} from '@deepseek-ai/dsh-client-locale/client'
import type {} from '@deepseek-ai/dsh-client-ui-conversation/client'
import type { SessionBinding } from '@deepseek-ai/dsh-api-session-controller/client'
import type {} from '@deepseek-ai/dsh-client-ui-session/client'
import { isMobileDevice } from '@deepseek-ai/dsh-client-ui-primitives/client'
import type { SessionId } from '@deepseek-ai/dsh-session/types'
import type { NextPromptsView } from '@deepseek-ai/dsh-next-prompts/types'
export type { NextPromptsView } from '@deepseek-ai/dsh-next-prompts/types'
import { NextPromptPlaceholder, NextPrompts, type NextPromptsInjected } from './NextPrompts.tsx'

const en = {
  label: 'Suggested next prompts',
  error: 'Next prompts unavailable. You can continue typing.',
  tabHint: 'Press Tab to accept',
}
const zh: typeof en = {
  label: '下一步建议',
  error: '暂时无法生成建议，可直接输入继续对话',
  tabHint: '按 Tab 键接受',
}
const ja: typeof en = {
  label: '次の質問の候補',
  error: '候補を生成できません。入力して続行できます。',
  tabHint: 'Tab キーで入力',
}
const es: typeof en = {
  label: 'Sugerencias para continuar',
  error: 'Sugerencias no disponibles. Puedes seguir escribiendo.',
  tabHint: 'Pulsa Tab para aceptar',
}
const fr: typeof en = {
  label: 'Suggestions pour continuer',
  error: 'Suggestions indisponibles. Vous pouvez continuer à écrire.',
  tabHint: 'Appuyez sur Tab pour accepter',
}
const de: typeof en = {
  label: 'Vorschläge zum Fortfahren',
  error: 'Vorschläge nicht verfügbar. Du kannst weiterschreiben.',
  tabHint: 'Tab zum Übernehmen',
}
const ru: typeof en = {
  label: 'Следующие запросы',
  error: 'Предложения недоступны. Можно продолжить ввод.',
  tabHint: 'Нажмите Tab, чтобы принять',
}
const pt: typeof en = {
  label: 'Sugestões para continuar',
  error: 'Sugestões indisponíveis. Você pode continuar digitando.',
  tabHint: 'Pressione Tab para aceitar',
}

declare module '@deepseek-ai/dsh-client-ui-slots/client' {
  interface LocaleNamespaceMap { nextPrompts: keyof typeof en }
}

/** Required browser owners for recommendations and draft edits. */
export const inject = ['slots', 'locale', 'sessions', 'conversation', 'uiSession']

function readInlinePrompt(binding: SessionBinding): string | undefined {
  const session = binding.session.getSnapshot()
  if (session.running || session.removed) return undefined
  const view = binding.session.projections.faceOf('nextPrompts').getSnapshot() as NextPromptsView | undefined
  if (view?.status !== 'ready') return undefined
  return view.prompts[0]
}

/**
 * Register localized suggestions: inline grey placeholder with Tab acceptance on desktop,
 * or touch-friendly buttons below the completed turn on mobile Web.
 * @param ctx - Client plugin context.
 */
export function apply(ctx: Context): void {
  ctx.effect(() => ctx.locale.register('nextPrompts', { en, zh, ja, es, fr, de, ru, pt }))
  if (isMobileDevice()) {
    ctx.slots.inject('conversation.chat.turnTail', () => ctx.slots.register({
      name: 'conversation.chat.turnTail', id: 'next-prompts', locale: 'nextPrompts', order: 100,
      inject: (sessionId): NextPromptsInjected => ({
        fillPrompt: (prompt) => {
          const binding = ctx.sessions.binding(sessionId)
          if (binding === undefined) return
          const result = ctx.conversation.input.requestDraftInitialization(binding, { prompt, whenDraftExists: 'append' })
          if (result === 'applied') ctx.conversation.input.for(binding.ctx).focus()
        },
      }),
    }, NextPrompts))
    return
  }

  const activePrompts = new Map<SessionId, string>()
  const watched = new WeakSet<SessionBinding>()
  const disposers = new Set<() => void>()
  let disposed = false
  let slotOpen = false
  let refreshScheduled = false
  let disposePlaceholder: (() => void) | undefined

  const registerPlaceholder = (): void => {
    disposePlaceholder?.()
    disposePlaceholder = undefined
    if (disposed || !slotOpen) return
    disposePlaceholder = ctx.slots.register({
      name: 'conversation.input.placeholder',
      locale: 'nextPrompts',
      priority: 50,
      select: ({ sessionId }) => activePrompts.get(sessionId) ?? null,
    }, NextPromptPlaceholder)
  }

  const scheduleRefresh = (): void => {
    if (disposed || !slotOpen || refreshScheduled) return
    refreshScheduled = true
    queueMicrotask(() => {
      refreshScheduled = false
      registerPlaceholder()
    })
  }

  const watchBinding = (binding: SessionBinding): void => {
    if (disposed || watched.has(binding)) return
    watched.add(binding)
    const sync = (): void => {
      if (disposed || ctx.sessions.binding(binding.sessionId) !== binding) return
      const next = readInlinePrompt(binding)
      if (next === activePrompts.get(binding.sessionId)) return
      if (next === undefined) activePrompts.delete(binding.sessionId)
      else activePrompts.set(binding.sessionId, next)
      scheduleRefresh()
    }
    let stopped = false
    let offEffect: (() => Promise<void>) | undefined
    const stop = (): void => {
      if (stopped) return
      stopped = true
      disposers.delete(stop)
      offProjection()
      offSession()
      void offEffect?.()
      offEffect = undefined
      if (!disposed && ctx.sessions.binding(binding.sessionId) !== binding && activePrompts.delete(binding.sessionId)) {
        scheduleRefresh()
      }
    }
    const offProjection = binding.session.projections.faceOf('nextPrompts').subscribe(sync)
    const offSession = binding.session.subscribe(sync)
    disposers.add(stop)
    offEffect = binding.ctx.effect(() => () => { stop() }, 'ui-next-prompts: observe inline prompt')
    sync()
  }

  ctx.effect(() => () => {
    disposed = true
    for (const stop of [...disposers]) stop()
    disposers.clear()
    activePrompts.clear()
  }, 'ui-next-prompts: clean up session observers')

  ctx.slots.inject('conversation.input.placeholder', () => {
    slotOpen = true
    registerPlaceholder()
    return () => {
      slotOpen = false
      disposePlaceholder?.()
      disposePlaceholder = undefined
    }
  })

  ctx.uiSession.provide({
    resolve: (binding) => {
      watchBinding(binding)
      return {}
    },
  })
}
