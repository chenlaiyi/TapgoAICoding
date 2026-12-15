/** JSON validation shared by model tool admission and the native object facade. */
import { Buffer } from 'node:buffer'
import { z } from 'zod'
import type { ObjectJsonSchema } from '@deepseek-ai/dsh-tools'
import type { CuaAppHandle, CuaElementId, CuaSnapshotId } from './types.ts'

const windowId = z.string().min(1)
const pixelDimension = z.number().int().positive().max(2 ** 32 - 1)
const point = z.number().nonnegative()
const relativePoint = z.number().int().min(0).max(999)
const traversalLimit = z.number().min(1).multipleOf(1)
const maxValueChars = z.number().int().min(16).max(100_000)
const nativeTraversalLimits = z.object({
  maxElements: z.number().int().min(1).max(10000),
  maxDepth: z.number().int().min(1).max(100),
}).strict()
const app = { appHandle: z.string().min(1) }
const mouseButton = z.enum(['left', 'right', 'middle', 'back', 'forward'])
const pointerModifiers = z.array(z.enum(['command', 'cmd', 'control', 'ctrl', 'option', 'alt', 'shift', 'win', 'fn'])).optional()
const pointer = { mouseButton: mouseButton.optional(), modifiers: pointerModifiers }
const click = { ...pointer, clickCount: z.union([z.literal(1), z.literal(2), z.literal(3)]).optional(),
  holdMs: z.number().int().nonnegative().optional()
    .describe('Milliseconds between each mouse press and release; omitted for an ordinary click.') }
const window = { ...app, windowId }
const jsonValue = z.json()
/** Provider-issued element reference from an accessibility observation. */
export const elementId = z.string().min(1)
  .describe('Opaque string defined by the platform provider, valid for at least the lifetime of one snapshot.')
const snapshot = { ...app, windowId: windowId.optional(), snapshotId: z.string().min(1), elementId }
const coordinate = { ...window, snapshotId: z.string().min(1).optional(), x: point, y: point }
const absoluteCoordinate = { ...coordinate, relative: z.literal(false).optional().describe('Omitted or false uses pixels in the latest screenshot returned by this tool.') }
const relativeCoordinate = { ...coordinate, relative: z.literal(true).describe('Use integer thousandths of the window width and height, from 0 to 999.'), x: relativePoint, y: relativePoint }
const bounds = z.object({
  x: z.number(), y: z.number(), width: z.number().nonnegative(), height: z.number().nonnegative(),
})
const absoluteRect = z.object({
  x: point, y: point, width: z.number().positive(), height: z.number().positive(),
}).strict()
const relativeRect = z.object({
  x: relativePoint, y: relativePoint, width: z.number().int().min(1).max(1000), height: z.number().int().min(1).max(1000),
}).strict()
const absoluteWaypoint = z.object({ x: point, y: point }).strict()
const relativeWaypoint = z.object({ x: relativePoint, y: relativePoint }).strict()
const clipboardFormat = z.enum(['text', 'html', 'rtf', 'png'])
const waitForEvent = z.enum(['windowCreated', 'windowClosed', 'focusChanged', 'windowFocusChanged', 'titleChanged', 'valueChanged', 'uiChanged'])
const gestureKind = z.enum(['magnify', 'rotate', 'swipe'])
const swipeDirection = z.enum(['left', 'right', 'up', 'down'])
const operation = <M extends string, S extends z.ZodRawShape>(method: M, params: S) => z.object({
  method: z.literal(method), params: z.object(params).strict(),
}).strict()
// Native responses are byte-bounded before parsing. Exact re-encoding also rejects
// whitespace, missing padding and nonzero pad bits without a recursive regex.
const imageBase64 = z.string().min(1).refine(value => Buffer.from(value, 'base64').toString('base64') === value, {
  message: 'Expected canonical base64 image data',
})

/** Shared hover target variants. Providers may add options without replacing a target or its coordinate mode. */
export const MouseMoveTargets = [
  z.object(snapshot).strict(), z.object(absoluteCoordinate).strict(), z.object(relativeCoordinate).strict(),
] as const

const dragShared = {
  ...window, ...pointer, snapshotId: z.string().min(1).optional(),
  durationMs: z.number().int().min(1).max(5000).optional(),
  steps: z.number().int().min(1).max(240).optional(),
  targetWindowId: windowId.optional(),
  targetAppHandle: z.string().min(1).optional(),
}
const dragTargets = [
  z.object({ ...dragShared, relative: z.literal(false).optional(),
    fromX: point, fromY: point, toX: point, toY: point,
    waypoints: z.array(absoluteWaypoint).max(32).optional() }).strict(),
  z.object({ ...dragShared, relative: relativeCoordinate.relative,
    fromX: relativePoint, fromY: relativePoint, toX: relativePoint, toY: relativePoint,
    waypoints: z.array(relativeWaypoint).max(32).optional() }).strict(),
] as const

const scrollDeltas = {
  unit: z.enum(['line', 'pixel']).optional(),
  deltaLinesX: z.number().int().min(-100).max(100).optional(),
  deltaLinesY: z.number().int().min(-100).max(100).optional(),
  deltaPixelsX: z.number().int().min(-5000).max(5000).optional(),
  deltaPixelsY: z.number().int().min(-5000).max(5000).optional(),
  modifiers: pointerModifiers,
}

const gestureFields = {
  kind: gestureKind,
  magnification: z.number().min(-5).max(5).optional(),
  rotation: z.number().min(-360).max(360).optional(),
  direction: swipeDirection.optional(),
}

const systemInputOption = {
  useSystemInput: z.boolean().optional().describe('True sends system keyboard or mouse input and presses any requested keyboard modifiers. Omitted or false uses the provider default.'),
}

const toggle = z.object({ ...window, mouseButton, direction: z.enum(['down', 'up']) }).strict()

function batchStepSchema<I extends z.ZodRawShape>(input: I) {
  return z.discriminatedUnion('op', [
    z.object({ op: z.literal('pressKey'), ...input, key: z.string().min(1), modifiers: z.array(z.string()).optional(), repeat: z.number().int().min(1).max(50).optional() }).strict(),
    z.object({ op: z.literal('typeText'), ...input, text: z.string() }).strict(),
    z.object({ op: z.literal('click'), ...click, ...input, windowId: windowId.optional(), snapshotId: z.string().min(1).optional(), elementId: elementId.optional(), x: point.optional(), y: point.optional(), relative: z.boolean().optional() }).strict(),
    z.object({ op: z.literal('scroll'), ...scrollDeltas, ...input, windowId: windowId.optional(), snapshotId: z.string().min(1).optional(), x: point, y: point, relative: z.boolean().optional() }).strict(),
    z.object({ op: z.literal('invoke'), windowId: windowId.optional(), snapshotId: z.string().min(1).optional(), elementId }).strict(),
    z.object({ op: z.literal('setValue'), windowId: windowId.optional(), snapshotId: z.string().min(1).optional(), elementId, value: jsonValue }).strict(),
    z.object({ op: z.literal('selectText'), windowId: windowId.optional(), snapshotId: z.string().min(1).optional(), elementId, text: z.string().min(1), prefix: z.string().optional(), suffix: z.string().optional(), selectionType: z.enum(['text', 'cursor_before', 'cursor_after']).optional() }).strict(),
    z.object({ op: z.literal('waitFor'), windowId: windowId.optional(), snapshotId: z.string().min(1).optional(), elementId: elementId.optional(), event: waitForEvent, titleContains: z.string().min(1).optional(), timeoutMs: z.number().int().min(50).max(30_000).optional() }).strict(),
    z.object({ op: z.literal('sleep'), ms: z.number().int().min(1).max(5000) }).strict(),
  ])
}

function requestSchema<I extends z.ZodRawShape>(input: I) {
  return z.discriminatedUnion('method', [
    operation('getCapabilities', {}),
    operation('getDisplays', {}),
    operation('listApps', { includeBackground: z.boolean().optional().describe('Include background/accessory apps such as menu bar extras and system surfaces.') }),
    operation('findApps', { query: z.string().nullable() }),
    operation('getApp', { selector: z.string().min(1) }),
    operation('launchApp', app),
    operation('activate', app),
    operation('show', { ...app, windowId: windowId.optional() }),
    operation('listWindows', app),
    operation('getState', { ...app, windowId: windowId.optional(),
      includeMenus: z.boolean().optional().describe('Expand menu contents; omitted or false shows menu-bar entries only.'),
      details: z.boolean().optional().describe('Include identifiers, global native bounds and complete action names.'),
      showDiff: z.boolean().optional().describe('Request changes since the previous comparable tree. Omit or pass false to request the full tree.'),
      maxElements: traversalLimit.optional().describe('Maximum nodes to visit on this read. Omission uses the provider setting.'),
      maxDepth: traversalLimit.optional().describe('Maximum depth to traverse on this read. Omission uses the provider setting.'),
      maxValueChars: maxValueChars.optional().describe('Truncate long text values in rendered lines after this many characters.'),
      snapshotId: z.string().min(1).optional().describe('Snapshot owning rootElementId for a subtree read.'),
      rootElementId: elementId.optional().describe('Start traversal at this element instead of the full window or app.'),
      interactiveOnly: z.boolean().optional().describe('Return only actionable or editable controls.'),
      query: z.string().min(1).optional().describe('Case-insensitive substring filter over control text and metadata.'),
      roles: z.array(z.string().min(1)).min(1).optional().describe('Filter to controls matching any of these accessibility roles.'),
    }),
    operation('getFocusedElement', { ...app, windowId: windowId.optional(), maxValueChars: maxValueChars.optional() }),
    z.object({ method: z.literal('getElementAtPoint'), params: z.union([
      z.object({ ...absoluteCoordinate, maxValueChars: maxValueChars.optional() }).strict(),
      z.object({ ...relativeCoordinate, maxValueChars: maxValueChars.optional() }).strict(),
    ]) }).strict(),
    operation('waitFor', { ...app, windowId: windowId.optional(), snapshotId: z.string().min(1).optional(), elementId: elementId.optional(),
      event: waitForEvent, titleContains: z.string().min(1).optional(), timeoutMs: z.number().int().min(50).max(30_000).optional() }),
    operation('listActions', snapshot),
    operation('getActionSchema', { action: z.string().min(1) }),
    operation('performAction', { ...snapshot, action: z.string().min(1), argument: jsonValue.optional() }),
    operation('invoke', snapshot),
    z.object({ method: z.literal('toggleMouse'), params: toggle.extend(input) }).strict(),
    z.object({ method: z.literal('mouseMove'), params: z.union(MouseMoveTargets.map(target => target.extend(input))) }).strict(),
    z.object({ method: z.literal('click'), params: z.union([
      z.object({ ...snapshot, ...click, ...input }).strict(),
      z.object({ ...absoluteCoordinate, ...click, ...input }).strict(),
      z.object({ ...relativeCoordinate, ...click, ...input }).strict(),
    ]) }).strict(),
    operation('setValue', { ...snapshot, value: jsonValue }),
    operation('selectText', { ...snapshot, text: z.string().min(1), prefix: z.string().optional(), suffix: z.string().optional(),
      selectionType: z.enum(['text', 'cursor_before', 'cursor_after']).optional() }),
    operation('typeText', { ...app, ...input, windowId: windowId.optional(), text: z.string() }),
    operation('paste', { ...app, ...input, windowId: windowId.optional(), text: z.string(), format: clipboardFormat.optional() }),
    operation('getClipboard', { format: clipboardFormat.optional() }),
    operation('setClipboard', { text: z.string(), format: clipboardFormat.optional() }),
    operation('pressKey', { ...app, ...input, windowId: windowId.optional(), key: z.string().min(1),
      modifiers: z.array(z.string()).optional(), repeat: z.number().int().min(1).max(50).optional() }),
    operation('sendKeyEvent', { ...app, ...input, windowId: windowId.optional(), key: z.string().min(1), direction: z.enum(['down', 'up']) }),
    z.object({ method: z.literal('scroll'), params: z.union([
      z.object({ ...absoluteCoordinate, ...scrollDeltas, ...input }).strict(),
      z.object({ ...relativeCoordinate, ...scrollDeltas, ...input }).strict(),
    ]) }).strict(),
    z.object({ method: z.literal('drag'), params: z.union(dragTargets.map(target => target.extend(input))) }).strict(),
    z.object({ method: z.literal('gesture'), params: z.union([
      z.object({ ...absoluteCoordinate, ...gestureFields, ...input }).strict(),
      z.object({ ...relativeCoordinate, ...gestureFields, ...input }).strict(),
    ]) }).strict(),
    operation('batch', { ...app, windowId: windowId.optional(), snapshotId: z.string().min(1).optional(),
      steps: z.array(batchStepSchema(input)).min(1).max(20), stopOnError: z.boolean().optional() }),
    z.object({ method: z.literal('screenshot'), params: z.union([
      z.object({
        ...window, rect: absoluteRect.optional(), relative: z.literal(false).optional(), showsCursor: z.boolean().optional(),
      }).strict(),
      z.object({
        ...window, rect: relativeRect, relative: relativeCoordinate.relative, showsCursor: z.boolean().optional(),
      }).strict(),
    ]) }).strict(),
  ])
}

/** Portable operations for providers without explicit system-input selection. */
export const Request = requestSchema({})

/** Operations for providers supporting explicit system mouse input and keyboard modifiers. */
export const SystemInputRequest = requestSchema(systemInputOption)

/** Native resource fields supplied or completed by the Host before dispatch. */
export const NativeResourceParameters = {
  getState: nativeTraversalLimits,
  drag: z.object({ durationMs: z.number().int().min(1).max(5000), steps: z.number().int().min(1).max(240) }).strict(),
  paste: z.object({ maxClipboardBytes: z.number().int().min(1024), pasteReadTimeoutMs: z.number().int().min(1).max(2 ** 31 - 1),
    ...nativeTraversalLimits.shape,
  }).strict(),
  getClipboard: z.object({ maxClipboardBytes: z.number().int().min(1024) }).strict(),
  setClipboard: z.object({ maxClipboardBytes: z.number().int().min(1024) }).strict(),
  findApps: z.object({ maxAppMatches: z.number().int().min(1).max(1000) }).strict(),
}
/** Native permission, application-icon, held-input, and helper-lifecycle operations; absent from model arguments. */
export const NativeOnlyOperations = [
  operation('permissionStatus', {}),
  operation('applicationIcons', { paths: z.array(z.string().min(1)) }),
  operation('requestPermission', { permission: z.enum(['accessibility', 'screenRecording']) }),
  operation('openPermissionSettings', { permission: z.enum(['accessibility', 'screenRecording']) }),
  operation('getHeldInputs', {}), operation('releaseHeldInputs', {}),
  operation('restartHelper', {}),
] as const

/** Application selection returned only after a successful app selection. */
export const AppResult = z.object({
  appHandle: z.string().min(1).transform(value => value as CuaAppHandle),
  name: z.string(), bundleId: z.string().optional(), running: z.boolean(),
})
const processId = z.number().int().positive().max(2 ** 31 - 1)
const appProcess = z.discriminatedUnion('isRunning', [
  z.object({ isRunning: z.literal(true), pid: processId.optional() }),
  z.object({ isRunning: z.literal(false) }),
])
const appIdentity = z.string().min(1).nullable()
/** Native list records before application names and identifiers are normalized. */
export const NativeAppsResult = z.array(z.intersection(z.union([
  appProcess,
  z.object({ isRunning: z.literal(true).default(true), pid: processId }),
]), z.object({
  id: z.string().min(1).optional(), identity: appIdentity, name: z.string(), bundleId: z.string().optional(),
  isBackground: z.boolean().optional(),
})))
/** Application discovery records with opaque selectors distinguishing applications sharing an id. */
export const AppsResult = z.array(z.intersection(appProcess, z.object({
  id: z.string().min(1), identity: appIdentity, displayName: z.string(),
  isBackground: z.boolean().optional(),
})))
/** Connected displays in global native point coordinates with scale factor. */
export const DisplaysResult = z.array(z.object({
  displayId: z.string().min(1),
  isMain: z.boolean(),
  bounds,
  visibleBounds: bounds,
  scaleFactor: z.number().positive(),
}))
/** Current windows and their global native bounds. */
export const WindowsResult = z.array(z.object({
  windowId, appName: z.string(), title: z.string(), bounds,
  isOnScreen: z.boolean(), onCurrentSpace: z.boolean().nullable(),
  layer: z.number().int().optional(),
  displayId: z.string().min(1).optional(),
  scaleFactor: z.number().positive().optional(),
}))
/** Observed state for the selected application or window. */
export const StateResult = z.object({
  appHandle: z.string().min(1).transform(value => value as CuaAppHandle),
  windowId: windowId.nullable(),
  focusedWindowId: windowId.nullable().optional(),
  snapshotId: z.string().min(1).transform(value => value as CuaSnapshotId),
  tree: z.string(), windows: WindowsResult, truncated: z.boolean(), hasUnreadableElements: z.boolean().optional(),
})
/** Fast single-element query response from getFocusedElement or getElementAtPoint. */
export const ElementQueryResult = z.object({
  appHandle: z.string().min(1).transform(value => value as CuaAppHandle),
  windowId: windowId.nullable(),
  snapshotId: z.string().min(1).transform(value => value as CuaSnapshotId).optional(),
  elementId: elementId.transform(value => value as CuaElementId).optional(),
  element: z.record(z.string(), jsonValue).nullable(),
  line: z.string().optional(),
})
/** Result from event-driven waitFor observation. */
export const WaitForResult = z.object({
  matched: z.boolean(),
  event: z.string(),
  elapsedMs: z.number().nonnegative(),
  notification: z.string().optional(),
  alreadyPresent: z.boolean().optional(),
  windowId: windowId.optional(),
  title: z.string().optional(),
  role: z.string().optional(),
  value: z.string().optional(),
})
/** Result from getClipboard. */
export const ClipboardResult = z.object({
  format: z.string(),
  data: z.string().nullable(),
  availableTypes: z.array(z.string()),
})
/** Result from native batch execution. */
export const BatchResult = z.object({
  completed: z.number().int().nonnegative(),
  total: z.number().int().positive(),
  dispatched: z.boolean(),
  results: z.array(z.object({
    index: z.number().int().nonnegative(),
    op: z.string(),
    ok: z.boolean(),
    result: jsonValue.optional(),
    error: z.object({ index: z.number().int().nonnegative(), op: z.string(), code: z.string(), message: z.string() }).optional(),
  })),
  error: z.object({ index: z.number().int().nonnegative(), op: z.string(), code: z.string(), message: z.string() }).optional(),
})
/** Provider-defined action names for one element, including attribute-setting operations; an element may advertise none. */
export const ActionNamesResult = z.array(z.string())
/** Validates CUA response fields and JSON values; native providers own the nested schema definitions. */
export const ActionSchemaResult = z.object({
  type: z.literal('object'),
  properties: z.object({ argument: z.record(z.string(), jsonValue) }).strict(),
  required: z.union([z.tuple([]), z.tuple([z.literal('argument')])]),
  additionalProperties: z.literal(false),
}).strict().transform(schema => schema as ObjectJsonSchema)
/** Original native PNG and platform window geometry before Host image preparation. */
export const NativeScreenshotResult = z.object({
  mimeType: z.literal('image/png'), data: imageBase64, pixelWidth: pixelDimension, pixelHeight: pixelDimension, windowId,
  bounds: bounds.extend({ width: z.number().positive(), height: z.number().positive() }),
  cropBounds: bounds.optional(),
  coordinateSpace: z.enum(['window-points', 'window-pixels']),
})
/** Encoded model-request image; default input coordinates use these pixel dimensions. */
export const ScreenshotResult = NativeScreenshotResult.extend({
  mimeType: z.enum(['image/png', 'image/jpeg', 'image/webp', 'image/gif']), coordinateSpace: z.literal('screenshot-pixels'),
})
/** Permissions are reported without opening system permission dialogs. */
export const CapabilitiesResult = z.object({
  platform: z.string(), permissions: z.object({ accessibility: z.boolean(), screenRecording: z.boolean() }),
  /** Whether the provider supports application-level accessibility observations. */
  appLevelAccessibility: z.boolean(),
  /** Whether input operations accept explicit system input. */
  systemInput: z.boolean().default(false),
  /** Scopes that support keyboard input. */
  keyboard: z.array(z.enum(['app', 'window'])),
  sessionLocked: z.boolean().nullable(),
  methods: z.array(z.string()), coordinateSpace: z.literal('screenshot-pixels'), browser: z.literal(false),
  diagnostics: z.record(z.string(), z.boolean()).optional(),
})
/** Reports whether the provider successfully executed the requested operation. */
export const ActionResult = z.object({
  /** True when the provider successfully executed the operation; false when no applicable operation was found. */
  dispatched: z.boolean(),
  /** Sampled foreground change; omitted when the provider does not sample this action, null when a requested sample was unavailable. */
  foregroundChanged: z.boolean().nullable().optional(),
})
/** Hover reports whether the selected route moved the user's system pointer. */
export const HoverResult = ActionResult.extend({
  hoverRoute: z.enum(['accessibility', 'system-pointer', 'window-message']),
  systemPointerMoved: z.boolean(),
})
/** Background restoration dispatch and sampled foreground changes; null means the observation was unavailable. */
export const ShowResult = ActionResult.extend({ windowId: windowId.nullable(), foregroundChanged: z.boolean().nullable() })

/** Bounded native PNG thumbnail for human presentation, excluded from model results and saved grants. */
export const ApplicationIcon = z.string().max(65536).regex(/^data:image\/png;base64,[A-Za-z0-9+/]+={0,2}$/)
