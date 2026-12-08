import { spawn, type ChildProcess, execFile } from 'child_process'
import { promisify } from 'util'
import { log } from '../logger.js'
import { resolveRuntimeFile } from '../paths.js'
import { childEnv } from '../child-env.js'
import type { ScanRegion, ScanCommand } from '../types.js'

const execFileAsync = promisify(execFile)

function resolveAxScanPath(): string | null {
  return resolveRuntimeFile('bin', 'ax-scan')
}

const DEFAULT_SCREEN_SIZE = { width: 393, height: 852 }
const SCREEN_SIZE_TTL_MS = 30_000

const KNOWN_DEVICE_SIZES: Record<string, { width: number; height: number }> = {
  'iPhone Air': { width: 420, height: 912 },
  'iPhone 17 Pro Max': { width: 440, height: 956 },
  'iPhone 17 Pro': { width: 402, height: 874 },
  'iPhone 17': { width: 402, height: 874 },
  'iPhone 16 Pro Max': { width: 440, height: 956 },
  'iPhone 16 Pro': { width: 402, height: 874 },
  'iPhone 16 Plus': { width: 430, height: 932 },
  'iPhone 16e': { width: 390, height: 844 },
  'iPhone 16': { width: 393, height: 852 },
  'iPhone 15 Pro Max': { width: 430, height: 932 },
  'iPhone 15 Pro': { width: 393, height: 852 },
  'iPhone 15 Plus': { width: 430, height: 932 },
  'iPhone 15': { width: 393, height: 852 },
  'iPhone 14 Pro Max': { width: 430, height: 932 },
  'iPhone 14 Pro': { width: 393, height: 852 },
  'iPhone 14': { width: 390, height: 844 },
  'iPhone SE (3rd generation)': { width: 375, height: 667 },
  'iPad Pro (12.9-inch)': { width: 1024, height: 1366 },
  'iPad Pro (11-inch)': { width: 834, height: 1194 },
  'iPad Air': { width: 820, height: 1180 },
}

async function resolveDeviceScreenSize(udid: string): Promise<{ width: number; height: number }> {
  try {
    const { getIDBClient } = await import('./idb-client.js')
    const raw = await getIDBClient(udid).describeAll(false)
    const elements = (Array.isArray(raw) ? raw : [raw]) as { frame?: { x: number; y: number; width: number; height: number } }[]
    let best: { width: number; height: number } | null = null
    for (const el of elements) {
      const f = el?.frame
      if (f && f.x === 0 && f.y === 0 && f.width >= 100 && f.height >= 100) {
        if (!best || f.width * f.height > best.width * best.height) {
          best = { width: Math.round(f.width), height: Math.round(f.height) }
        }
      }
    }
    if (best) {
      log('AXScan', 'log', `Measured screen size for ${udid}: ${best.width}x${best.height}`)
      return best
    }
  } catch (e) {
    log('AXScan', 'warn', `Could not measure screen size via AX tree for ${udid}: ${e}`)
  }

  try {
    const { stdout } = await execFileAsync('xcrun', ['simctl', 'list', 'devices', '-j'], { env: childEnv(), timeout: 10_000 })
    const data = JSON.parse(stdout)
    for (const runtime of Object.values(data.devices) as { udid: string; name: string }[][]) {
      for (const device of runtime) {
        if (device.udid !== udid) continue
        const name = device.name
        if (KNOWN_DEVICE_SIZES[name]) return KNOWN_DEVICE_SIZES[name]
        for (const key of Object.keys(KNOWN_DEVICE_SIZES)) {
          if (name.includes(key) || key.includes(name)) return KNOWN_DEVICE_SIZES[key]
        }
        log('AXScan', 'warn', `Unknown device model "${name}", using default screen size`)
        return DEFAULT_SCREEN_SIZE
      }
    }
  } catch (e) {
    log('AXScan', 'warn', `Failed to resolve device screen size for ${udid}: ${e}`)
  }
  return DEFAULT_SCREEN_SIZE
}

export function regionToCommand(
  region: ScanRegion,
  screenWidth: number,
  screenHeight: number,
  gridStep: number,
): ScanCommand {
  const midX = Math.round(screenWidth / 2)
  const midY = Math.round(screenHeight / 2)
  const pad = Math.round(gridStep / 2)

  switch (region) {
    case 'full':
      return { grid_step: gridStep, x_start: pad, y_start: pad, x_end: screenWidth, y_end: screenHeight }
    case 'top-half':
      return { grid_step: gridStep, x_start: pad, y_start: pad, x_end: screenWidth, y_end: midY }
    case 'bottom-half':
      return { grid_step: gridStep, x_start: pad, y_start: midY, x_end: screenWidth, y_end: screenHeight }
    case 'top-left':
      return { grid_step: gridStep, x_start: pad, y_start: pad, x_end: midX, y_end: midY }
    case 'top-right':
      return { grid_step: gridStep, x_start: midX, y_start: pad, x_end: screenWidth, y_end: midY }
    case 'bottom-left':
      return { grid_step: gridStep, x_start: pad, y_start: midY, x_end: midX, y_end: screenHeight }
    case 'bottom-right':
      return { grid_step: gridStep, x_start: midX, y_start: midY, x_end: screenWidth, y_end: screenHeight }
  }
}

interface QueuedScan {
  cmd: ScanCommand
  resolve: (result: string) => void
  reject: (err: Error) => void
  timer: NodeJS.Timeout | null
  signal?: AbortSignal
  onAbort?: () => void
  settled: boolean
}

export interface AXScanClientOptions {
  spawnCommand?: { command: string; args: string[] }
  screenSizeResolver?: (udid: string) => Promise<{ width: number; height: number }>
  startupTimeoutMs?: number
  scanTimeoutMs?: number
}

export class AXScanClient {
  private static instances: Map<string, AXScanClient> = new Map()

  private udid: string
  private options: AXScanClientOptions
  private proc: ChildProcess | null = null
  private ready = false
  private readyPromise: Promise<void> | null = null
  private startupTimer: NodeJS.Timeout | null = null
  private buffer = ''
  private active: QueuedScan | null = null
  private queue: QueuedScan[] = []

  private screenWidth = 0
  private screenHeight = 0
  private screenSizeFetchedAt = 0
  private axScanAvailable: boolean

  private constructor(udid: string, options: AXScanClientOptions = {}) {
    this.udid = udid
    this.options = options
    this.axScanAvailable = options.spawnCommand !== undefined || resolveAxScanPath() !== null
  }

  static getInstance(udid: string): AXScanClient {
    if (!AXScanClient.instances.has(udid)) {
      AXScanClient.instances.set(udid, new AXScanClient(udid))
    }
    return AXScanClient.instances.get(udid)!
  }

  static createForTest(udid: string, options: AXScanClientOptions): AXScanClient {
    return new AXScanClient(udid, options)
  }

  static async shutdownInstance(udid: string): Promise<void> {
    const existing = AXScanClient.instances.get(udid)
    if (existing) {
      await existing.shutdown()
    }
  }

  invalidateScreenSize(): void {
    this.screenSizeFetchedAt = 0
  }

  private async refreshScreenSize(): Promise<{ width: number; height: number }> {
    const now = Date.now()
    if (this.screenWidth > 0 && now - this.screenSizeFetchedAt < SCREEN_SIZE_TTL_MS) {
      return { width: this.screenWidth, height: this.screenHeight }
    }
    const resolver = this.options.screenSizeResolver ?? resolveDeviceScreenSize
    const size = await resolver(this.udid)
    this.screenWidth = size.width
    this.screenHeight = size.height
    this.screenSizeFetchedAt = Date.now()
    return size
  }

  private clearStartupTimer(): void {
    if (this.startupTimer) {
      clearTimeout(this.startupTimer)
      this.startupTimer = null
    }
  }

  private cleanupEntry(entry: QueuedScan): void {
    if (entry.timer) {
      clearTimeout(entry.timer)
      entry.timer = null
    }
    if (entry.signal && entry.onAbort) {
      entry.signal.removeEventListener('abort', entry.onAbort)
      entry.onAbort = undefined
    }
  }

  private failAllPending(error: Error): void {
    const current = this.active
    this.active = null
    const waiting = this.queue
    this.queue = []

    if (current && !current.settled) {
      current.settled = true
      this.cleanupEntry(current)
      current.reject(error)
    }
    for (const item of waiting) {
      if (!item.settled) {
        item.settled = true
        this.cleanupEntry(item)
        item.reject(error)
      }
    }
  }

  private resetDaemon(reason: Error, killProcess: boolean): void {
    this.clearStartupTimer()
    const proc = this.proc
    this.proc = null
    this.ready = false
    this.readyPromise = null
    this.buffer = ''
    if (killProcess && proc) {
      try { proc.stdin?.end() } catch { /* ignore */ }
      try { proc.kill('SIGKILL') } catch { /* ignore */ }
    }
    this.failAllPending(reason)
  }

  private async ensureStarted(): Promise<void> {
    await this.refreshScreenSize()

    if (!this.axScanAvailable) {
      this.ready = true
      return
    }

    if (this.ready && this.proc) return
    if (this.readyPromise) return this.readyPromise

    const launch = this.options.spawnCommand ?? {
      command: resolveAxScanPath()!,
      args: ['--udid', this.udid],
    }
    const startupTimeoutMs = this.options.startupTimeoutMs ?? 10_000

    this.readyPromise = new Promise<void>((resolve, reject) => {
      log('AXScan', 'log', `Starting ax-scan daemon for ${this.udid} (screen: ${this.screenWidth}x${this.screenHeight})`)

      let startupSettled = false
      const settleReady = () => {
        if (startupSettled) return
        startupSettled = true
        this.clearStartupTimer()
        this.ready = true
        log('AXScan', 'log', `[${this.udid}] Daemon ready`)
        resolve()
      }
      const settleStartupError = (err: Error) => {
        if (startupSettled) return
        startupSettled = true
        this.clearStartupTimer()
        this.readyPromise = null
        reject(err)
      }

      const proc = spawn(launch.command, launch.args, {
        stdio: ['pipe', 'pipe', 'pipe'],
      })
      this.proc = proc
      this.buffer = ''

      proc.stdin?.on('error', (err) => {
        log('AXScan', 'warn', `[${this.udid}] Daemon stdin error: ${err.message}`)
      })

      proc.stderr?.on('data', (data: Buffer) => {
        const text = data.toString().trim()
        if (text) log('AXScan', 'log', `[${this.udid}] ${text}`)
      })

      proc.on('error', (err) => {
        log('AXScan', 'error', `[${this.udid}] Process error: ${err}`)
        if (this.proc === proc) {
          this.axScanAvailable = false
          this.resetDaemon(err, false)
        }
        settleStartupError(err)
      })

      proc.on('exit', (code, signal) => {
        log('AXScan', 'log', `[${this.udid}] Daemon exited with code=${code} signal=${signal}`)
        const exitError = new Error(`ax-scan daemon exited unexpectedly (code=${code}, signal=${signal})`)
        if (this.proc === proc) {
          this.resetDaemon(exitError, false)
        }
        settleStartupError(exitError)
      })

      proc.stdout?.on('data', (data: Buffer) => {
        if (this.proc !== proc) return
        this.buffer += data.toString('utf8')

        if (!this.ready) {
          // Consume complete lines until exact READY line arrives, keeping any
          // subsequent bytes intact in this.buffer for response framing.
          let newlineIdx: number
          while (!this.ready && (newlineIdx = this.buffer.indexOf('\n')) !== -1) {
            const line = this.buffer.slice(0, newlineIdx).replace(/\r$/, '')
            this.buffer = this.buffer.slice(newlineIdx + 1)
            if (line === 'READY') {
              settleReady()
              break
            }
          }
        }

        if (this.ready) {
          this.drainResponses()
        }
      })

      this.startupTimer = setTimeout(() => {
        if (!startupSettled) {
          const timeoutErr = new Error('ax-scan daemon startup timed out')
          this.resetDaemon(timeoutErr, true)
          settleStartupError(timeoutErr)
        }
      }, startupTimeoutMs)
    })

    return this.readyPromise
  }

  private drainResponses(): void {
    while (this.active) {
      const sentinelIdx = this.buffer.indexOf('\n---\n')
      if (sentinelIdx === -1) return

      const rawResponse = this.buffer.slice(0, sentinelIdx)
      this.buffer = this.buffer.slice(sentinelIdx + 5)

      const entry = this.active
      this.active = null
      this.cleanupEntry(entry)

      if (!entry.settled) {
        entry.settled = true
        entry.resolve(rawResponse.trim())
      }

      this.pumpQueue()
    }
  }

  private pumpQueue(): void {
    if (this.active || this.queue.length === 0) return
    const next = this.queue.shift()!
    if (next.settled) {
      this.pumpQueue()
      return
    }
    if (!this.proc?.stdin || !this.ready) {
      next.settled = true
      this.cleanupEntry(next)
      next.reject(new Error('ax-scan daemon not running'))
      this.pumpQueue()
      return
    }

    this.active = next
    const scanTimeoutMs = this.options.scanTimeoutMs ?? 15_000
    next.timer = setTimeout(() => {
      if (!next.settled) {
        const timeoutErr = new Error('Scan timed out')
        // Kill the wedged daemon so a late response cannot desync the next scan.
        this.resetDaemon(timeoutErr, true)
      }
    }, scanTimeoutMs)

    try {
      this.proc.stdin.write(JSON.stringify(next.cmd) + '\n')
    } catch (err) {
      const writeErr = err instanceof Error ? err : new Error(String(err))
      this.resetDaemon(writeErr, true)
    }
  }

  private sendCommand(cmd: ScanCommand, signal?: AbortSignal): Promise<string> {
    if (signal?.aborted) {
      return Promise.reject(signal.reason instanceof Error ? signal.reason : new Error('Scan aborted'))
    }

    return new Promise((resolve, reject) => {
      const entry: QueuedScan = {
        cmd,
        resolve,
        reject,
        timer: null,
        signal,
        settled: false,
      }

      if (signal) {
        const onAbort = () => {
          if (entry.settled) return
          const abortErr = signal.reason instanceof Error ? signal.reason : new Error('Scan aborted')
          if (this.active === entry) {
            // Active scan is already on the wire; reset daemon to preserve framing.
            this.resetDaemon(abortErr, true)
          } else {
            entry.settled = true
            this.cleanupEntry(entry)
            this.queue = this.queue.filter(q => q !== entry)
            entry.reject(abortErr)
          }
        }
        entry.onAbort = onAbort
        signal.addEventListener('abort', onAbort, { once: true })
      }

      this.queue.push(entry)
      this.pumpQueue()
    })
  }

  async getScreenSize(): Promise<{ width: number; height: number }> {
    return await this.refreshScreenSize()
  }

  async scan(region: ScanRegion, gridStep = 25, signal?: AbortSignal): Promise<unknown[]> {
    await this.ensureStarted()

    if (!this.axScanAvailable) {
      return this.fallbackScan()
    }
    if (!this.proc) {
      throw new Error('ax-scan daemon exited unexpectedly')
    }

    const scanTimeoutMs = this.options.scanTimeoutMs ?? 15_000
    const cmd: ScanCommand = {
      ...regionToCommand(region, this.screenWidth, this.screenHeight, gridStep),
      timeout_ms: Math.max(1000, scanTimeoutMs - 2000),
    }
    const raw = await this.sendCommand(cmd, signal)
    try {
      const parsed = JSON.parse(raw)
      if (parsed && typeof parsed === 'object' && 'error' in parsed && parsed.error) {
        throw new Error(String(parsed.error))
      }
      return Array.isArray(parsed) ? parsed : [parsed]
    } catch (e) {
      throw new Error(`Failed to parse ax-scan response: ${(e as Error).message}`)
    }
  }

  private async fallbackScan(): Promise<unknown[]> {
    log('AXScan', 'log', `[${this.udid}] Using idb describe-all fallback`)
    const { getIDBClient } = await import('./idb-client.js')
    const client = getIDBClient(this.udid)
    const result = await client.describeAll(false)
    return Array.isArray(result) ? result : [result]
  }

  async shutdown(): Promise<void> {
    this.clearStartupTimer()
    const proc = this.proc
    this.proc = null
    this.ready = false
    this.readyPromise = null
    this.buffer = ''
    this.screenSizeFetchedAt = 0
    if (proc) {
      try { proc.stdin?.end() } catch { /* ignore */ }
      try { proc.kill('SIGTERM') } catch { /* ignore */ }
    }
    this.failAllPending(new Error('ax-scan daemon shut down'))
    AXScanClient.instances.delete(this.udid)
  }

  static async shutdownAll(): Promise<void> {
    const instances = Array.from(AXScanClient.instances.values())
    await Promise.all(instances.map(i => i.shutdown()))
  }
}
