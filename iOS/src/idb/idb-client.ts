import { spawn, type ChildProcess, execFile } from 'child_process'
import { promisify } from 'util'
import { join } from 'path'
import { tmpdir } from 'os'
import { readFile, writeFile, unlink } from 'fs/promises'
import { log } from '../logger.js'
import { childEnv } from '../child-env.js'
import { resolveRuntimeFile } from '../paths.js'
import { CompanionClient, tapEvents, swipeEvents, buttonEvents, keyEvents, textEvents } from './companion-client.js'
import type { ButtonType, SimulatorAppInfo, SimulatorClient } from '../types.js'

const execFileAsync = promisify(execFile)

// Every simctl call gets a deadline: a wedged CoreSimulator must surface as a
// tool error, not an MCP call that hangs forever.
const SIMCTL_TIMEOUT_MS = 15_000

const IDB_PATH = resolveRuntimeFile('python', 'bin', 'idb') ?? 'idb'
const IDB_COMPANION_PATH = resolveRuntimeFile('idb-companion', 'bin', 'idb_companion')

export async function resolveBootedUdid(): Promise<string> {
  const { stdout } = await execFileAsync('xcrun', ['simctl', 'list', 'devices', 'booted', '-j'], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  const data = JSON.parse(stdout)
  for (const runtime of Object.values(data.devices) as { udid: string; state: string }[][]) {
    for (const device of runtime) {
      if (device.state === 'Booted') {
        return device.udid
      }
    }
  }
  throw new Error('No booted simulator found')
}

function parseSimctlAppList(raw: string): SimulatorAppInfo[] {
  const apps: SimulatorAppInfo[] = []
  const entryRegex = /"([^"]+)"\s*=\s*\{([^}]*(?:\{[^}]*\}[^}]*)*)\}/g
  let match
  while ((match = entryRegex.exec(raw)) !== null) {
    const bundleId = match[1]
    const block = match[2]
    const nameMatch = block.match(/CFBundleDisplayName\s*=\s*(?:"([^"]+)"|([^;]+));/)
    const typeMatch = block.match(/ApplicationType\s*=\s*(\w+);/)
    const name = (nameMatch?.[1] ?? nameMatch?.[2] ?? bundleId).trim()
    const type = typeMatch?.[1] === 'User' ? 'User' : 'System'
    apps.push({ bundleId, name, type })
  }
  return apps
}

interface ShellPending {
  resolve: (output: string) => void
  reject: (error: Error) => void
  timer: NodeJS.Timeout
  output: string[]
  settled: boolean
  command: string
}

export class IDBClient implements SimulatorClient {
  readonly kind = 'simulator' as const
  private static instances: Map<string, IDBClient> = new Map()
  private udid: string
  private shellProcess: ChildProcess | null = null
  private shellStarting: Promise<void> | null = null
  private shellPending: ShellPending[] = []
  private shellBuf = ''
  private isShuttingDown = false
  private restartingShell = false
  private companionKillAttempts = 0
  private static readonly MAX_COMPANION_KILL_ATTEMPTS = 5

  private constructor(udid: string) {
    this.udid = udid
  }

  private resolvedUdid: string | null = null

  private async getResolvedUdid(): Promise<string> {
    if (this.resolvedUdid) return this.resolvedUdid
    if (this.udid === 'booted') {
      this.resolvedUdid = await resolveBootedUdid()
      log('IDBClient', 'log', `Resolved "booted" -> ${this.resolvedUdid}`)
    } else {
      this.resolvedUdid = this.udid
    }
    return this.resolvedUdid
  }

  static getInstance(udid: string = 'booted'): IDBClient {
    if (!IDBClient.instances.has(udid)) {
      IDBClient.instances.set(udid, new IDBClient(udid))
    }
    return IDBClient.instances.get(udid)!
  }

  static async shutdownInstance(udid: string): Promise<void> {
    CompanionClient.shutdownInstance(udid)
    const targets: IDBClient[] = []
    for (const [key, client] of IDBClient.instances) {
      if (key === udid || client.resolvedUdid === udid || key === 'booted') {
        targets.push(client)
      }
    }
    await Promise.allSettled(targets.map(client => client.shutdown()))
  }

  static getAllInstances(): IDBClient[] {
    return Array.from(IDBClient.instances.values())
  }

  private async startShell(): Promise<void> {
    if (this.shellProcess || this.isShuttingDown) return
    if (this.shellStarting) return this.shellStarting
    this.shellStarting = this.doStartShell().finally(() => { this.shellStarting = null })
    return this.shellStarting
  }

  private async doStartShell(): Promise<void> {
    log('IDBClient', 'log', `Starting idb shell for ${this.udid}...`)
    const resolvedUdid = await this.getResolvedUdid()
    if (this.shellProcess || this.isShuttingDown) return

    const args: string[] = []
    if (IDB_COMPANION_PATH) {
      args.push('--companion-path', IDB_COMPANION_PATH)
    }
    args.push('shell', '--no-prompt', '--udid', resolvedUdid)

    log('IDBClient', 'log', `IDB command - ${IDB_PATH} ${args.join(' ')}`)

    const proc = spawn(IDB_PATH, args, { stdio: ['pipe', 'pipe', 'pipe'] })
    this.shellProcess = proc

    proc.stdin?.on('error', (error) => {
      log('IDBClient', 'warn', `[${this.udid}] Shell stdin error: ${error}`)
    })

    proc.stdout?.on('data', (data: Buffer) => this.onShellStdout(proc, data))

    proc.stderr?.on('data', (data: Buffer) => {
      const text = data.toString()
      log('IDBClient', 'log', `[${this.udid}] stderr: ${text.trim()}`)

      if (text.includes('Connection refused') && !this.isShuttingDown && !this.restartingShell) {
        this.companionKillAttempts++
        if (this.companionKillAttempts > IDBClient.MAX_COMPANION_KILL_ATTEMPTS) {
          log('IDBClient', 'error', `[${this.udid}] Companion connection refused after ${IDBClient.MAX_COMPANION_KILL_ATTEMPTS} attempts`)
          return
        }
        this.restartingShell = true
        log('IDBClient', 'warn', `[${this.udid}] Companion connection refused (attempt ${this.companionKillAttempts}/${IDBClient.MAX_COMPANION_KILL_ATTEMPTS}); restarting shell`)
        proc.kill('SIGTERM')
        if (this.shellProcess === proc) this.shellProcess = null
        void execFileAsync(IDB_PATH, ['kill'], { env: childEnv(), timeout: 10_000 })
          .catch(e => log('IDBClient', 'log', `[${this.udid}] idb kill error: ${e}`))
          .then(() => new Promise(resolve => setTimeout(resolve, 2000)))
          .then(() => {
            if (!this.isShuttingDown) return this.startShell()
          })
          .catch(e => log('IDBClient', 'warn', `[${this.udid}] Shell restart failed: ${e}`))
          .finally(() => { this.restartingShell = false })
      }
    })

    proc.on('error', (error) => {
      log('IDBClient', 'error', `[${this.udid}] Shell process error: ${error}`)
      if (this.shellProcess === proc) this.shellProcess = null
      this.failAllPending(`idb shell failed to start: ${error}`)
    })

    proc.on('exit', (code, signal) => {
      log('IDBClient', 'log', `[${this.udid}] Shell exited code=${code} signal=${signal}`)
      if (this.shellProcess === proc) this.shellProcess = null
      this.failAllPending(`idb shell exited (code=${code}, signal=${signal})`)
    })
  }

  private onShellStdout(proc: ChildProcess, data: Buffer): void {
    if (proc !== this.shellProcess) return
    this.shellBuf += data.toString()
    let idx: number
    while ((idx = this.shellBuf.indexOf('\n')) >= 0) {
      const line = this.shellBuf.slice(0, idx)
      this.shellBuf = this.shellBuf.slice(idx + 1)
      if (!line.trim()) continue
      const head = this.shellPending[0]
      if (!head) {
        log('IDBClient', 'warn', `[${this.udid}] Stray shell output dropped: ${line.slice(0, 120)}`)
        continue
      }
      if (line.startsWith('SUCCESS=')) {
        this.shellPending.shift()
        clearTimeout(head.timer)
        if (head.settled) continue
        head.settled = true
        if (line === 'SUCCESS=1') {
          this.companionKillAttempts = 0
          head.resolve(head.output.join('\n'))
        } else {
          head.reject(new Error(`idb reported failure for "${head.command}"${head.output.length ? `: ${head.output.join(' ').slice(0, 200)}` : ''}`))
        }
      } else {
        head.output.push(line)
      }
    }
  }

  private failAllPending(reason: string): void {
    const pending = this.shellPending
    this.shellPending = []
    this.shellBuf = ''
    for (const p of pending) {
      clearTimeout(p.timer)
      if (!p.settled) {
        p.settled = true
        p.reject(new Error(reason))
      }
    }
  }

  private restartShellAfterTimeout(): void {
    const proc = this.shellProcess
    this.shellProcess = null
    this.failAllPending('idb shell command timed out; shell restarted')
    proc?.kill('SIGKILL')
  }

  private async runInShell(args: string, timeoutMs = 30_000): Promise<string> {
    if (this.isShuttingDown) throw new Error('IDB client is shutting down')
    if (!this.shellProcess) await this.startShell()
    const proc = this.shellProcess
    if (!proc?.stdin) throw new Error('Shell process not available')
    log('IDBClient', 'log', `[${this.udid}] Executing: ${args}`)

    return new Promise<string>((resolve, reject) => {
      const entry: ShellPending = {
        resolve,
        reject,
        output: [],
        settled: false,
        command: args,
        timer: setTimeout(() => {
          if (!entry.settled) {
            entry.settled = true
            entry.reject(new Error(`idb shell command timed out after ${timeoutMs}ms: ${args}`))
            this.restartShellAfterTimeout()
          }
        }, timeoutMs),
      }
      this.shellPending.push(entry)
      try {
        proc.stdin!.write(args + '\n')
      } catch (error) {
        clearTimeout(entry.timer)
        this.shellPending = this.shellPending.filter(p => p !== entry)
        if (!entry.settled) {
          entry.settled = true
          reject(error instanceof Error ? error : new Error(String(error)))
        }
      }
    })
  }

  private async getCompanion(): Promise<CompanionClient> {
    return CompanionClient.getInstance(await this.getResolvedUdid())
  }

  private static hidTimeout(duration?: number): number {
    return Math.max(15_000, Math.round((duration ?? 0) * 1000) + 10_000)
  }

  async warmup(): Promise<void> {
    try {
      const companion = await this.getCompanion()
      await companion.ping()
      return
    } catch (error) {
      log('IDBClient', 'warn', `[${this.udid}] Companion warmup failed (${error instanceof Error ? error.message : error}); warming shell fallback`)
    }
    await this.startShell().catch(() => {})
    await this.runInShell('ui describe-point 1 1 --json', 20_000).catch(() => {})
  }

  private async runDirect(args: string[]): Promise<string> {
    const resolvedUdid = await this.getResolvedUdid()
    const fullArgs = [
      ...(IDB_COMPANION_PATH ? ['--companion-path', IDB_COMPANION_PATH] : []),
      ...args,
      '--udid', resolvedUdid,
    ]
    log('IDBClient', 'log', `[${this.udid}] Running direct: ${IDB_PATH} ${fullArgs.join(' ')}`)
    const { stdout, stderr } = await execFileAsync(IDB_PATH, fullArgs, { env: childEnv(), timeout: 30_000 })
    if (stderr) log('IDBClient', 'log', `[${this.udid}] stderr: ${stderr}`)
    return stdout.trim()
  }

  private async runDescribe(shellArgs: string, directArgs: string[]): Promise<string> {
    try {
      return await this.runInShell(shellArgs, 20_000)
    } catch (error) {
      log('IDBClient', 'warn', `[${this.udid}] Shell describe failed (${error instanceof Error ? error.message : error}); falling back to one-shot idb`)
      return await this.runDirect(directArgs)
    }
  }

  async shutdown(): Promise<void> {
    if (this.isShuttingDown) return
    log('IDBClient', 'log', `[${this.udid}] Shutting down...`)
    this.isShuttingDown = true
    this.failAllPending('IDB client is shutting down')

    if (this.shellProcess) {
      this.shellProcess.stdin?.end()
      this.shellProcess.kill('SIGTERM')
      await new Promise(resolve => setTimeout(resolve, 1000))
      if (this.shellProcess && !this.shellProcess.killed) {
        this.shellProcess.kill('SIGKILL')
      }
      this.shellProcess = null
    }

    IDBClient.instances.delete(this.udid)
    log('IDBClient', 'log', `[${this.udid}] Shutdown complete`)
  }

  private async runHid(events: () => ReturnType<typeof tapEvents>, shellArgs: string, duration?: number): Promise<void> {
    const built = events()
    try {
      const companion = await this.getCompanion()
      await companion.hid(built, IDBClient.hidTimeout(duration))
      return
    } catch (error) {
      log('IDBClient', 'warn', `[${this.udid}] Companion HID failed (${error instanceof Error ? error.message : error}); using shell fallback`)
    }
    await this.runInShell(shellArgs)
  }

  async tap(x: number, y: number, duration?: number): Promise<void> {
    let args = `ui tap ${x} ${y}`
    if (duration !== undefined) args += ` --duration ${duration}`
    await this.runHid(() => tapEvents(x, y, duration), args + ' --json', duration)
  }

  async swipe(fromX: number, fromY: number, toX: number, toY: number, duration?: number, delta?: number): Promise<void> {
    let args = `ui swipe ${fromX} ${fromY} ${toX} ${toY}`
    if (duration !== undefined) args += ` --duration ${duration}`
    if (delta !== undefined) args += ` --delta ${delta}`
    await this.runHid(() => swipeEvents(fromX, fromY, toX, toY, duration, delta), args + ' --json', duration)
  }

  async pressButton(button: ButtonType, duration?: number): Promise<void> {
    if (button === 'VOLUME_UP' || button === 'VOLUME_DOWN') {
      throw new Error(`${button} is only supported on physical devices via WebDriverAgent; simulators have no hardware volume buttons idb can press.`)
    }
    let args = `ui button ${button}`
    if (duration !== undefined) args += ` --duration ${duration}`
    await this.runHid(() => buttonEvents(button, duration), args + ' --json', duration)
  }

  async inputText(text: string): Promise<void> {
    await this.runHid(() => textEvents(text), `ui text ${JSON.stringify(text)} --json`)
  }

  async pressKey(key: number | string, duration?: number): Promise<void> {
    if (typeof key === 'string') {
      await this.inputText(key)
      return
    }
    let args = `ui key ${key}`
    if (duration !== undefined) args += ` --duration ${duration}`
    await this.runHid(() => keyEvents(key, duration), args + ' --json', duration)
  }

  async pressKeySequence(keySequence: (number | string)[]): Promise<void> {
    const built = keySequence.flatMap(key => typeof key === 'string' ? textEvents(key) : keyEvents(key))
    try {
      const companion = await this.getCompanion()
      await companion.hid(built, IDBClient.hidTimeout())
      return
    } catch (error) {
      log('IDBClient', 'warn', `[${this.udid}] Companion key-sequence failed (${error instanceof Error ? error.message : error}); using shell fallback`)
    }
    // In shell fallback, dispatch strings via `ui text` (properly quoted) and numeric codes via `ui key-sequence`.
    let numericRun: number[] = []
    const flushNumbers = async () => {
      if (numericRun.length === 0) return
      await this.runInShell(`ui key-sequence ${numericRun.join(' ')} --json`)
      numericRun = []
    }
    for (const item of keySequence) {
      if (typeof item === 'number') {
        numericRun.push(item)
      } else {
        await flushNumbers()
        await this.runInShell(`ui text ${JSON.stringify(item)} --json`)
      }
    }
    await flushNumbers()
  }

  async describeAll(nested?: boolean): Promise<unknown> {
    try {
      const companion = await this.getCompanion()
      return await companion.accessibilityInfo(nested ?? false)
    } catch (error) {
      log('IDBClient', 'warn', `[${this.udid}] Companion describe failed (${error instanceof Error ? error.message : error}); using shell fallback`)
    }

    const nestedFlag = nested ? ' --nested' : ''
    const directArgs = ['ui', 'describe-all', '--json', ...(nested ? ['--nested'] : [])]

    let output = ''
    try {
      output = await this.runDescribe(`ui describe-all --json${nestedFlag}`, directArgs)
      const jsonMatch = output.match(/[{[][\s\S]*[}\]]/)
      if (jsonMatch) return JSON.parse(jsonMatch[0])
      return JSON.parse(output)
    } catch (error) {
      if (!output) throw error instanceof Error ? error : new Error(String(error))
      throw new Error(`Failed to parse UI description. Raw output: ${output.substring(0, 300)}`)
    }
  }

  async describePoint(x: number, y: number, nested?: boolean): Promise<unknown> {
    const px = String(Math.round(x))
    const py = String(Math.round(y))
    try {
      const companion = await this.getCompanion()
      return await companion.accessibilityInfo(nested ?? false, { x: Number(px), y: Number(py) })
    } catch (error) {
      log('IDBClient', 'warn', `[${this.udid}] Companion describe-point failed (${error instanceof Error ? error.message : error}); using shell fallback`)
    }

    const nestedFlag = nested ? ' --nested' : ''
    const directArgs = ['ui', 'describe-point', px, py, '--json', ...(nested ? ['--nested'] : [])]

    let output = ''
    try {
      output = await this.runDescribe(`ui describe-point ${px} ${py} --json${nestedFlag}`, directArgs)
      const jsonMatch = output.match(/[{[][\s\S]*[}\]]/)
      if (jsonMatch) return JSON.parse(jsonMatch[0])
      return JSON.parse(output)
    } catch (error) {
      if (!output) throw error instanceof Error ? error : new Error(String(error))
      throw new Error(`Failed to parse UI description at point (${x}, ${y}). Raw output: ${output.substring(0, 300)}`)
    }
  }

  async screenshot(): Promise<Buffer> {
    const resolvedUdid = await this.getResolvedUdid()
    const filePath = join(tmpdir(), `agentcontroller-idb-screenshot-${Date.now()}-${Math.random().toString(36).slice(2, 8)}.png`)
    try {
      await execFileAsync('xcrun', ['simctl', 'io', resolvedUdid, 'screenshot', '--type=png', filePath], {
        env: childEnv(),
        timeout: SIMCTL_TIMEOUT_MS,
      })
      return await readFile(filePath)
    } finally {
      await unlink(filePath).catch(() => {})
    }
  }

  async listApps(): Promise<SimulatorAppInfo[]> {
    const resolvedUdid = await this.getResolvedUdid()
    const { stdout } = await execFileAsync('xcrun', ['simctl', 'listapps', resolvedUdid], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
    return parseSimctlAppList(stdout)
  }

  async launch(bundleId: string): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    await execFileAsync('xcrun', ['simctl', 'launch', resolvedUdid, bundleId], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  }

  async terminateApp(bundleId: string): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    try {
      await execFileAsync('xcrun', ['simctl', 'terminate', resolvedUdid, bundleId], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error)
      if (message.includes('found nothing to terminate')) {
        log('IDBClient', 'log', `[${this.udid}] terminate ${bundleId}: was not running`)
        return
      }
      throw error
    }
  }

  async openUrl(url: string): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    await execFileAsync('xcrun', ['simctl', 'openurl', resolvedUdid, url], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  }

  async installApp(appPath: string): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    await execFileAsync('xcrun', ['simctl', 'install', resolvedUdid, appPath], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  }

  async uninstallApp(bundleId: string): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    await execFileAsync('xcrun', ['simctl', 'uninstall', resolvedUdid, bundleId], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  }

  async getClipboard(): Promise<string> {
    const resolvedUdid = await this.getResolvedUdid()
    const { stdout } = await execFileAsync('xcrun', ['simctl', 'pbpaste', resolvedUdid], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
    return stdout
  }

  async setClipboard(content: string): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    await new Promise<void>((resolve, reject) => {
      const proc = spawn('xcrun', ['simctl', 'pbcopy', resolvedUdid], { env: childEnv(), stdio: ['pipe', 'ignore', 'pipe'] })
      let stderr = ''
      proc.stderr?.on('data', (d: Buffer) => { stderr += d.toString() })
      proc.on('error', reject)
      proc.on('close', (code) => {
        if (code === 0) resolve()
        else reject(new Error(`simctl pbcopy exited with code ${code}: ${stderr.trim()}`))
      })
      proc.stdin?.end(content)
    })
  }

  async sendPush(bundleId: string, payload: Record<string, unknown>): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    const payloadPath = join(tmpdir(), `agentcontroller-push-${Date.now()}-${Math.random().toString(36).slice(2, 8)}.json`)
    await writeFile(payloadPath, JSON.stringify(payload))
    try {
      await execFileAsync('xcrun', ['simctl', 'push', resolvedUdid, bundleId, payloadPath], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
    } finally {
      await unlink(payloadPath).catch(() => {})
    }
  }

  async setLocation(latitude: number, longitude: number): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    await execFileAsync('xcrun', ['simctl', 'location', resolvedUdid, 'set', `${latitude},${longitude}`], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  }

  async clearLocation(): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    await execFileAsync('xcrun', ['simctl', 'location', resolvedUdid, 'clear'], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  }

  async setPermission(action: 'grant' | 'revoke' | 'reset', service: string, bundleId?: string): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    const args = ['simctl', 'privacy', resolvedUdid, action, service]
    if (bundleId) args.push(bundleId)
    await execFileAsync('xcrun', args, { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  }

  async setAppearance(appearance: 'light' | 'dark'): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    await execFileAsync('xcrun', ['simctl', 'ui', resolvedUdid, 'appearance', appearance], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  }

  async getAppearance(): Promise<string> {
    const resolvedUdid = await this.getResolvedUdid()
    const { stdout } = await execFileAsync('xcrun', ['simctl', 'ui', resolvedUdid, 'appearance'], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
    return stdout.trim()
  }

  async setContentSize(size: string): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    await execFileAsync('xcrun', ['simctl', 'ui', resolvedUdid, 'content_size', size], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  }

  async getContentSize(): Promise<string> {
    const resolvedUdid = await this.getResolvedUdid()
    const { stdout } = await execFileAsync('xcrun', ['simctl', 'ui', resolvedUdid, 'content_size'], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
    return stdout.trim()
  }

  async setStatusBar(overrides: string[]): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    await execFileAsync('xcrun', ['simctl', 'status_bar', resolvedUdid, 'override', ...overrides], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  }

  async clearStatusBar(): Promise<void> {
    const resolvedUdid = await this.getResolvedUdid()
    await execFileAsync('xcrun', ['simctl', 'status_bar', resolvedUdid, 'clear'], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  }
}

export async function bootSimulator(udid: string, signal?: AbortSignal): Promise<void> {
  await execFileAsync('xcrun', ['simctl', 'boot', udid], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS, signal })
  await execFileAsync('xcrun', ['simctl', 'bootstatus', udid, '-b'], { env: childEnv(), timeout: 90_000, signal })
}

export async function shutdownSimulator(udid: string): Promise<void> {
  await execFileAsync('xcrun', ['simctl', 'shutdown', udid], { env: childEnv(), timeout: 30_000 })
}

export async function listAllSimulators(): Promise<{ udid: string; name: string; state: string; runtime: string }[]> {
  const { stdout } = await execFileAsync('xcrun', ['simctl', 'list', 'devices', 'available', '-j'], { env: childEnv(), timeout: SIMCTL_TIMEOUT_MS })
  const data = JSON.parse(stdout) as { devices: Record<string, { udid: string; name: string; state: string }[]> }
  const simulators: { udid: string; name: string; state: string; runtime: string }[] = []
  for (const [runtimeId, devices] of Object.entries(data.devices)) {
    const runtime = runtimeId.split('.').pop() ?? runtimeId
    for (const device of devices) {
      simulators.push({ udid: device.udid, name: device.name, state: device.state, runtime })
    }
  }
  return simulators
}

export function getIDBClient(udid: string = 'booted'): IDBClient {
  return IDBClient.getInstance(udid)
}

let isCleaningUp = false

export async function shutdownAllIDBClients(): Promise<void> {
  if (isCleaningUp) return
  isCleaningUp = true
  try {
    CompanionClient.shutdownAll()
    const instances = IDBClient.getAllInstances()
    if (instances.length > 0) {
      log('IDBClient', 'log', `Cleaning up ${instances.length} IDB client instance(s)...`)
      await Promise.allSettled(instances.map(instance => instance.shutdown()))
      log('IDBClient', 'log', 'All IDB client instances cleaned up')
    }
  } finally {
    isCleaningUp = false
  }
}
