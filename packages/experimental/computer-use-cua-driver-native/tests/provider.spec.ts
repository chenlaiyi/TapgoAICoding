/** Native SDK lifecycle and catalog behavior without desktop access. */
import { rm } from 'node:fs/promises'
import PersistedSessionDataService from '@deepseek-ai/dsh-session-data-persisted'
import SessionProjectionRegistry from '@deepseek-ai/dsh-session-projection'
import { createInteractionFixture } from './fixtures/interaction-helper.ts'
import { executeToolFixture } from '@deepseek-ai/dsh-tool-testkit'

import * as NativeToolRegistry from '@deepseek-ai/dsh-tool-registry-native'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { Context } from '@deepseek-ai/cordis'
import ComputerUseRegistry from '@deepseek-ai/dsh-computer-use'
import { brandString } from '@deepseek-ai/dsh-brand'
import type { ComputerUseProviderName } from '@deepseek-ai/dsh-computer-use/types'
import SystemPrompt from '@deepseek-ai/dsh-system-prompt'
import ToolRuntime from '@deepseek-ai/dsh-tools'
import type { ToolCallId } from '@deepseek-ai/dsh-llm'
import * as NativeProvider from '../src/index.ts'
import { catalog, fixture, resetFixture } from './fixtures/cua-driver.ts'

const osMock = vi.hoisted(() => ({ releaseOverride: undefined as string | undefined }))
vi.mock('node:os', async (importOriginal) => {
  const actual = await importOriginal<typeof import('node:os')>()
  return { ...actual, release: () => osMock.releaseOverride ?? actual.release() }
})
vi.mock('@trycua/cua-driver', async () => import('./fixtures/cua-driver.ts'))

const helperRoots: string[] = []
let ctx: Context

beforeEach(async () => {
  resetFixture()
  ctx = new Context()
  await ctx.plugin(ComputerUseRegistry)
  await ctx.plugin(PersistedSessionDataService)
  await ctx.plugin(SessionProjectionRegistry)
  await ctx.plugin(SystemPrompt)
  await ctx.plugin(ToolRuntime)
  await ctx.plugin(NativeToolRegistry)
})

afterEach(async () => {
  await ctx.fiber.dispose()
  for (const root of helperRoots.splice(0)) await rm(root, { recursive: true, force: true })
})

function execute(rawName: string, args: Record<string, unknown> = {}) {
  return executeToolFixture(ctx, {
    name: `cua_driver_native__${rawName}`,
    callId: brandString<ToolCallId>('native-test'),
    arguments: args,
    signal: new AbortController().signal,
  })
}

describe('Cua Driver native provider', () => {
  it('owns a standard-mode worker and preserves raw native actions', async () => {
    const fiber = ctx.plugin(NativeProvider, { worker: { binaryPath: '/signed/cua-driver', hostBundleId: 'com.example.desktop' } })
    await fiber
    expect(fixture.createOptions).toBeUndefined()
    expect(fixture.workerOptions).toMatchObject({ binaryPath: '/signed/cua-driver', hostBundleId: 'com.example.desktop',
      configuredDriver: { authorization: { allowedModes: [0], compatibilityMode: 0, unrestrictedAcknowledged: false } } })
    expect((await execute('click', { pid: 9, window_id: 7 })).isError).toBe(false)
    await fiber.dispose()
    expect(fixture.shutdowns).toBe(1)
    expect(fixture.destroys).toBe(1)
  })

  it('rejects worker policy replacement before starting a process', async () => {
    vi.stubEnv('CUA_DRIVER_PERMISSION_MODE', 'bounded')
    try {
      await expect(ctx.plugin(NativeProvider, { worker: { binaryPath: '/signed/cua-driver', hostBundleId: 'com.example.desktop' } })).rejects.toMatchObject({ code: 'NATIVE_WORKER_CONFIGURATION_INVALID' })
      expect(fixture.creates).toBe(0)
      expect(ctx.computerUse.providerName).toBeUndefined()
    } finally { vi.unstubAllEnvs() }
  })

  it('reports worker startup failure without retaining the provider', async () => {
    fixture.createError = new Error('worker handshake failed')
    await expect(ctx.plugin(NativeProvider, { worker: { binaryPath: '/signed/cua-driver', hostBundleId: 'com.example.desktop' } })).rejects.toMatchObject({ code: 'NATIVE_WORKER_STARTUP_FAILED' })
    expect(ctx.computerUse.providerName).toBeUndefined()
  })

  it('closes a worker whose catalog discovery fails', async () => {
    fixture.list = async () => { throw new Error('worker discovery failed') }
    await expect(ctx.plugin(NativeProvider, { worker: { binaryPath: '/signed/cua-driver', hostBundleId: 'com.example.desktop' } })).rejects.toMatchObject({ code: 'NATIVE_WORKER_STARTUP_FAILED' })
    expect(fixture.shutdowns).toBe(1)
    expect(fixture.destroys).toBe(1)
    expect(ctx.computerUse.providerName).toBeUndefined()
  })

  it('warns against replaying input after a worker call loses its result', async () => {
    fixture.call = async () => { throw new Error('worker exited after input') }
    await ctx.plugin(NativeProvider, { worker: { binaryPath: '/signed/cua-driver', hostBundleId: 'com.example.desktop' } })
    const result = await execute('click', { pid: 9, window_id: 7 })
    expect(result.isError).toBe(true)
    expect(JSON.stringify(result.content)).toContain('input may already have been delivered')
    expect(fixture.calls).toHaveLength(1)
  })

  it.skipIf(process.platform === 'win32')('logs restoration through the MCP adapter and excludes interleaved SDK calls', async () => {
    const helper = await createInteractionFixture()
    helperRoots.push(helper.root)
    const dragStarted: PromiseWithResolvers<void> = Promise.withResolvers()
    const dragFinished = Promise.withResolvers<unknown>()
    const clickEntered: PromiseWithResolvers<void> = Promise.withResolvers()
    fixture.call = async (name) => {
      if (name === 'check_permissions') return { content: [], structuredContent: { source: { pid: 123 } } }
      if (name === 'drag') { dragStarted.resolve(); return dragFinished.promise }
      return { content: [{ type: 'text', text: 'click delivered' }] }
    }
    await ctx.plugin(NativeProvider, { worker: { binaryPath: '/signed/cua-driver', hostBundleId: 'com.example.desktop', restoration: helper.config } })
    const schema = ctx.tools.getAll().find(tool => tool.name === 'cua_driver_native__drag')
    expect(schema?.parameters).toMatchObject({ properties: { restore_user_state: { type: 'boolean' } } })
    ctx.on('tools/execute', (execution, next) => {
      if (execution.name === 'cua_driver_native__click') clickEntered.resolve()
      return next()
    }, { prepend: true })
    const drag = execute('drag', { scope: 'desktop', delivery_mode: 'foreground', from_x: 1, from_y: 2, to_x: 3, to_y: 4 })
    await dragStarted.promise
    const click = execute('click', { pid: 1, window_id: 7 })
    try {
      await clickEntered.promise
      expect(fixture.calls.map(call => call.name)).toEqual(['check_permissions', 'drag'])
    } finally { dragFinished.resolve({ content: [], structuredContent: { effect: 'unverifiable' } }) }
    const result = await drag
    expect(result.isError).toBe(false)
    expect(JSON.stringify(result.content)).toContain('focus_restored=true, pointer_restored=true')
    expect((await click).isError).toBe(false)
    expect(fixture.calls.map(call => call.name)).toEqual(['check_permissions', 'drag', 'click'])
  })

  it.skipIf(process.platform === 'win32')('retains skipped-restoration diagnostics in model-visible MCP errors', async () => {
    const helper = await createInteractionFixture('outside_input_or_activation')
    helperRoots.push(helper.root)
    fixture.call = async name => name === 'check_permissions'
      ? { content: [], structuredContent: { source: { pid: 123 } } }
      : { content: [], structuredContent: { effect: 'unverifiable' } }
    await ctx.plugin(NativeProvider, { worker: { binaryPath: '/signed/cua-driver', hostBundleId: 'com.example.desktop', restoration: helper.config } })
    const result = await execute('drag', { scope: 'desktop', delivery_mode: 'foreground' })
    expect(result.isError).toBe(true)
    const text = result.content.filter(item => item.type === 'text').map(item => item.text).join('\n')
    expect(text).toContain('outside_input_or_activation')
    expect(text).toContain('"external_source_pids":[3000]')
    expect(text).toContain('"driver_pid":123')
  })

  it.skipIf(process.platform === 'win32')('quarantines SDK admission after an uncertain protected drag result', async () => {
    const helper = await createInteractionFixture(); helperRoots.push(helper.root)
    fixture.call = async (name) => {
      if (name === 'check_permissions') return { content: [], structuredContent: { source: { pid: 123 } } }
      throw new Error('lost drag result')
    }
    await ctx.plugin(NativeProvider, { worker: {
      binaryPath: '/signed/cua-driver', hostBundleId: 'com.example.desktop', restoration: helper.config,
    } })
    expect((await execute('drag', { scope: 'desktop', delivery_mode: 'foreground' })).isError).toBe(true)
    expect(fixture.shutdowns).toBe(1)
    const calls = fixture.calls.length
    const next = await execute('click', { pid: 9, window_id: 7 })
    expect(next.isError).toBe(true)
    expect(JSON.stringify(next.content)).toContain('Restart the Host')
    expect(fixture.calls).toHaveLength(calls)
  })

  it('preserves explicit foreground trusted browser input without substituting a synthetic route', async () => {
    await ctx.plugin(NativeProvider)
    const args = { target_id: 'browser-1', tab_id: 'tab-1', ref: 'p1:0', input_route: 'trusted', delivery_mode: 'foreground' }
    const result = await execute('browser_click', args)
    expect(result.isError).toBe(false)
    expect(fixture.calls).toMatchObject([{ name: 'browser_click', args }])
  })

  it('registers the upstream catalog and calls its raw names', async () => {
    const fiber = ctx.plugin(NativeProvider)
    await fiber
    expect(ctx.computerUse.providerName).toBe('cua-driver-native')
    expect(fixture.createOptions).toEqual({ embedded: true, claudeCodeCompatibility: false })
    expect(ctx.tools.getAll().map(tool => tool.name)).toEqual(catalog.tools.map(tool => `cua_driver_native__${tool.name}`))
    const result = await execute('click', { pid: 9, window_id: 7 })
    expect(result.isError).toBe(false)
    expect(fixture.calls).toMatchObject([{ name: 'click', args: { pid: 9, window_id: 7 } }])
    await fiber.dispose()
    expect(ctx.tools.getAll()).toEqual([])
    expect(ctx.computerUse.providerName).toBeUndefined()
    expect(fixture.shutdowns).toBe(1)
    expect(fixture.destroys).toBe(1)
  })

  it('rejects another provider before importing or creating a native runtime', async () => {
    const release = ctx.computerUse.register(brandString<ComputerUseProviderName>('another-driver'))
    await expect(ctx.plugin(NativeProvider)).rejects.toThrow('already registered')
    expect(fixture.creates).toBe(0)
    expect(ctx.computerUse.providerName).toBe('another-driver')
    await release()
  })

  it('rolls back a failed native constructor', async () => {
    fixture.createError = new Error('native library initialization failed')
    await expect(ctx.plugin(NativeProvider)).rejects.toThrow('native library initialization failed')
    expect(ctx.computerUse.providerName).toBeUndefined()
    expect(ctx.tools.getAll()).toEqual([])
    expect(fixture.shutdowns).toBe(0)
  })

  it('accepts upstream tools whose optional description is absent', async () => {
    fixture.list = async () => JSON.stringify({ tools: [{ name: 'check_permissions', inputSchema: { type: 'object', properties: {} } }] })
    await ctx.plugin(NativeProvider)
    expect(ctx.tools.getAll()[0]?.description).toBe('')
  })

  it.each([
    ['invalid JSON', '{'],
    ['missing catalog', '{}'],
    ['duplicate names', JSON.stringify({ tools: [catalog.tools[0], catalog.tools[0]] })],
    ['invalid function name', JSON.stringify({ tools: [{ ...catalog.tools[0], name: 'x'.repeat(70) }] })],
  ])('rolls back the native runtime after %s', async (_label, response) => {
    fixture.list = async () => response
    await expect(ctx.plugin(NativeProvider)).rejects.toThrow()
    expect(ctx.computerUse.providerName).toBeUndefined()
    expect(ctx.tools.getAll()).toEqual([])
    expect(fixture.shutdowns).toBe(1)
    expect(fixture.destroys).toBe(1)
  })

  it('preserves native tool refusals as model-visible errors', async () => {
    fixture.call = async () => ({ isError: true, content: [{ type: 'text', text: 'background_unavailable' }] })
    await ctx.plugin(NativeProvider)
    const result = await execute('click', { pid: 9, window_id: 7 })
    expect(result.isError).toBe(true)
    expect(result.content).toEqual([{ type: 'text', text: 'Error: background_unavailable' }])
  })

  it.each([new Error('native helper unavailable'), 'native helper unavailable'])('classifies a native SDK call failure: %s', async (failure) => {
    fixture.call = async () => { throw failure }
    await ctx.plugin(NativeProvider)
    const result = await execute('click', { pid: 9, window_id: 7 })
    expect(result.error?.info).toEqual({ name: 'CuaDriverError', code: 'CUA_DRIVER_FAILED' })
    expect(result.content).toEqual([{ type: 'text', text: 'Error: native helper unavailable' }])
  })

  it('reports cancellation instead of a native failure once the caller cancels', async () => {
    const called: PromiseWithResolvers<void> = Promise.withResolvers()
    fixture.call = async (_name, _args, signal) => {
      called.resolve()
      await new Promise(resolve => signal?.addEventListener('abort', resolve, { once: true }))
      throw new Error('native call interrupted')
    }
    await ctx.plugin(NativeProvider)
    const controller = new AbortController()
    const result = executeToolFixture(ctx, {
      name: 'cua_driver_native__click', callId: brandString<ToolCallId>('native-cancel'), arguments: { pid: 9, window_id: 7 }, signal: controller.signal,
    })
    await called.promise
    controller.abort(new Error('Stop clicking'))
    expect((await result).error).toEqual({ message: 'Stop clicking', info: { name: 'AbortError', code: 'ABORTED' } })
  })

  it('classifies a native result that is not JSON', async () => {
    fixture.rawJson = '{not json'
    await ctx.plugin(NativeProvider)
    const result = await execute('click', { pid: 9, window_id: 7 })
    expect(result.error?.info).toEqual({ name: 'CuaDriverError', code: 'CUA_DRIVER_INVALID_RESULT' })
    expect(result.content).toEqual([{ type: 'text', text: 'Error: Cua Driver tool "click" returned a result that is not JSON' }])
  })

  it('leaves an unrelated tool running when the native provider unloads', async () => {
    const started = Promise.withResolvers<AbortSignal>()
    const settled = Promise.withResolvers<boolean>()
    const controller = new AbortController()
    const fiber = ctx.plugin(NativeProvider)
    await fiber
    ctx.tools.register({
      name: 'unrelated', description: 'Independent tool.', parameters: { type: 'object' },
      output: { schema: { type: 'boolean' }, render: () => [{ type: 'text', text: 'Done.' }] },
      execute(_args, exec) {
        started.resolve(exec.signal)
        return settled.promise
      },
    })
    const result = executeToolFixture(ctx, {
      name: 'unrelated', callId: brandString<ToolCallId>('unrelated'), arguments: {}, signal: controller.signal,
    })
    try {
      const signal = await started.promise
      await fiber.dispose()
      expect(signal).toBe(controller.signal)
      expect(signal.aborted).toBe(false)
      expect(fixture.shutdowns).toBe(1)
      expect(fixture.destroys).toBe(1)
      expect(ctx.tools.getAll().map(tool => tool.name)).toEqual(['unrelated'])
    } finally {
      settled.resolve(true)
      await result
    }
    expect((await result).isError).toBe(false)
  })

  it('retains the reservation until aborted calls and native shutdown settle', async () => {
    const called: PromiseWithResolvers<void> = Promise.withResolvers()
    const callSettled = Promise.withResolvers<unknown>()
    const shutdownStarted: PromiseWithResolvers<void> = Promise.withResolvers()
    const shutdownSettled: PromiseWithResolvers<void> = Promise.withResolvers()
    fixture.call = async () => {
      called.resolve()
      return callSettled.promise
    }
    fixture.shutdown = async () => {
      shutdownStarted.resolve()
      await shutdownSettled.promise
    }
    const fiber = ctx.plugin(NativeProvider)
    await fiber
    const result = execute('click', { pid: 9, window_id: 7 })
    await called.promise
    const disposal = fiber.dispose()
    try {
      await vi.waitFor(() => {
        expect(fixture.calls[0]?.signal?.aborted).toBe(true)
        expect(ctx.tools.getAll()).toEqual([])
      })
      expect(ctx.computerUse.providerName).toBe('cua-driver-native')
      expect(() => ctx.computerUse.register(brandString<ComputerUseProviderName>('replacement'))).toThrow('already registered')
      callSettled.resolve({ content: [{ type: 'text', text: 'late native completion' }] })
      await shutdownStarted.promise
      expect(ctx.computerUse.providerName).toBe('cua-driver-native')
      expect(fixture.destroys).toBe(0)
    } finally {
      callSettled.resolve({ content: [] })
      shutdownSettled.resolve()
      await disposal
    }
    expect((await result).isError).toBe(true)
    expect(ctx.computerUse.providerName).toBeUndefined()
    expect(fixture.destroys).toBe(1)
  })

  it.each([['tools', ToolRuntime], ['systemPrompt', SystemPrompt]] as const)('closes the old native runtime before %s restarts it', async (_name, service) => {
    const shutdownStarted: PromiseWithResolvers<void> = Promise.withResolvers()
    const shutdownSettled: PromiseWithResolvers<void> = Promise.withResolvers()
    fixture.shutdown = async () => {
      shutdownStarted.resolve()
      await shutdownSettled.promise
    }
    const fiber = ctx.plugin(NativeProvider)
    await fiber
    const dependency = [...ctx.registry.get(service)!.fibers][0]!
    const restart = dependency.restart()
    try {
      await shutdownStarted.promise
      expect(fixture.creates).toBe(1)
      expect(fixture.destroys).toBe(0)
      expect(ctx.computerUse.providerName).toBe('cua-driver-native')
    } finally {
      shutdownSettled.resolve()
      await restart
      await fiber
    }
    await vi.waitFor(() => { expect(fixture.creates).toBe(2) })
    expect(fixture.shutdowns).toBe(1)
    expect(fixture.destroys).toBe(1)
    expect((await execute('check_permissions')).isError).toBe(false)
    await fiber.dispose()
    expect(fixture.shutdowns).toBe(2)
    expect(fixture.destroys).toBe(2)
  })

  it('interrupts discovery when unloaded during startup', async () => {
    const started: PromiseWithResolvers<void> = Promise.withResolvers()
    fixture.list = signal => new Promise((_resolve, reject) => {
      started.resolve()
      signal?.addEventListener('abort', () => { reject(new Error('Native discovery aborted')) }, { once: true })
    })
    const fiber = ctx.plugin(NativeProvider)
    const readiness = Promise.resolve(fiber).catch(() => undefined)
    await started.promise
    await fiber.dispose()
    await readiness
    expect(ctx.computerUse.providerName).toBeUndefined()
    expect(ctx.tools.getAll()).toEqual([])
    expect(fixture.shutdowns).toBe(1)
    expect(fixture.destroys).toBe(1)
  })

  it.each([false, true])('keeps the reservation when native shutdown cannot prove completion (worker=%s)', async (worker) => {
    fixture.shutdown = async () => { throw new Error('Native shutdown failed') }
    const fiber = ctx.plugin(NativeProvider, worker ? { worker: { binaryPath: '/signed/cua-driver', hostBundleId: 'com.example.desktop' } } : {})
    await fiber
    await fiber.dispose()
    expect(ctx.tools.getAll()).toEqual([])
    expect(ctx.computerUse.providerName).toBe('cua-driver-native')
    expect(fixture.destroys).toBe(0)
    expect(() => ctx.computerUse.register(brandString<ComputerUseProviderName>('replacement'))).toThrow('already registered')
  })

  it('evaluates macOS 13 minimum Darwin kernel support for prebuilt Cua Driver binaries', () => {
    expect(NativeProvider.supportsNativeCuaDriverHost('win32', '10.0.19045')).toBe(true)
    expect(NativeProvider.supportsNativeCuaDriverHost('linux', '6.8.0')).toBe(true)
    expect(NativeProvider.supportsNativeCuaDriverHost('darwin', '21.6.0')).toBe(false)
    expect(NativeProvider.supportsNativeCuaDriverHost('darwin', '22.0.0')).toBe(true)
    expect(NativeProvider.supportsNativeCuaDriverHost('darwin', '24.5.0')).toBe(true)
    expect(NativeProvider.supportsNativeCuaDriverHost('darwin', 'unknown')).toBe(true)
  })

  it.skipIf(process.platform !== 'darwin')('skips native Cua Driver startup on macOS 12 and earlier without failing boot', async () => {
    osMock.releaseOverride = '21.6.0'
    try {
      const fiber = ctx.plugin(NativeProvider, { worker: { binaryPath: '/signed/cua-driver', hostBundleId: 'com.example.desktop' } })
      await fiber
      expect(fixture.creates).toBe(0)
      expect(ctx.computerUse.providerName).toBeUndefined()
      expect(ctx.tools.getAll()).toEqual([])
      await fiber.dispose()
    } finally {
      osMock.releaseOverride = undefined
    }
  })
})
