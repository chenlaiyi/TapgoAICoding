/** Object facade over logged native operations; its caller owns evaluator persistence. */
import { z } from 'zod'
import type { JsonValue } from '@deepseek-ai/dsh-util-values'
import {
  ActionNamesResult, ActionResult, ActionSchemaResult, AppResult, AppsResult, BatchResult, CapabilitiesResult,
  ClipboardResult, DisplaysResult, ElementQueryResult, HoverResult, MouseMoveTargets, NativeAppsResult,
  Request, ShowResult, StateResult, SystemInputRequest, WaitForResult, WindowsResult,
} from './protocol.ts'
import type {
  CuaApi, CuaApp, CuaAppHandle, CuaCapabilities, CuaDispatch, CuaElementId,
  CuaOperation, CuaProgramImage, CuaSurface, CuaWindow,
} from './types.ts'
export type * from './types.ts'

function requestIssueMessage(issues: readonly z.core.$ZodIssue[], parent: readonly PropertyKey[] = []): string {
  return [...new Set(issues.map((issue) => {
    const path = [...parent, ...issue.path]
    if (issue.code === 'invalid_union') {
      const fewest = Math.min(...issue.errors.map(branch => branch.length))
      return [...new Set(issue.errors.filter(branch => branch.length === fewest)
        .map(branch => requestIssueMessage(branch, path)))].join(' or ')
    }
    // The facade supplies the method and wrapper; failures belong to params.
    const fields = path.slice(1)
    if (issue.code === 'unrecognized_keys') {
      return `${issue.keys.map(key => [...fields, key].join('.')).join(', ')}: not accepted for these arguments`
    }
    return `${fields.join('.')}: ${issue.message}`
  }))].join('; ')
}

function validatedCall(dispatch: CuaDispatch) {
  return (method: CuaOperation['method'], params: Record<string, JsonValue>, options?: object, allowSystemInput = false) => {
    const schema = allowSystemInput ? SystemInputRequest : Request
    const request = schema.safeParse({ method, params })
    if (!request.success) throw new Error(`${method} ${requestIssueMessage(request.error.issues)}`)
    if (options) {
      // The facade owns the target and coordinates. The Host validates additional options against its provider schema.
      const extra = Object.entries(options).filter(([key, value]) =>
        value !== undefined && !MouseMoveTargets.some(target => Object.hasOwn(target.shape, key)))
      Object.assign(request.data.params, Object.fromEntries(extra))
    }
    return dispatch(request.data)
  }
}

/**
 * Create app/window objects using the caller's authorized program dispatcher.
 * @param dispatch - Current tool authority; screenshots resolve to program Images and rejections propagate without retries.
 * @returns Objects independent of variable storage and evaluator lifecycle.
 */
export function createCuaApi(dispatch: CuaDispatch): CuaApi {
  const call = validatedCall(dispatch)
  const objects = createCuaObjects(call)

  const api: CuaApi = {
    async getCapabilities() {
      return CapabilitiesResult.parse(await call('getCapabilities', {}))
    },
    async getDisplays() {
      return DisplaysResult.parse(await call('getDisplays', {}))
    },
    async getClipboard(format) {
      return ClipboardResult.parse(await call('getClipboard', format === undefined ? {} : { format }))
    },
    async setClipboard(text, format) {
      return ActionResult.parse(await call('setClipboard', format === undefined ? { text } : { text, format }))
    },
    async listApps(options) {
      const params = options?.includeBackground === undefined ? {} : { includeBackground: options.includeBackground }
      return NativeAppsResult.parse(await call('listApps', params)).map(({ id, name, bundleId, ...state }) => {
        let selector = id
        if (selector === undefined) {
          if (bundleId) selector = bundleId
          else if (state.isRunning && state.pid !== undefined) selector = String(state.pid)
          else selector = name
        }
        return { id: selector, displayName: name, ...state }
      })
    },
    async findApps(query) {
      return AppsResult.parse(await call('findApps', { query }))
    },
    async getState() {
      return { apps: await api.listApps(), browsers: [] }
    },
    async getApp(selector) {
      const request = Request.safeParse({ method: 'getApp', params: { selector } })
      if (!request.success) throw new Error(`getApp ${requestIssueMessage(request.error.issues)}`)
      const current = await api.getCapabilities()
      const { appHandle } = AppResult.parse(await call('getApp', { selector }))
      return objects.createCuaApp(appHandle, current)
    },
  }
  return api
}

type CuaScopeParams = (params: Record<string, JsonValue>) => Record<string, JsonValue>

interface ObservedSnapshot {
  snapshotId: string
  windowId: string | undefined
  seq: number
}

interface AppSnapshots {
  app?: ObservedSnapshot
  windows: Map<string, ObservedSnapshot>
  invalidatedWindows: Map<string, number>
  latest?: ObservedSnapshot
}

function createCuaObjects(call: ReturnType<typeof validatedCall>): {
  createCuaApp(appHandle: CuaAppHandle, capabilities: CuaCapabilities): CuaApp
} {
  const observed = new Map<CuaAppHandle, AppSnapshots>()
  const auxiliarySnapshots = new Map<string, string>()
  let snapshotSeq = 0

  function appBucket(appHandle: CuaAppHandle): AppSnapshots {
    let bucket = observed.get(appHandle)
    if (!bucket) {
      bucket = { windows: new Map(), invalidatedWindows: new Map() }
      observed.set(appHandle, bucket)
    }
    return bucket
  }

  function recordAuxiliary(appHandle: CuaAppHandle, elementId: CuaElementId | undefined, snapshotId: string | undefined): void {
    if (elementId === undefined || snapshotId === undefined) return
    const key = `${appHandle}\0${elementId}`
    auxiliarySnapshots.delete(key)
    auxiliarySnapshots.set(key, snapshotId)
    if (auxiliarySnapshots.size > 32) {
      for (const oldest of auxiliarySnapshots.keys()) {
        auxiliarySnapshots.delete(oldest)
        break
      }
    }
  }

  function resolveSnapshot(appHandle: CuaAppHandle, windowId: string | undefined, elementId?: CuaElementId): string | undefined {
    if (elementId !== undefined) {
      const auxiliary = auxiliarySnapshots.get(`${appHandle}\0${elementId}`)
      if (auxiliary !== undefined) return auxiliary
    }
    const bucket = observed.get(appHandle)
    if (!bucket) return undefined
    if (windowId === undefined) return bucket.latest?.snapshotId
    const winSnap = bucket.windows.get(windowId)
    if (winSnap) return winSnap.snapshotId
    const invalidated = bucket.invalidatedWindows.get(windowId) ?? 0
    return bucket.app && bucket.app.seq > invalidated ? bucket.app.snapshotId : undefined
  }

  function currentSnapshot(appHandle: CuaAppHandle, windowId: string | undefined, elementId?: CuaElementId): string {
    const resolved = resolveSnapshot(appHandle, windowId, elementId)
    if (resolved === undefined) throw new Error('Read getAccessibilityTree before using this surface')
    return resolved
  }

  function clearScope(appHandle: CuaAppHandle, windowId: string | undefined): void {
    const bucket = observed.get(appHandle)
    if (!bucket) return
    if (windowId === undefined) {
      delete bucket.app
      bucket.windows.clear()
      bucket.invalidatedWindows.clear()
      delete bucket.latest
      return
    }
    snapshotSeq += 1
    bucket.windows.delete(windowId)
    bucket.invalidatedWindows.set(windowId, snapshotSeq)
    if (bucket.latest?.windowId === windowId) delete bucket.latest
  }

  function recordScope(appHandle: CuaAppHandle, windowId: string | undefined, snapshotId: string): void {
    const bucket = appBucket(appHandle)
    snapshotSeq += 1
    const entry: ObservedSnapshot = { snapshotId, windowId, seq: snapshotSeq }
    if (windowId === undefined) bucket.app = entry
    else {
      bucket.windows.set(windowId, entry)
      bucket.invalidatedWindows.delete(windowId)
    }
    bucket.latest = entry
  }

  function coordinateParams(appHandle: CuaAppHandle, windowId: string): Record<string, JsonValue> {
    const snapshotId = resolveSnapshot(appHandle, windowId)
    return snapshotId !== undefined ? { snapshotId } : {}
  }

  function createCuaSurface(
    target: { appHandle: CuaAppHandle; windowId?: string },
    capabilities: CuaCapabilities,
    paramsFor: CuaScopeParams,
    requireAccessibility: () => void,
    requireKeyboard: () => void,
  ) {
    const scopedCall = (method: CuaOperation['method'], params: Record<string, JsonValue>, options?: object, allowSystemInput = false) =>
      call(method, paramsFor(params), options, allowSystemInput)
    const action = async (method: CuaOperation['method'], params: Record<string, JsonValue>, options?: object) =>
      ActionResult.parse(await scopedCall(method, params, options))
    function systemInputOptions(method: CuaOperation['method'], useSystemInput: boolean | undefined) {
      if (useSystemInput !== undefined && !capabilities.systemInput) {
        throw new Error(`${method} useSystemInput: not accepted for these arguments`)
      }
      return { useSystemInput }
    }
    const elementParams = (elementId?: CuaElementId): Record<string, JsonValue> => ({
      snapshotId: currentSnapshot(target.appHandle, target.windowId, elementId),
    })
    const surface: CuaSurface = {
      async show() { return ShowResult.parse(await scopedCall('show', {})) },
      async getAccessibilityTree(options) {
        requireAccessibility()
        const rootParams: Record<string, JsonValue> = options?.rootElementId === undefined
          ? {}
          : { snapshotId: currentSnapshot(target.appHandle, target.windowId, options.rootElementId), rootElementId: options.rootElementId }
        clearScope(target.appHandle, target.windowId)
        const state = StateResult.parse(await scopedCall('getState', {
          ...rootParams,
          ...options?.maxElements === undefined ? {} : { maxElements: options.maxElements },
          ...options?.maxDepth === undefined ? {} : { maxDepth: options.maxDepth },
          ...options?.includeMenus === undefined ? {} : { includeMenus: options.includeMenus },
          ...options?.details === undefined ? {} : { details: options.details },
          ...options?.showDiff === undefined ? {} : { showDiff: options.showDiff },
          ...options?.maxValueChars === undefined ? {} : { maxValueChars: options.maxValueChars },
          ...options?.interactiveOnly === undefined ? {} : { interactiveOnly: options.interactiveOnly },
          ...options?.query === undefined ? {} : { query: options.query },
          ...options?.roles === undefined ? {} : { roles: [...options.roles] },
        }))
        if (state.appHandle !== target.appHandle || state.windowId !== (target.windowId ?? null)) {
          throw new Error('Native observation belongs to another application or window')
        }
        recordScope(target.appHandle, target.windowId, state.snapshotId)
        return state.tree
      },
      async getFocusedElement(options) {
        requireAccessibility()
        const result = ElementQueryResult.parse(await scopedCall('getFocusedElement', {
          ...options?.maxValueChars === undefined ? {} : { maxValueChars: options.maxValueChars },
        }))
        recordAuxiliary(target.appHandle, result.elementId, result.snapshotId)
        return result
      },
      async waitFor(options) {
        const elementLocator = options.elementId === undefined
          ? {}
          : { ...elementParams(options.elementId), elementId: options.elementId }
        return WaitForResult.parse(await scopedCall('waitFor', {
          ...elementLocator,
          event: options.event,
          ...options.titleContains === undefined ? {} : { titleContains: options.titleContains },
          ...options.timeoutMs === undefined ? {} : { timeoutMs: options.timeoutMs },
        }))
      },
      async batch(steps, options) {
        if (!capabilities.systemInput && steps.some(step => 'useSystemInput' in step && step.useSystemInput !== undefined)) {
          throw new Error('batch useSystemInput: not accepted for these arguments')
        }
        const activeSnapshot = resolveSnapshot(target.appHandle, target.windowId)
        const normalizedSteps = steps.map((step) => {
          if ('elementId' in step && step.elementId !== undefined && step.snapshotId === undefined) {
            const scopeWindow = step.windowId ?? target.windowId
            return { ...step, snapshotId: currentSnapshot(target.appHandle, scopeWindow, step.elementId as CuaElementId) }
          }
          return step
        })
        const params: Record<string, JsonValue> = {
          ...activeSnapshot === undefined ? {} : { snapshotId: activeSnapshot },
          steps: z.array(z.json()).parse(normalizedSteps),
          ...options?.stopOnError === undefined ? {} : { stopOnError: options.stopOnError },
        }
        return BatchResult.parse(await scopedCall('batch', params, undefined, capabilities.systemInput))
      },
      async listActions(elementId) {
        requireAccessibility()
        return ActionNamesResult.parse(await scopedCall('listActions', { ...elementParams(elementId), elementId }))
      },
      async getActionSchema(action) {
        return ActionSchemaResult.parse(await call('getActionSchema', { action }))
      },
      async performAction(elementId, name, argument) {
        requireAccessibility()
        return action('performAction', { ...elementParams(elementId), elementId, action: name,
          ...argument === undefined ? {} : { argument },
        })
      },
      async invoke(elementId) {
        requireAccessibility()
        return action('invoke', { ...elementParams(elementId), elementId })
      },
      async setValue(elementId, value) {
        requireAccessibility()
        return action('setValue', { ...elementParams(elementId), elementId, value })
      },
      async selectText(elementId, text, options) {
        requireAccessibility()
        return action('selectText', { ...elementParams(elementId), elementId, text,
          ...options?.prefix === undefined ? {} : { prefix: options.prefix },
          ...options?.suffix === undefined ? {} : { suffix: options.suffix },
          ...options?.selectionType === undefined ? {} : { selectionType: options.selectionType },
        })
      },
      async typeText(text, options) {
        requireKeyboard()
        return action('typeText', { text }, systemInputOptions('typeText', options?.useSystemInput))
      },
      async paste(text, options) {
        requireKeyboard()
        return action('paste', { text,
          ...options?.format === undefined ? {} : { format: options.format },
        }, systemInputOptions('paste', options?.useSystemInput))
      },
      async pressKey(key, modifiers = [], options) {
        requireKeyboard()
        return action('pressKey', {
          key, modifiers: [...modifiers],
          ...options?.repeat === undefined ? {} : { repeat: options.repeat },
        }, systemInputOptions('pressKey', options?.useSystemInput))
      },
      async sendKeyEvent(key, direction, options) {
        requireKeyboard()
        return action('sendKeyEvent', { key, direction }, systemInputOptions('sendKeyEvent', options?.useSystemInput))
      },
    }
    return { surface, call: scopedCall, action, elementParams, systemInputOptions }
  }
  function createCuaWindow(appHandle: CuaAppHandle, windowId: string, capabilities: CuaCapabilities): CuaWindow {
    const base = createCuaSurface({ appHandle, windowId }, capabilities,
      params => ({ ...params, appHandle, windowId }), () => undefined, () => {
        if (!capabilities.keyboard.includes('window')) {
          throw new Error('Window-scoped keyboard input is not supported on current platform.')
        }
      })

    return {
      ...base.surface, windowId,
      async getScreenshot(options) {
        const value = await base.call('screenshot', {
          ...options?.rect === undefined ? {} : { rect: options.rect },
          ...options?.relative === undefined ? {} : { relative: options.relative },
          ...options?.showsCursor === undefined ? {} : { showsCursor: options.showsCursor },
        })
        if (value === null || typeof value !== 'object' || Array.isArray(value)
          || typeof value.attachmentId !== 'string'
          || typeof value.path !== 'string' || typeof value.width !== 'number' || typeof value.height !== 'number') {
          throw new Error('The CUA program binding must return an Image for screenshots')
        }
        return value as CuaProgramImage
      },
      async getElementAtPoint(targetPoint, options) {
        const [x, y] = targetPoint
        const result = ElementQueryResult.parse(await base.call('getElementAtPoint', {
          ...coordinateParams(appHandle, windowId), x, y,
          ...options?.relative === undefined ? {} : { relative: options.relative },
          ...options?.maxValueChars === undefined ? {} : { maxValueChars: options.maxValueChars },
        }))
        recordAuxiliary(appHandle, result.elementId, result.snapshotId)
        return result
      },
      async mouseMove(targetPoint, options) {
        base.systemInputOptions('mouseMove', options?.useSystemInput)
        const relative = options?.relative === undefined ? {} : { relative: options.relative }
        if (typeof targetPoint === 'string') {
          return HoverResult.parse(await base.call('mouseMove', { ...base.elementParams(targetPoint), elementId: targetPoint, ...relative }, options))
        }
        const [x, y] = targetPoint
        return HoverResult.parse(await base.call('mouseMove', { ...coordinateParams(appHandle, windowId), x, y, ...relative }, options))
      },
      async toggleMouse(mouseButton, direction, options) {
        return ActionResult.parse(await base.call('toggleMouse', { mouseButton, direction }, base.systemInputOptions('toggleMouse', options?.useSystemInput)))
      },
      async click(targetPoint, options) {
        const mouseButton = options?.mouseButton ?? 'left'
        const clickCount = options?.clickCount ?? 1
        if (mouseButton !== 'left' && clickCount !== 1) throw new Error('Only left multi-click is supported')
        const modifiers = options?.modifiers === undefined ? {} : { modifiers: [...options.modifiers] }
        const hold = options?.holdMs === undefined ? {} : { holdMs: options.holdMs }
        const relative = options?.relative === undefined ? {} : { relative: options.relative }
        if (typeof targetPoint === 'string') {
          return base.action('click', { ...base.elementParams(targetPoint), ...modifiers, ...hold, ...relative, elementId: targetPoint,
            ...mouseButton === 'left' ? {} : { mouseButton }, ...clickCount === 1 ? {} : { clickCount },
          }, base.systemInputOptions('click', options?.useSystemInput))
        }
        const [x, y] = targetPoint
        return base.action('click', { ...coordinateParams(appHandle, windowId), x, y, mouseButton, clickCount, ...modifiers, ...hold, ...relative }, base.systemInputOptions('click', options?.useSystemInput))
      },
      async scroll(options) {
        const dx = (options.unit === 'pixel' ? options.deltaPixelsX : options.deltaLinesX) ?? 0
        const dy = (options.unit === 'pixel' ? options.deltaPixelsY : options.deltaLinesY) ?? 0
        if (dx === 0 && dy === 0) throw new Error('At least one scroll delta must be nonzero')
        return base.action('scroll', {
          ...coordinateParams(appHandle, windowId),
          x: options.x, y: options.y,
          ...options.unit === undefined ? {} : { unit: options.unit },
          ...options.deltaLinesX === undefined ? {} : { deltaLinesX: options.deltaLinesX },
          ...options.deltaLinesY === undefined ? {} : { deltaLinesY: options.deltaLinesY },
          ...options.deltaPixelsX === undefined ? {} : { deltaPixelsX: options.deltaPixelsX },
          ...options.deltaPixelsY === undefined ? {} : { deltaPixelsY: options.deltaPixelsY },
          ...options.modifiers === undefined ? {} : { modifiers: [...options.modifiers] },
          ...options.relative === undefined ? {} : { relative: options.relative },
        }, base.systemInputOptions('scroll', options.useSystemInput))
      },
      async drag(from, to, options) {
        return ActionResult.parse(await base.call('drag', { ...coordinateParams(appHandle, windowId),
          fromX: from[0], fromY: from[1], toX: to[0], toY: to[1],
          ...options?.relative === undefined ? {} : { relative: options.relative },
          ...options?.mouseButton === undefined ? {} : { mouseButton: options.mouseButton },
          ...options?.modifiers === undefined ? {} : { modifiers: [...options.modifiers] },
          ...options?.durationMs === undefined ? {} : { durationMs: options.durationMs },
          ...options?.steps === undefined ? {} : { steps: options.steps },
          ...options?.waypoints === undefined ? {} : { waypoints: options.waypoints.map(p => ({ x: p.x, y: p.y })) },
          ...options?.targetWindowId === undefined ? {} : { targetWindowId: options.targetWindowId },
          ...options?.targetAppHandle === undefined ? {} : { targetAppHandle: options.targetAppHandle },
        }, base.systemInputOptions('drag', options?.useSystemInput)))
      },
      async gesture(options) {
        return base.action('gesture', {
          ...coordinateParams(appHandle, windowId),
          x: options.x, y: options.y, kind: options.kind,
          ...options.magnification === undefined ? {} : { magnification: options.magnification },
          ...options.rotation === undefined ? {} : { rotation: options.rotation },
          ...options.direction === undefined ? {} : { direction: options.direction },
          ...options.relative === undefined ? {} : { relative: options.relative },
        }, base.systemInputOptions('gesture', options.useSystemInput))
      },
    }
  }
  function createCuaApp(appHandle: CuaAppHandle, capabilities: CuaCapabilities): CuaApp {
    const base = createCuaSurface({ appHandle }, capabilities, params => ({ ...params, appHandle }), () => {
      if (!capabilities.appLevelAccessibility) {
        throw new Error('Application-level accessibility is not supported on current platform; observe a window instead.')
      }
    }, () => {
      if (!capabilities.keyboard.includes('app')) {
        throw new Error('App-scoped keyboard input is not supported on current platform.')
      }
    })
    return {
      ...base.surface, appHandle,
      async launch() { return base.action('launchApp', {}) },
      async activate() { return base.action('activate', {}) },
      async getWindows() {
        return WindowsResult.parse(await base.call('listWindows', {}))
      },
      getWindow(windowId): Promise<CuaWindow> {
        const result = WindowsResult.element.shape.windowId.safeParse(windowId)
        if (!result.success) return Promise.reject(new Error(`getWindow ${requestIssueMessage(result.error.issues, ['params', 'windowId'])}`))
        return Promise.resolve(createCuaWindow(appHandle, result.data, capabilities))
      },
    }
  }
  return { createCuaApp }
}
