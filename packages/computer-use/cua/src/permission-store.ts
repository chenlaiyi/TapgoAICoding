/** Profile-scoped application consent over the existing domain storage service. */
import { createHash } from 'node:crypto'
import { realpath } from 'node:fs/promises'
import { join } from 'node:path'
import type { Context } from '@deepseek-ai/cordis'
import { defineDomain } from '@deepseek-ai/dsh-storage-domain'
import { withFileLock } from '@deepseek-ai/dsh-atomic-write'
import type {} from '@deepseek-ai/dsh-app-boot'
import { z } from 'zod'
import type { CuaApplicationGrant, CuaApplicationId } from './application-types.ts'
import { ApplicationAttributes } from './application-identity.ts'

const identity = z.object({
  id: z.string().regex(/^[a-f0-9]{64}$/).transform(value => value as CuaApplicationId),
  name: z.string(), executablePath: z.string().min(1).optional(),
  iconPath: z.string().min(1).optional(),
})
const sessionDecision = z.object({
  identity, decision: z.enum(['allow', 'deny', 'ask']), revision: z.number().int().nonnegative(),
})
const application = z.object({
  attributes: ApplicationAttributes.optional(),
  revoked: z.number().int().nonnegative(), always: identity.optional(), alwaysDeny: identity.optional(),
  sessions: z.record(z.string(), sessionDecision),
})
const state = z.object({
  migrated: z.boolean(),
  firstUseDismissed: z.boolean().optional(),
  applications: z.record(z.string().regex(/^[a-f0-9]{64}$/), application),
}).superRefine((value, context) => {
  for (const [id, app] of Object.entries(value.applications)) {
    if ((app.always !== undefined && app.always.id !== id)
      || (app.alwaysDeny !== undefined && app.alwaysDeny.id !== id)
      || Object.values(app.sessions).some(session => session.identity.id !== id)) {
      context.addIssue({ code: 'custom', message: 'Application identity does not match its stored key' })
    }
    if (app.always !== undefined && app.alwaysDeny !== undefined) {
      context.addIssue({ code: 'custom', message: 'Application cannot be both always allowed and always denied' })
    }
  }
})
/** One application's grants and revocation generations. */
export type ApplicationPermission = z.infer<typeof application>
/** Validated authoritative state; an empty migrated store never reimports legacy grants. */
export type PermissionState = z.infer<typeof state>
/** One locked storage operation, with writes resolving only after durability. */
export interface PermissionTransaction {
  state: PermissionState
  save: (next: PermissionState) => Promise<void>
}

/**
 * Open fresh domain state under a profile lock for every decision and native operation.
 * Without a profile, only process-local session decisions are writable. A profile requires domain storage.
 */
export class CuaPermissionStore {
  private readonly directory: string | undefined
  private memory: PermissionState
  private readonly pending = new Set<Promise<unknown>>()
  private tail: Promise<void> = Promise.resolve()
  private cachedSpec: { directory: string; spec: ReturnType<typeof createDomainSpec> } | undefined
  private readBatchInFlight = false
  private queuedReads: Array<{
    signal: AbortSignal
    settle: (outcome: { ok: true; state: PermissionState } | { ok: false; error: unknown }) => void
  }> = []
  /**
   * @param ctx Provider context with optional profile and domain storage services.
   * @param legacy Grants imported on the first access to this profile's store.
   * @param waitMs Existing operation budget, also bounding profile-lock contention.
   */
  constructor(private readonly ctx: Context, private readonly legacy: readonly CuaApplicationGrant[], private readonly waitMs: number) {
    this.directory = ctx.get('profileContext')?.dir
    this.memory = this.importLegacy()
  }
  /** Whether this composition can retain application and session grants across restarts. */
  get persistent(): boolean { return this.directory !== undefined && this.ctx.get('storageDomain') !== undefined }

  /**
   * Read fresh authoritative state, coalescing concurrent read-only callers that wait for the next locked load.
   * @param signal Cancellation while waiting; admitted readers run after fresh state is loaded.
   * @param reader Pure or async projection over the loaded permission state.
   * @returns The reader's result computed from a linearizable post-call snapshot.
   */
  readState<T>(signal: AbortSignal, reader: (state: PermissionState) => T | Promise<T>): Promise<T> {
    if (this.directory === undefined) {
      return this.withState(signal, ({ state: current }) => reader(current))
    }
    const pending = this.loadBatchedState(signal).then(current => reader(current))
    this.pending.add(pending)
    void pending.finally(() => { this.pending.delete(pending) }).catch(() => {})
    return pending
  }

  /**
   * Serialize a read, write, or authorized dispatch against all other users of this profile.
   * @param signal Cancellation while waiting; admitted operations own their cancellation.
   * @param operation Work using fresh state. Native dispatch uses its separate application lease.
   * @returns The operation's result after its domain handle has closed.
   */
  withState<T>(signal: AbortSignal, operation: (transaction: PermissionTransaction) => T | Promise<T>): Promise<T> {
    const pending = this.operate(signal, operation)
    this.pending.add(pending)
    void pending.finally(() => { this.pending.delete(pending) }).catch(() => {})
    return pending
  }
  /**
   * Coordinate native dispatch and persistent-denial revocation without blocking other applications.
   * @param id Validated native application identity.
   * @param signal Cancellation while waiting for admission.
   * @param operation Authorized dispatch or persistent-denial commit, after checking fresh state separately.
   * @returns Result after releasing the application lease.
   */
  withApplication<T>(id: CuaApplicationId, signal: AbortSignal, operation: () => Promise<T>): Promise<T> {
    const pending = (async () => {
      signal.throwIfAborted()
      if (this.directory === undefined) return operation()
      const directory = await realpath(this.directory)
      return withFileLock(join(directory, `cua-application-${id}`), operation, { signal, waitMs: this.waitMs })
    })()
    this.pending.add(pending)
    void pending.finally(() => { this.pending.delete(pending) }).catch(() => {})
    return pending
  }

  /** Join accepted operations before withdrawing this provider. */
  async drain(): Promise<void> { await Promise.allSettled(this.pending) }

  private async loadBatchedState(signal: AbortSignal): Promise<PermissionState> {
    signal.throwIfAborted()
    const outcome = await new Promise<{ ok: true; state: PermissionState } | { ok: false; error: unknown }>((resolve) => {
      const entry = { signal, settle: resolve }
      const onAbort = () => {
        const index = this.queuedReads.indexOf(entry)
        if (index !== -1) this.queuedReads.splice(index, 1)
        resolve({ ok: false, error: signal.reason })
      }
      signal.addEventListener('abort', onAbort, { once: true })
      entry.settle = (result) => {
        signal.removeEventListener('abort', onAbort)
        resolve(result)
      }
      this.queuedReads.push(entry)
      if (!this.readBatchInFlight) {
        this.readBatchInFlight = true
        queueMicrotask(() => { void this.flushReadBatches() })
      }
    })
    if (!outcome.ok) throw outcome.error
    return outcome.state
  }

  private async flushReadBatches(): Promise<void> {
    try {
      while (this.queuedReads.length > 0) {
        const batch = this.queuedReads.splice(0)
        const controller = new AbortController()
        const listeners: Array<{ signal: AbortSignal; listener: () => void }> = []
        for (const entry of batch) {
          const onBatchAbort = () => {
            if (batch.every(item => item.signal.aborted)) controller.abort(entry.signal.reason)
          }
          entry.signal.addEventListener('abort', onBatchAbort, { once: true })
          listeners.push({ signal: entry.signal, listener: onBatchAbort })
        }
        try {
          const loaded = await this.operate(controller.signal, ({ state: current }) => current)
          for (const entry of batch) {
            if (!entry.signal.aborted) entry.settle({ ok: true, state: loaded })
          }
        } catch (error) {
          for (const entry of batch) {
            if (!entry.signal.aborted) entry.settle({ ok: false, error })
          }
        } finally {
          for (const { signal: entrySignal, listener } of listeners) {
            entrySignal.removeEventListener('abort', listener)
          }
        }
      }
    } finally {
      this.readBatchInFlight = false
    }
  }

  private async operate<T>(signal: AbortSignal, operation: (transaction: PermissionTransaction) => T | Promise<T>): Promise<T> {
    if (this.directory === undefined) {
      const run = async (): Promise<T> => {
        signal.throwIfAborted()
        return operation({ state: this.memory, save: (next) => { this.memory = next; return Promise.resolve() } })
      }
      const pending = this.tail.then(run)
      this.tail = pending.then(() => {}, () => {})
      return pending
    }
    const storage = this.ctx.get('storageDomain')
    if (storage === undefined) throw new Error('Profile application permissions require storageDomain')
    const directory = await realpath(this.directory)
    const spec = this.domainSpec(directory)
    return withFileLock(join(directory, 'cua-permissions'), async () => {
      const domain = await storage.open(spec)
      try {
        if (!domain.global.get().migrated) await domain.global.set(this.importLegacy())
        return await operation({ state: domain.global.get(), save: next => domain.global.set(next) })
      } finally { await domain.close() }
    }, { signal, waitMs: this.waitMs })
  }

  private domainSpec(directory: string): ReturnType<typeof createDomainSpec> {
    if (this.cachedSpec?.directory === directory) return this.cachedSpec.spec
    const spec = createDomainSpec(directory)
    this.cachedSpec = { directory, spec }
    return spec
  }

  private importLegacy(): PermissionState {
    return { migrated: true, applications: Object.fromEntries(this.legacy.map(grant => [grant.id, {
      revoked: 0, always: grant, sessions: {},
    }])) }
  }
}

function createDomainSpec(directory: string) {
  const name = `cua_permissions_${createHash('sha256').update(directory).digest('hex')}`
  return defineDomain({ name, version: 1, tables: {}, global: {
    schema: state, initial: { migrated: false, applications: {} },
  } })
}
