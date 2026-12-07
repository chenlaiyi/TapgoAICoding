/**
 * Computer use through the Cua Driver native SDK and its own tools.
 * @module @deepseek-ai/dsh-experimental-computer-use-cua-driver-native
 */

import { release } from 'node:os'
import type { Context } from '@deepseek-ai/cordis'
import Schema from '@deepseek-ai/schemastery'
import { brandString } from '@deepseek-ai/dsh-brand'
import type { ComputerUseProviderName } from '@deepseek-ai/dsh-computer-use/types'
import { createMcpToolDefinition } from '@deepseek-ai/dsh-mcp-client'
import { z } from 'zod'
import type { CuaDriver as NativeDriver } from '@trycua/cua-driver'
import type {} from '@deepseek-ai/dsh-computer-use'
import type {} from '@deepseek-ai/dsh-system-prompt'
import type {} from '@deepseek-ai/dsh-tools'
import { CuaDriverError } from './error.ts'
import { NativeWorkerError } from './errors.ts'
import type { InteractionConfig } from './interaction.ts'
import { restoringDrag, restoringDragSchema } from './restoring-drag.ts'
import { nativeBringToFront } from './native-focus.ts'

export { CuaDriverError, type CuaDriverErrorCode } from './error.ts'

/** Optional supervised native process for hosts without an AppKit main loop. */
export interface Config {
  /** False selects the in-process runtime; an object selects the supervised private process. */
  worker?: false | {
    /** Absolute path to the executable matching the installed SDK version. */
    binaryPath: string
    /** Installed host application identifier used for permission attribution. */
    hostBundleId: string
    /** Maximum private-process startup handshake time in milliseconds. */
    startupTimeoutMs: number
    /** Maximum graceful private-process shutdown time in milliseconds. */
    shutdownTimeoutMs: number
    /** Maximum authorization session lifetime in seconds. */
    maxSessionTtlSeconds: number
    /** Maximum authorization session idle lifetime in seconds. */
    maxIdleTtlSeconds: number
    /** Native user-state observation for desktop foreground drags; false preserves upstream delivery. */
    restoration?: false | InteractionConfig
  }
}

/** Cordis plugin identity for the native Cua Driver provider. */
export const name = 'experimental-computer-use-cua-driver-native'

/** Services required before the native runtime can publish tools. */
export const inject = ['computerUse', 'tools', 'systemPrompt']

/** In-process defaults, or a standard-mode worker owned through inherited stdio. */
export const Config = Schema.object({
  worker: Schema.union([Schema.const(false), Schema.object({
    binaryPath: Schema.string().required(),
    hostBundleId: Schema.string().required(),
    startupTimeoutMs: Schema.natural().min(1).max(Number.MAX_SAFE_INTEGER).default(10_000),
    shutdownTimeoutMs: Schema.natural().min(1).max(Number.MAX_SAFE_INTEGER).default(2_000),
    maxSessionTtlSeconds: Schema.natural().min(1).max(Number.MAX_SAFE_INTEGER).default(86_400),
    maxIdleTtlSeconds: Schema.natural().min(1).max(Number.MAX_SAFE_INTEGER).default(3_600),
    restoration: Schema.union([Schema.const(false), Schema.object({
      helperPath: Schema.string().required(),
      timeoutMs: Schema.natural().min(1).max(2_147_483_647).default(5_000),
      pollMs: Schema.natural().min(1).max(2_147_483_647).default(20),
      leaseMs: Schema.natural().min(1).max(2_147_483_647).default(30_000),
    })]).default(false),
  })]).default(false),
})

const ToolCatalog = z.object({
  tools: z.array(z.object({
    name: z.string().min(1),
    description: z.string().optional(),
    inputSchema: z.record(z.string(), z.unknown()),
    outputSchema: z.unknown().optional(),
  })),
})

/** DeepSeek's function-name alphabet and maximum length are protocol constants. */
const TOOL_NAME = /^[A-Za-z0-9_-]{1,64}$/u

const GUIDANCE = `Cua Driver native computer-use tools operate the host desktop. For native window actions, discover the exact app and window, then get a fresh window snapshot before acting. Use element_token from that snapshot, or coordinates from its screenshot. A new snapshot of that window invalidates its earlier element tokens. Select either target or the legacy pid/window_id fields; do not combine them. For browser actions, bind the exact tab with get_browser_state and use its page refs or viewport screenshot; do not infer viewport coordinates from a native window screenshot.

Prefer background delivery. A refusal does not authorize a foreground retry. Verify the requested outcome from fresh state after an action; a delivered click alone does not prove the outcome. After cancellation, inspect current state before retrying because completed input is not rolled back. Other sessions and applications may change the same desktop.

On macOS, in-process cursor-overlay operations may return facility_unavailable even when screenshots and input work. If no active application is reported, focus is unknown; the presence of another process does not identify what changed it.`

/** Darwin 22 corresponds to macOS 13 Ventura, the minimum OS for prebuilt `@trycua/cua-driver` binaries. */
const MIN_DARWIN_MAJOR = 22

/**
 * Whether the host OS satisfies the minimum version required by the prebuilt native Cua Driver binaries.
 * @param platform - Operating system platform; non-macOS platforms are unrestricted here.
 * @param kernelRelease - OS kernel release string (Darwin 22+ is macOS 13+).
 * @returns False on macOS 12 and earlier so startup skips loading incompatible binaries.
 */
export function supportsNativeCuaDriverHost(
  platform: NodeJS.Platform = process.platform,
  kernelRelease: string = release(),
): boolean {
  if (platform !== 'darwin') return true
  const major = Number.parseInt(kernelRelease, 10)
  return Number.isNaN(major) || major >= MIN_DARWIN_MAJOR
}

/**
 * Own one native runtime and expose its catalog through the MCP result adapter.
 * Startup failures roll back every registration. Unload removes tools, aborts
 * calls and image admission, awaits settlement and SDK shutdown, then releases computer use.
 * @param ctx - context providing the exclusive registration and tool services.
 * @param config - Optional supervised worker and operation bounds.
 * @returns after native import, runtime creation, and tool discovery complete.
 */
export async function apply(ctx: Context, config: Config): Promise<void> {
  if (!supportsNativeCuaDriverHost()) return
  const lifetime = new AbortController()
  const pending = new Set<Promise<unknown>>()
  let driver: NativeDriver | undefined
  // Cordis announces disposal before it awaits asynchronous plugin startup.
  ctx.on('internal/plugin', (fiber) => {
    if (fiber === ctx.fiber && fiber.uid === null) lifetime.abort()
  }, { global: true })
  let ready: Promise<void> = Promise.resolve()
  const dispose = ctx.effect(function* () {
    yield ctx.computerUse.register(brandString<ComputerUseProviderName>('cua-driver-native'))
    yield async () => {
      lifetime.abort()
      // apply() reports startup failure; teardown still owns its native handle.
      await ready.catch(() => {})
      await Promise.allSettled(pending)
      if (driver !== undefined) {
        try {
          await driver.shutdown()
        } catch (error) {
          if (config.worker) throw new NativeWorkerError('shutdown', error)
          throw error
        }
        driver.uniffiDestroy()
      }
    }
    const child = ctx.plugin({
      name: 'computer-use-cua-driver-native-runtime',
      inject: ['tools', 'systemPrompt'],
      apply: mountRuntime,
    })
    yield child.dispose
    ready = Promise.resolve(child).then(() => {})
  }, 'computer-use-cua-driver-native.runtime')
  try {
    await ready
  } catch (error) {
    await dispose()
    throw error
  }

  /** The child owns tool registrations; the outer effect owns native teardown. */
  async function mountRuntime(inner: Context): Promise<void> {
    const { CuaDriver, SessionPermissionMode } = await import('@trycua/cua-driver')
    lifetime.signal.throwIfAborted()
    // The generated constructor returns its class with an owned binding handle,
    // but declares only CuaDriverLike, which omits uniffiDestroy().
    const worker = config.worker
    if (worker && Object.keys(process.env).some(key => key.startsWith('CUA_DRIVER_'))) {
      throw new NativeWorkerError('configuration')
    }
    let activeDriver: NativeDriver
    try {
      activeDriver = driver = (!worker
        ? CuaDriver.create({ embedded: true, claudeCodeCompatibility: false })
        : CuaDriver.createPrivateWorker({
          binaryPath: worker.binaryPath,
          hostBundleId: worker.hostBundleId,
          startupTimeoutMs: BigInt(worker.startupTimeoutMs),
          shutdownTimeoutMs: BigInt(worker.shutdownTimeoutMs),
          configuredDriver: {
            claudeCodeCompatibility: false,
            authorization: {
              allowedModes: [SessionPermissionMode.Standard],
              compatibilityMode: SessionPermissionMode.Standard,
              unrestrictedAcknowledged: false,
              maxSessionTtlSeconds: BigInt(worker.maxSessionTtlSeconds),
              maxIdleTtlSeconds: BigInt(worker.maxIdleTtlSeconds),
            },
          },
          environment: [],
          inheritStderr: false,
        })) as NativeDriver
    } catch (error) {
      if (worker) throw new NativeWorkerError('startup', error)
      throw error
    }
    let rawCatalog: string
    try {
      rawCatalog = await activeDriver.listToolsJson({ signal: lifetime.signal })
    } catch (error) {
      lifetime.signal.throwIfAborted()
      if (worker) throw new NativeWorkerError('startup', error)
      throw error
    }
    const catalog = ToolCatalog.parse(JSON.parse(rawCatalog))
    lifetime.signal.throwIfAborted()
    const restoration = worker && worker.restoration
    let queue = Promise.resolve()
    let quarantined = false
    const quiesce = async () => {
      quarantined = true
      try { await activeDriver.shutdown() }
      catch (error) { throw new NativeWorkerError('shutdown', error) }
    }
    const names = new Set<string>()
    for (const tool of catalog.tools) {
      const publicName = `cua_driver_native__${tool.name}`
      if (!TOOL_NAME.test(publicName)) {
        throw new Error(`Cua Driver tool "${tool.name}" exceeds the supported function-name format`)
      }
      if (names.has(publicName)) throw new Error(`Cua Driver listed tool "${tool.name}" more than once`)
      names.add(publicName)
      const definition = createMcpToolDefinition(inner, {
        name: publicName,
        rawName: tool.name,
        description: tool.description ?? '',
        inputSchema: restoration && tool.name === 'drag' ? restoringDragSchema(tool.inputSchema) : tool.inputSchema,
        outputSchema: tool.outputSchema,
        includeStructuredContent: true,
        async call(args, execution) {
          const combined = AbortSignal.any([execution.signal, lifetime.signal])
          combined.throwIfAborted()
          const invoke = async (name: string, values: Record<string, unknown>, signal: AbortSignal): Promise<unknown> => {
            const result = await activeDriver.callTool(name, JSON.stringify(values), { signal }).catch((error: unknown) => {
              signal.throwIfAborted()
              if (worker) throw new NativeWorkerError('call', error)
              throw new CuaDriverError(error instanceof Error ? error.message : String(error), 'CUA_DRIVER_FAILED', { cause: error })
            })
            signal.throwIfAborted()
            try {
              const decoded: unknown = JSON.parse(result.rawJson)
              return decoded
            } catch (error) {
              if (worker) throw new NativeWorkerError('call', error)
              throw new CuaDriverError(`Cua Driver tool "${name}" returned a result that is not JSON`, 'CUA_DRIVER_INVALID_RESULT', { cause: error })
            }
          }
          const run = async (): Promise<unknown> => {
            combined.throwIfAborted()
            if (quarantined) throw new NativeWorkerError('quarantined')
            if (restoration && tool.name === 'drag') return restoringDrag(args, restoration, invoke, combined, quiesce)
            if (restoration && tool.name === 'bring_to_front') return nativeBringToFront(args, restoration, invoke, combined)
            return invoke(tool.name, args, combined)
          }
          if (!restoration) return run()
          // The provider owns the desktop lease; SDK calls cannot interleave with its restore.
          const operation = queue.then(run)
          queue = operation.then(() => {}, () => {})
          return operation
        },
      })
      inner.tools.register(definition)
    }
    inner.on('tools/execute', async (exec, next) => {
      if (!names.has(exec.name)) return next()
      const upstream = exec.signal
      exec.signal = AbortSignal.any([upstream, lifetime.signal])
      const operation = Promise.resolve().then(next)
      pending.add(operation)
      try {
        return await operation
      } finally {
        pending.delete(operation)
        exec.signal = upstream
      }
    })
    inner.systemPrompt.section({
      name: 'computer-use:cua-driver-native',
      order: inner.systemPrompt.getSectionOrder('TOOL_COMPUTER_USE'),
      text: GUIDANCE,
      retirement: 'The instructions for computer-use:cua-driver-native no longer apply.',
    })
  }
}
