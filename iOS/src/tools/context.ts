import type { ChildProcess } from 'node:child_process'
import { z } from 'zod'
import { resolveBootedUdid, IDBClient } from '../idb/idb-client.js'
import { AXScanClient } from '../idb/ax-scan-client.js'
import { getPhysicalDeviceClient } from '../device-client.js'
import { isPhysicalDeviceUdid, type ScanRegion, type UIElement } from '../types.js'
import { log } from '../logger.js'
import { emitTapGestureVisualization, emitSwipeGestureVisualization } from '../gesture-visualization.js'

export const DEFAULT_FRAME = { width: 393, height: 852 }
export const SCAN_DEADLINE_MS = 60_000
const BOOTED_UDID_CACHE_TTL_MS = 5_000

export type ToolResponse = {
  content: Array<
    | { type: 'text'; text: string }
    | { type: 'image'; data: string; mimeType: string }
  >
  isError?: boolean
}

export type ToolExtra = {
  signal?: AbortSignal
}

export function ok(text: string): ToolResponse {
  return { content: [{ type: 'text', text }] }
}

export function jsonOk(value: unknown): ToolResponse {
  return ok(JSON.stringify(value))
}

export function err(text: string): ToolResponse {
  return { content: [{ type: 'text', text }], isError: true }
}

export function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error)
}

export const scanRegionSchema = z.enum([
  'full',
  'top-half',
  'bottom-half',
  'top-left',
  'top-right',
  'bottom-left',
  'bottom-right',
])

// Width/height from a PNG's IHDR chunk: 8-byte signature, 4-byte chunk
// length, the ASCII type "IHDR", then two big-endian u32 dimensions.
export function pngDimensions(header: Buffer): { width: number; height: number } | null {
  if (header.length < 24 || header.readUInt32BE(12) !== 0x49484452) return null
  return { width: header.readUInt32BE(16), height: header.readUInt32BE(20) }
}

export function elementInRegion(
  el: UIElement,
  region: ScanRegion,
  screenWidth: number,
  screenHeight: number,
): boolean {
  if (region === 'full') return true
  const f = el.frame
  if (!f) return false
  const cx = f.x + f.width / 2
  const cy = f.y + f.height / 2
  const midX = screenWidth / 2
  const midY = screenHeight / 2
  switch (region) {
    case 'top-half': return cy < midY
    case 'bottom-half': return cy >= midY
    case 'top-left': return cx < midX && cy < midY
    case 'top-right': return cx >= midX && cy < midY
    case 'bottom-left': return cx < midX && cy >= midY
    case 'bottom-right': return cx >= midX && cy >= midY
  }
}

export interface ActiveRecording {
  proc: ChildProcess
  path: string
}

export class ToolContext {
  readonly viewerPort: number
  readonly activeRecordings = new Map<string, ActiveRecording>()
  private readonly referenceFrameCache = new Map<string, Promise<{ width: number; height: number }>>()
  private cachedBootedUdid: { value: string; expiresAtMs: number } | null = null

  constructor(viewerPort: number) {
    this.viewerPort = viewerPort
  }

  async resolveActionUdid(udid: string = 'booted'): Promise<string> {
    if (udid !== 'booted') return udid

    const now = Date.now()
    if (this.cachedBootedUdid && this.cachedBootedUdid.expiresAtMs > now) {
      return this.cachedBootedUdid.value
    }

    const resolvedUdid = await resolveBootedUdid()
    this.cachedBootedUdid = {
      value: resolvedUdid,
      expiresAtMs: now + BOOTED_UDID_CACHE_TTL_MS,
    }
    return resolvedUdid
  }

  invalidateReferenceFrame(udid: string): void {
    this.referenceFrameCache.delete(udid)
  }

  async resolveReferenceFrame(udid: string): Promise<{ width: number; height: number }> {
    const cached = this.referenceFrameCache.get(udid)
    if (cached) return cached

    const pending = (async () => {
      if (isPhysicalDeviceUdid(udid)) {
        const client = await getPhysicalDeviceClient(udid)
        return await client.getWindowSize()
      }

      const axClient = AXScanClient.getInstance(udid)
      return await axClient.getScreenSize()
    })().catch((error) => {
      this.referenceFrameCache.delete(udid)
      throw error
    })

    this.referenceFrameCache.set(udid, pending)
    return await pending
  }

  async invalidateSimulator(udid: string): Promise<void> {
    this.cachedBootedUdid = null
    this.referenceFrameCache.delete(udid)
    this.referenceFrameCache.delete('booted')

    const recording = this.activeRecordings.get(udid)
    if (recording) {
      this.activeRecordings.delete(udid)
      try { recording.proc.kill('SIGINT') } catch { /* ignore */ }
    }

    await Promise.allSettled([
      IDBClient.shutdownInstance(udid),
      AXScanClient.shutdownInstance(udid),
    ])
  }

  async stopAllRecordings(): Promise<void> {
    const entries = Array.from(this.activeRecordings.entries())
    this.activeRecordings.clear()
    await Promise.allSettled(
      entries.map(([, rec]) => new Promise<void>((resolve) => {
        if (rec.proc.exitCode !== null) {
          resolve()
          return
        }
        const timer = setTimeout(() => {
          try { rec.proc.kill('SIGKILL') } catch { /* ignore */ }
          resolve()
        }, 3_000)
        rec.proc.once('exit', () => {
          clearTimeout(timer)
          resolve()
        })
        try { rec.proc.kill('SIGINT') } catch {
          clearTimeout(timer)
          resolve()
        }
      })),
    )
  }

  async emitVisualizationForAction(params: {
    action: 'tap' | 'swipe'
    udid: string
    actionCommand: string
    actionIndex?: number
    tap?: { x: number; y: number; duration?: number }
    swipe?: { fromX: number; fromY: number; toX: number; toY: number; duration?: number }
  }): Promise<void> {
    try {
      const referenceFrame = await this.resolveReferenceFrame(params.udid)

      if (params.action === 'tap' && params.tap) {
        emitTapGestureVisualization({
          deviceId: params.udid,
          x: params.tap.x,
          y: params.tap.y,
          durationMs: params.tap.duration ? Math.round(params.tap.duration * 1000) : undefined,
          referenceWidth: referenceFrame.width,
          referenceHeight: referenceFrame.height,
          actionCommand: params.actionCommand,
          actionIndex: params.actionIndex,
        })
        return
      }

      if (params.action === 'swipe' && params.swipe) {
        emitSwipeGestureVisualization({
          deviceId: params.udid,
          x: params.swipe.fromX,
          y: params.swipe.fromY,
          x2: params.swipe.toX,
          y2: params.swipe.toY,
          durationMs: Math.round((params.swipe.duration ?? 0.3) * 1000),
          referenceWidth: referenceFrame.width,
          referenceHeight: referenceFrame.height,
          actionCommand: params.actionCommand,
          actionIndex: params.actionIndex,
        })
      }
    } catch (error) {
      log('GestureVisualization', 'warn', `Skipped live overlay event for ${params.action} on ${params.udid}: ${errorMessage(error)}`)
    }
  }
}
