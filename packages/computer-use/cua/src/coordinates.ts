/** Agent-owned mapping from observed screenshot pixels or integer ratios to native window coordinates. */
import type { JsonValue } from '@deepseek-ai/dsh-util-values'
import { z } from 'zod'
import type { CuaAppHandle, CuaOperation, CuaWindowInfo } from './types.ts'
import { NativeError } from './native-client.ts'

interface Frame {
  width: number
  height: number
  image?: { width: number; height: number }
}

type ResolvedFrame =
  | { kind: 'relative'; width: number; height: number }
  | { kind: 'pixel'; width: number; height: number; pixels: { width: number; height: number } }

/** Tracks only the current window geometry and last successfully prepared screenshot. */
export class CuaCoordinates {
  private readonly applications = new Map<CuaAppHandle, Map<string, Frame>>()

  /**
   * Invalidate screenshot mappings when a window closes or changes size.
   * @param appHandle - native application selection.
   * @param windows - freshly observed windows.
   * @param windowId - selected window for a scoped observation; omission means a complete application inventory.
   */
  observe(appHandle: CuaAppHandle, windows: readonly CuaWindowInfo[], windowId?: string): void {
    const previous = this.applications.get(appHandle)
    const current = new Map<string, Frame>(windowId === undefined ? [] : previous)
    if (windowId !== undefined && !windows.some(window => window.windowId === windowId)) current.delete(windowId)
    for (const window of windows) {
      const { width, height } = window.bounds
      const old = previous?.get(window.windowId)
      current.set(window.windowId, old?.width === width && old.height === height ? old : { width, height })
    }
    this.applications.set(appHandle, current)
  }

  /**
   * Bind the exact image delivered to the model to its native window size.
   * @param appHandle - native application selection.
   * @param windowId - selected native window.
   * @param bounds - capture-time window size in the provider’s native units.
   * @param image - encoded model-request image dimensions.
   */
  screenshot(
    appHandle: CuaAppHandle, windowId: string, bounds: { width: number; height: number }, image: { width: number; height: number },
  ): void {
    let frames = this.applications.get(appHandle)
    if (!frames) { frames = new Map(); this.applications.set(appHandle, frames) }
    frames.set(windowId, { width: bounds.width, height: bounds.height, image: { width: image.width, height: image.height } })
  }

  /**
   * Convert admitted coordinate arguments once, before native dispatch.
   * @param request - model request already checked by the operation schema.
   * @returns native parameters with Host-only coordinate options removed.
   */
  parameters(request: CuaOperation): Record<string, JsonValue> {
    const native = z.record(z.string(), z.json()).parse(request.params)
    if (request.method === 'batch') {
      const batchParams = request.params
      const steps = batchParams.steps.map((step) => {
        if ((step.op !== 'click' && step.op !== 'scroll') || step.x === undefined || step.y === undefined) return step
        const stepWindowId = step.windowId ?? batchParams.windowId
        if (stepWindowId === undefined) throw new NativeError('INVALID_ARGUMENT', `Batch ${step.op} with coordinates requires windowId`)
        const frame = this.requireFrame(batchParams.appHandle as CuaAppHandle, stepWindowId, step.relative === true)
        const { relative: _relative, ...rest } = step
        return { ...rest, x: this.convertAxis(frame, step.x, 'width'), y: this.convertAxis(frame, step.y, 'height') }
      })
      return { ...native, steps: z.array(z.json()).parse(steps) }
    }
    if (request.method === 'screenshot') {
      const shotParams = request.params
      if (shotParams.rect === undefined) {
        delete native.relative
        return native
      }
      const frame = this.requireFrame(shotParams.appHandle as CuaAppHandle, shotParams.windowId, shotParams.relative === true)
      delete native.relative
      const x = this.convertAxis(frame, shotParams.rect.x, 'width')
      const y = this.convertAxis(frame, shotParams.rect.y, 'height')
      const width = this.convertSpan(frame, shotParams.rect.width, 'width', shotParams.rect.x)
      const height = this.convertSpan(frame, shotParams.rect.height, 'height', shotParams.rect.y)
      native.rect = { x, y, width, height }
      return native
    }
    const params = request.params
    if (!('x' in params) && !('fromX' in params)) return native
    const relative = params.relative === true
    const sourceApp = params.appHandle as CuaAppHandle
    const frame = this.requireFrame(sourceApp, params.windowId, relative)
    delete native.relative
    if ('x' in params) {
      native.x = this.convertAxis(frame, params.x, 'width')
      native.y = this.convertAxis(frame, params.y, 'height')
    } else {
      native.fromX = this.convertAxis(frame, params.fromX, 'width')
      native.fromY = this.convertAxis(frame, params.fromY, 'height')
      const targetApp = (params.targetAppHandle ?? sourceApp) as CuaAppHandle
      const targetWindow = params.targetWindowId ?? params.windowId
      const targetFrame = targetWindow === params.windowId && targetApp === sourceApp
        ? frame
        : this.requireFrame(targetApp, targetWindow, relative)
      native.toX = this.convertAxis(targetFrame, params.toX, 'width')
      native.toY = this.convertAxis(targetFrame, params.toY, 'height')
      if (params.waypoints !== undefined) {
        native.waypoints = params.waypoints.map(waypoint => ({
          x: this.convertAxis(frame, waypoint.x, 'width'),
          y: this.convertAxis(frame, waypoint.y, 'height'),
        }))
      }
    }
    return native
  }

  private requireFrame(appHandle: CuaAppHandle, windowId: string, relative: boolean): ResolvedFrame {
    const frame = this.applications.get(appHandle)?.get(windowId)
    if (!frame || frame.width <= 0 || frame.height <= 0) throw new NativeError('STALE_SNAPSHOT', 'Read fresh window state before coordinate input')
    if (relative) return { kind: 'relative', width: frame.width, height: frame.height }
    if (!frame.image) throw new NativeError('SCREENSHOT_REQUIRED', 'Take a fresh screenshot before using absolute pixel coordinates')
    return { kind: 'pixel', width: frame.width, height: frame.height, pixels: frame.image }
  }

  private convertAxis(frame: ResolvedFrame, value: number, axis: 'width' | 'height'): number {
    if (frame.kind === 'relative') return Math.min(value / 1000 * frame[axis], Math.max(0, frame[axis] - 1))
    const pixels = frame.pixels[axis]
    if (value >= pixels) throw new NativeError('INVALID_ARGUMENT', 'Coordinate is outside the latest screenshot')
    return value * frame[axis] / pixels
  }

  private convertSpan(frame: ResolvedFrame, span: number, axis: 'width' | 'height', origin: number): number {
    if (frame.kind === 'relative') {
      if (origin + span > 1000) throw new NativeError('INVALID_ARGUMENT', 'Rectangle extends outside the target window')
      return span / 1000 * frame[axis]
    }
    const pixels = frame.pixels[axis]
    if (origin + span > pixels) throw new NativeError('INVALID_ARGUMENT', 'Rectangle extends outside the latest screenshot')
    return span * frame[axis] / pixels
  }
}
