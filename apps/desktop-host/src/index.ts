/** Launch the Desktop profile through the Web application and report its URL to Electron. */

import { delimiter, isAbsolute, join } from 'node:path'
import { parseArgs } from 'node:util'
import { randomUUID } from 'node:crypto'
import { fileURLToPath } from 'node:url'
import type { PluginOperationRunId } from '@deepseek-ai/dsh-plugin-manager/diagnostic'
import { formatFatalDiagnostic } from './fatal-diagnostic.ts'
import { loadLayeredEnv, loadProfileDirectory, reportSkippedBundles } from '@deepseek-ai/dsh-app-boot'
import { runProfile } from '@deepseek-ai/dsh/profile-boot'
import type {} from '@deepseek-ai/dsh-client-connection'
import type {} from '@deepseek-ai/dsh-host-webserver'
import type {} from '@deepseek-ai/dsh-deepseek-account'
import { resolveDshHome } from '@deepseek-ai/dsh-home-paths'
import { localDragResource } from './file-drag.ts'
import * as sharedTexture from './shared-texture.ts'

import { installDesktopUpdateTaskControl } from './update-tasks.ts'
import { installDesktopQuitInspection } from './quit-inspection.ts'
import { installPlatformSessionPublisher } from './platform-session.ts'
import { resolveMobileOrigin } from './mobile-origin.ts'
import { resolveLanAccess } from './lan-access.ts'
import { startLanProxy, type LanProxy } from './lan-proxy.ts'
import { relayDeviceId, remoteRelayOrigin, resolveRemoteRelay, startRemoteRelay } from './remote-relay.ts'
import { installOperationDiagnostics } from './operation-diagnostics.ts'
import { DesktopAuthenticationEnd, receiveDesktopSecret } from './authentication.ts'
import * as DesktopAuthentication from '@deepseek-ai/dsh-host-authentication-desktop'
import type { MobilePairingControl } from '@deepseek-ai/dsh-host-authentication-token'

async function main(): Promise<void> {
  const runId = randomUUID() as PluginOperationRunId
  const authentication = receiveDesktopSecret(process)
  if (process.connected) process.send?.({ type: 'starting', runId }, (error) => {
    if (error !== null) authentication.dispose()
  })
  const send = (message: object): Promise<void> => new Promise((resolve, reject) => {
    if (!process.connected || process.send === undefined) { resolve(); return }
    process.send(message, (error) => { if (error === null) resolve(); else reject(error) })
  })
  let secret: string
  try {
    secret = await authentication.secret
    authentication.signal.throwIfAborted()
  } catch (error) {
    if (!(error instanceof DesktopAuthenticationEnd)) throw error
    if (error.kind === 'shutdown') await send({ type: 'shutdown-complete' })
    if (process.connected) process.disconnect()
    return
  }
  const runtimeDir = process.argv[2] as string
  const projectDir = process.argv[3] as string
  const { values, positionals: [pnpm, nodeBin] } = parseArgs({
    args: process.argv.slice(5),
    allowPositionals: true,
    options: { 'frame-receiver-path': { type: 'string' } },
  })
  const receiverPath = values['frame-receiver-path']
  if (receiverPath !== undefined && !isAbsolute(receiverPath)) throw new Error('--frame-receiver-path must be absolute')
  // Set before the launch-environment snapshot and profile evaluation; empty means the payload sits beside the runtime directory.
  process.env.DSH_PRIMARY_RUNTIME = process.argv[4] || join(runtimeDir, '..', 'runtime', 'primary-runtime')
  const installAnchor = join(runtimeDir, 'node_modules', '@deepseek-ai', 'dsh-desktop-host', 'package.json')
  const profile = loadProfileDirectory('dsh', projectDir, installAnchor)
  reportSkippedBundles('dsh', profile)
  const environment = loadLayeredEnv('dsh')
  const relay = resolveRemoteRelay(process.env, join(resolveDshHome(), 'tapgo-mobile-relay'), join(runtimeDir, '..', '..', process.platform === 'win32' ? 'frpc.exe' : 'frpc'))
  const relayId = relay === undefined ? undefined : relayDeviceId(relay.stateDirectory)
  const mobile = resolveMobileOrigin(relay === undefined
    ? process.env.TAPGO_MOBILE_HTTPS_ORIGIN
    : remoteRelayOrigin(relay, relayId ?? relayDeviceId(relay.stateDirectory)))
  const lan = resolveLanAccess(process.env)
  const mobileAccess = mobile !== undefined || lan !== undefined
  const trustedHosts = [...new Set([mobile?.authority, lan?.authority]
    .filter((authority): authority is string => authority !== undefined))]
  const application = runProfile({
    environment,
    profile: 'desktop',
    resolvedProfile: { profile, installAnchor },
    patchFiles: mobileAccess ? [fileURLToPath(new URL('../mobile-picker.overlay.yml', import.meta.url))] : [],
    args: ['--no-open', '--host', '127.0.0.1', '--port', mobile !== undefined && relay === undefined ? '19388' : '0',
      ...trustedHosts.flatMap(authority => ['--trusted-host', authority])],
    ...(pnpm === undefined ? {} : {
      packageManager: {
        command: process.execPath,
        args: ['--expose-internals', pnpm],
        env: {
          ELECTRON_RUN_AS_NODE: '1',
          DSH_DESKTOP_NODE_EXECUTABLE: process.execPath,
          PATH: `${nodeBin ?? ''}${delimiter}${process.env.PATH ?? ''}`,
        },
      },
    }),
  })
  let stopping: Promise<void> | undefined
  let closeRelay: (() => Promise<void>) | undefined
  let lanEntry: LanProxy | undefined
  const dragReads = new Map<number, AbortController>()
  const dragTasks = new Set<Promise<void>>()
  const control: {
    updateTasks?: ReturnType<typeof installDesktopUpdateTaskControl>
    quitInspection?: ReturnType<typeof installDesktopQuitInspection>
  } = {}
  const stop = (): Promise<void> => stopping ??= (async () => {
    for (const abort of dragReads.values()) abort.abort()
    await Promise.allSettled(dragTasks)
    // Startup failure is reported by main; shutdown only owns a tree that booted.
    await closeRelay?.()
    await lanEntry?.close().catch(() => undefined)
    const running = await application.catch(() => undefined)
    await running?.shutdown.shutdown(0)
    await send({ type: 'shutdown-complete' })
    if (process.connected) process.disconnect()
    // A handle a disposed plugin left open would otherwise keep the Host alive past the shell's graceful
    // deadline; a startup failure keeps its own diagnostic exit.
    if (running !== undefined) process.exit()
  })()
  process.on('message', (message: unknown) => {
    if (typeof message !== 'object' || message === null || !('type' in message)) return
    if (message.type === 'shutdown') { void stop(); return }
    if (message.type === 'file-drag-cancel') {
      if ('requestId' in message && typeof message.requestId === 'number') dragReads.get(message.requestId)?.abort()
      return
    }
    if (message.type === 'file-drag-resource') {
      if (!('requestId' in message) || typeof message.requestId !== 'number' || !Number.isSafeInteger(message.requestId)
        || !('address' in message) || typeof message.address !== 'string') return
      const { requestId, address } = message
      const abort = new AbortController()
      dragReads.set(requestId, abort)
      const task = (async () => {
        try {
          if (stopping !== undefined) throw new Error('Host stopping')
          const { ctx } = await application
          const resource = await localDragResource(ctx, address, abort.signal)
          await send({ type: 'file-drag-resource', requestId, resource })
        } catch (error) {
          if (!abort.signal.aborted) console.error(error)
          await send({ type: 'file-drag-resource', requestId, resource: null, error: 'File drag resource unavailable' })
        } finally { dragReads.delete(requestId) }
      })().catch((error: unknown) => { console.error(error) })
      dragTasks.add(task)
      void task.finally(() => { dragTasks.delete(task) })
      return
    }
    if (message.type === 'quit-inspection') {
      if (!('requestId' in message) || !Number.isSafeInteger(message.requestId)) return
      const requestId = message.requestId
      void (async () => {
        try {
          if (stopping !== undefined || control.quitInspection === undefined) throw new Error('desktop quit: Host is unavailable')
          const inspection = await control.quitInspection()
          await send({ type: 'quit-inspection', requestId, ...inspection })
        } catch (error) {
          // The shell treats an unknown state as interruptible work and asks before quitting.
          await send({ type: 'quit-inspection', requestId, activeTasks: true, scheduledTasks: false,
            error: error instanceof Error ? error.message : String(error) })
        }
      })().catch((error: unknown) => { console.error(error) })
      return
    }
    if (message.type === 'mobile-pairing') {
      if (!('requestId' in message) || !Number.isSafeInteger(message.requestId)
        || !('action' in message) || !['create', 'list', 'revoke'].includes(String(message.action))) return
      void (async () => {
        try {
          if (stopping !== undefined || (mobile === undefined && lan === undefined)) throw new Error('mobile pairing is unavailable')
          const pairing = (): MobilePairingControl => {
            const service = ctx.get('mobilePairing')
            if (service === undefined) throw new Error('mobile pairing requires the token authentication plugin')
            return service
          }
          if (message.action === 'create') {
            if (!('name' in message) || typeof message.name !== 'string') return
            const primaryOrigin = lanEntry === undefined ? mobile?.origin : lan?.origin
            if (primaryOrigin === undefined) throw new Error('mobile pairing is unavailable')
            const created = await pairing().create(primaryOrigin, message.name,
              fallback === undefined ? undefined : fallback.origin)
            await send({ type: 'mobile-pairing', requestId: message.requestId, action: 'create', ...created })
          } else if (message.action === 'list') {
            await send({ type: 'mobile-pairing', requestId: message.requestId, action: 'list',
              pairings: pairing().list() })
          } else {
            if (!('id' in message) || typeof message.id !== 'string') return
            await pairing().revoke(message.id)
            await send({ type: 'mobile-pairing', requestId: message.requestId, action: 'revoke' })
          }
        } catch (error) {
          await send({ type: 'mobile-pairing', requestId: message.requestId, action: message.action,
            error: error instanceof Error ? error.message : String(error) })
        }
      })().catch((error: unknown) => { console.error(error) })
      return
    }
    if (message.type !== 'update-tasks' || !('requestId' in message) || !Number.isSafeInteger(message.requestId)
      || !('action' in message) || !['inspect', 'lock', 'unlock'].includes(String(message.action))) return
    void (async () => {
      try {
        if (stopping !== undefined || control.updateTasks === undefined) throw new Error('desktop update: Host is unavailable')
        const active = await control.updateTasks(message.action as 'inspect' | 'lock' | 'unlock')
        await send({ type: 'update-tasks', requestId: message.requestId, active })
      } catch (error) {
        await send({ type: 'update-tasks', requestId: message.requestId, active: true,
          error: error instanceof Error ? error.message : String(error) })
      }
    })().catch((error: unknown) => { console.error(error) })
  })
  const onAuthenticationEnd = (): void => { void stop() }
  authentication.signal.addEventListener('abort', onAuthenticationEnd, { once: true })
  if (authentication.signal.aborted) onAuthenticationEnd()
  process.once('disconnect', () => { void stop() })
  const { ctx } = await application
  const canPublish = (): boolean => stopping === undefined && process.connected && !authentication.signal.aborted
  if (!canPublish()) return
  ctx.effect(() => () => {
    authentication.signal.removeEventListener('abort', onAuthenticationEnd)
    authentication.dispose()
  }, 'desktop-host: authentication channel')
  const port = ctx.webServer.port
  if (port === undefined) throw new Error('desktop Host listener has no bound TCP port')
  if (relay !== undefined && relayId !== undefined) closeRelay = startRemoteRelay(relay, relayId, port)
  if (lan !== undefined) {
    try {
      lanEntry = await startLanProxy({ address: lan.address, port: lan.port, targetPort: port, authority: lan.authority })
    } catch (error) {
      console.error('desktop Host: LAN entry unavailable, falling back to the relay', error)
    }
  }
  const primary = lanEntry === undefined ? mobile : lan
  const fallback = lanEntry !== undefined && mobile !== undefined && mobile.origin !== lan?.origin ? mobile : undefined
  installOperationDiagnostics(ctx, record => send({ type: 'plugin-operation', record }), 32, runId)
  control.updateTasks = installDesktopUpdateTaskControl(ctx)
  control.quitInspection = installDesktopQuitInspection(ctx)
  if (receiverPath !== undefined) ctx.provide('desktopFrameReceiver', { path: receiverPath })
  await ctx.plugin(sharedTexture)
  installPlatformSessionPublisher(ctx, (session) => {
    if (process.connected) process.send?.({ type: 'platform-session', session })
  })
  await ctx.plugin(DesktopAuthentication, { readSecret: () => secret }).await()
  if (!canPublish()) return
  const admission = ctx.connection.authentication.authenticate({
    headers: { cookie: `dsh-desktop-session=${secret}` },
  })
  if ('rejection' in admission) throw new Error('Desktop authentication provider did not accept its startup credential')
  const url = `${ctx.webServer.protocol}//127.0.0.1:${String(port)}/`
  const injections = ctx.webServer.collectIndexInjections(admission.peer)
  if (!canPublish()) return
  // Phones authenticate only through revocable pairing links, so the ready message carries mobile origins, never owner tokens.
  process.send?.({ type: 'ready', url, injections,
    ...(primary === undefined ? {} : { mobileOrigin: primary.origin }),
    ...(fallback === undefined ? {} : { mobileFallbackOrigin: fallback.origin }) }, (error) => { if (error !== null) console.error(error) })
}

if (import.meta.main) {
  main().catch((error: unknown) => {
    const message = error instanceof Error ? error.message : String(error)
    // The shell receives the complete inspected error here, not through stderr:
    // stderr bytes and this IPC message race, and the shell reports the first
    // failure it sees.
    const diagnostic = formatFatalDiagnostic(error)
    if (process.connected) process.send?.({ type: 'fatal', message, diagnostic }, (error) => { if (error !== null) console.error(error) })
    console.error(error)
    process.exitCode = 1
    if (process.connected) process.disconnect()
  })
}
