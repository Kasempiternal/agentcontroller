import { log } from '../logger.js'
import type { ButtonType, PhysicalDeviceClient, UIElement } from '../types.js'

interface WDASessionResponse {
  value: { sessionId: string }
  sessionId: string
}

interface WDAScreenshotResponse {
  value: string
}

interface WDAStatusResponse {
  value: {
    ready: boolean
    message?: string
    state?: string
    os?: { name: string; version: string; sdkVersion?: string }
    ios?: { ip: string }
    build?: { time: string; productBundleIdentifier: string }
  }
}

function formatBaseUrl(host: string | undefined, port: number): string {
  if (!host) return `http://localhost:${port}`
  const hostPart = host.includes(':') && !host.startsWith('[') ? `[${host}]` : host
  return `http://${hostPart}:${port}`
}

export function decodeXmlEntities(raw: string): string {
  return raw.replace(/&(#x[0-9a-fA-F]+|#\d+|amp|lt|gt|quot|apos);/g, (_match, entity: string) => {
    switch (entity) {
      case 'amp': return '&'
      case 'lt': return '<'
      case 'gt': return '>'
      case 'quot': return '"'
      case 'apos': return "'"
      default: {
        const code = entity.startsWith('#x')
          ? parseInt(entity.slice(2), 16)
          : parseInt(entity.slice(1), 10)
        return Number.isFinite(code) ? String.fromCodePoint(code) : _match
      }
    }
  })
}

export class WDAClient implements PhysicalDeviceClient {
  readonly kind = 'device' as const
  private static instances: Map<string, WDAClient> = new Map()
  private baseUrl: string
  private sessionId: string | null = null
  private udid: string
  private port: number
  private sessionPromise: Promise<void> | null = null

  private constructor(udid: string, port: number = 8100, host?: string) {
    this.udid = udid
    this.port = port
    this.baseUrl = formatBaseUrl(host, port)
  }

  static getInstance(udid: string, port: number = 8100, host?: string): WDAClient {
    const key = `${udid}:${port}`
    const existing = WDAClient.instances.get(key)
    if (existing) {
      if (host) {
        existing.baseUrl = formatBaseUrl(host, port)
      }
      return existing
    }
    const instance = new WDAClient(udid, port, host)
    WDAClient.instances.set(key, instance)
    return instance
  }

  static getExistingInstance(udid: string, port: number = 8100): WDAClient | null {
    return WDAClient.instances.get(`${udid}:${port}`) ?? null
  }

  static removeInstance(udid: string, port: number = 8100): void {
    WDAClient.instances.delete(`${udid}:${port}`)
  }

  static async shutdownAll(): Promise<void> {
    const instances = Array.from(WDAClient.instances.values())
    await Promise.allSettled(instances.map(instance => instance.shutdown()))
  }

  /**
   * Ephemeral reachability probe that never creates or mutates cached WDAClient singletons.
   */
  static async probeReachable(host?: string, port: number = 8100, timeoutMs: number = 3_000): Promise<boolean> {
    try {
      const response = await fetch(`${formatBaseUrl(host, port)}/status`, {
        method: 'GET',
        headers: { 'Content-Type': 'application/json' },
        signal: AbortSignal.timeout(timeoutMs),
      })
      if (!response.ok) return false
      const status = (await response.json()) as WDAStatusResponse
      return status.value?.ready === true
    } catch {
      return false
    }
  }

  getBaseUrl(): string {
    return this.baseUrl
  }

  private async request<T>(
    method: string,
    path: string,
    body?: Record<string, unknown>,
    _retried?: boolean,
    timeoutMs: number = 30_000,
    signal?: AbortSignal,
  ): Promise<T> {
    const url = `${this.baseUrl}${path}`
    const timeoutSignal = AbortSignal.timeout(timeoutMs)
    const combinedSignal = signal ? AbortSignal.any([timeoutSignal, signal]) : timeoutSignal
    const options: RequestInit = {
      method,
      headers: { 'Content-Type': 'application/json' },
      signal: combinedSignal,
    }
    if (body) options.body = JSON.stringify(body)

    const response = await fetch(url, options)
    if (!response.ok) {
      const text = await response.text()
      if (response.status === 404 && (text.includes('invalid session id') || text.includes('Session does not exist'))) {
        log('WDAClient', 'warn', `Session ${this.sessionId} is stale, clearing and retrying`)
        this.sessionId = null
        if (!_retried && path.includes('/session/')) {
          await this.createSession(timeoutMs, signal)
          const newPath = path.replace(/\/session\/[^/]+/, `/session/${this.sessionId}`)
          return this.request<T>(method, newPath, body, true, timeoutMs, signal)
        }
      }
      let shortMessage = text
      try {
        const parsed = JSON.parse(text)
        if (parsed?.value?.message) {
          const msg = parsed.value.message as string
          const nsDesc = msg.match(/NSLocalizedDescription=([^,}]+)/)
          shortMessage = nsDesc ? nsDesc[1] : msg.split('UserInfo=')[0].trim()
        }
      } catch { /* not JSON, use raw text */ }
      log('WDAClient', 'error', `WDA ${method} ${path} -> ${response.status}: ${text}`)
      throw new Error(shortMessage)
    }
    return response.json() as Promise<T>
  }

  async isReachable(): Promise<boolean> {
    try {
      const status = await this.request<WDAStatusResponse>('GET', '/status', undefined, undefined, 3_000)
      return status.value?.ready === true
    } catch {
      return false
    }
  }

  async createSession(timeoutMs: number = 30_000, signal?: AbortSignal): Promise<void> {
    if (this.sessionId) return
    if (!this.sessionPromise) {
      this.sessionPromise = (async () => {
        log('WDAClient', 'log', `Creating WDA session for ${this.udid}...`)
        const response = await this.request<WDASessionResponse>(
          'POST',
          '/session',
          { capabilities: { alwaysMatch: {}, firstMatch: [{}] } },
          undefined,
          timeoutMs,
          signal,
        )
        this.sessionId = response.value?.sessionId ?? response.sessionId
        log('WDAClient', 'log', `WDA session created: ${this.sessionId}`)
      })().finally(() => { this.sessionPromise = null })
    }
    return this.sessionPromise
  }

  async destroySession(): Promise<void> {
    if (!this.sessionId) return
    try {
      await this.request<unknown>('DELETE', `/session/${this.sessionId}`, undefined, true, 5_000)
    } catch (e) {
      log('WDAClient', 'warn', `Failed to destroy WDA session: ${e}`)
    }
    this.sessionId = null
  }

  private async ensureSession(timeoutMs?: number, signal?: AbortSignal): Promise<string> {
    if (!this.sessionId) await this.createSession(timeoutMs, signal)
    return this.sessionId!
  }

  async tap(x: number, y: number, duration?: number): Promise<void> {
    const sessionId = await this.ensureSession()
    log('WDAClient', 'log', `Tap at (${x}, ${y}) duration=${duration}`)

    if (duration && duration > 0) {
      await this.request<unknown>('POST', `/session/${sessionId}/wda/touchAndHold`, { x, y, duration })
    } else {
      await this.request<unknown>('POST', `/session/${sessionId}/actions`, {
        actions: [{
          type: 'pointer',
          id: 'finger1',
          parameters: { pointerType: 'touch' },
          actions: [
            { type: 'pointerMove', duration: 0, x, y },
            { type: 'pointerDown', button: 0 },
            { type: 'pause', duration: 100 },
            { type: 'pointerUp', button: 0 },
          ],
        }],
      })
    }
  }

  async swipe(fromX: number, fromY: number, toX: number, toY: number, duration?: number): Promise<void> {
    const sessionId = await this.ensureSession()
    const moveDuration = Math.round((duration ?? 0.3) * 1000)
    log('WDAClient', 'log', `Swipe from (${fromX}, ${fromY}) to (${toX}, ${toY}) duration=${moveDuration}ms`)

    await this.request<unknown>('POST', `/session/${sessionId}/actions`, {
      actions: [{
        type: 'pointer',
        id: 'finger1',
        parameters: { pointerType: 'touch' },
        actions: [
          { type: 'pointerMove', duration: 0, x: fromX, y: fromY },
          { type: 'pointerDown', button: 0 },
          { type: 'pointerMove', duration: moveDuration, x: toX, y: toY, origin: 'viewport' },
          { type: 'pointerUp', button: 0 },
        ],
      }],
    })
  }

  async inputText(text: string): Promise<void> {
    const sessionId = await this.ensureSession()
    log('WDAClient', 'log', `Input text: "${text.slice(0, 50)}"`)
    await this.request<unknown>('POST', `/session/${sessionId}/wda/keys`, { value: [...text] })
  }

  async pressButton(button: ButtonType, duration?: number): Promise<void> {
    const sessionId = await this.ensureSession()
    log('WDAClient', 'log', `Press button: ${button} duration=${duration}`)

    const buttonMap: Record<string, string> = {
      HOME: 'home',
      LOCK: 'lock',
      SIDE_BUTTON: 'lock',
      VOLUME_UP: 'volumeUp',
      VOLUME_DOWN: 'volumeDown',
    }
    const wdaButton = buttonMap[button] ?? button.toLowerCase()
    await this.request<unknown>('POST', `/session/${sessionId}/wda/pressButton`, {
      name: wdaButton,
      ...(duration ? { duration } : {}),
    })
  }

  async pressKey(key: number | string, _duration?: number): Promise<void> {
    if (typeof key === 'string') {
      await this.inputText(key)
      return
    }
    throw new Error(`HID keycode ${key} is not supported on physical devices via WebDriverAgent; pass a character string instead.`)
  }

  async pressKeySequence(keySequence: (number | string)[]): Promise<void> {
    const text = keySequence.filter((k): k is string => typeof k === 'string').join('')
    if (!text && keySequence.length > 0) {
      throw new Error('HID keycodes are not supported on physical devices via WebDriverAgent; pass character strings instead.')
    }
    if (text) await this.inputText(text)
  }

  async screenshot(): Promise<Buffer> {
    const response = await this.request<WDAScreenshotResponse>('GET', '/screenshot')
    return Buffer.from(response.value, 'base64')
  }

  async getWindowSize(): Promise<{ width: number; height: number }> {
    const sessionId = await this.ensureSession()
    const response = await this.request<{ value: { width: number; height: number } }>('GET', `/session/${sessionId}/window/size`)
    return response.value
  }

  async getSource(signal?: AbortSignal): Promise<string> {
    const sessionId = await this.ensureSession(30_000, signal)
    const response = await this.request<{ value: string }>('GET', `/session/${sessionId}/source`, undefined, undefined, 30_000, signal)
    return response.value
  }

  async describeAll(nested?: boolean): Promise<UIElement[]> {
    const xml = await this.getSource()
    return this.parseAccessibilityXml(xml, nested)
  }

  async describePoint(x: number, y: number, nested?: boolean): Promise<UIElement | null> {
    const xml = await this.getSource()
    return this.findElementAtPoint(this.parseAccessibilityXml(xml, nested ?? true), x, y)
  }

  parseAccessibilityXml(xml: string, nested?: boolean): UIElement[] {
    const elements: UIElement[] = []
    // Attribute-aware match so quoted `>` inside labels/values never truncates a tag.
    const elementRegex = /<(XCUIElementType\w+)\s+((?:[^>"']|"[^"]*"|'[^']*')*?)(\s*\/>|>)/g
    let match: RegExpExecArray | null

    while ((match = elementRegex.exec(xml)) !== null) {
      const attrs = this.parseXmlAttributes(match[2])
      const elementType = this.normalizeElementType(match[1])

      const element: UIElement = {
        type: elementType,
        AXLabel: attrs.label ?? null,
        AXValue: attrs.value ?? null,
        title: attrs.name ?? null,
        frame: {
          x: Number(attrs.x ?? 0),
          y: Number(attrs.y ?? 0),
          width: Number(attrs.width ?? 0),
          height: Number(attrs.height ?? 0),
        },
        AXUniqueId: attrs.accessible === 'true' ? (attrs.name ?? null) : null,
        enabled: attrs.enabled === 'true',
        visible: attrs.visible === 'true',
      }

      if (!nested) {
        if (element.visible && (element.enabled || elementType === 'StaticText')) {
          elements.push(element)
        }
      } else {
        elements.push(element)
      }
    }

    return elements
  }

  private parseXmlAttributes(attrString: string): Record<string, string> {
    const attrs: Record<string, string> = {}
    const attrRegex = /(\w+)=(?:"([^"]*)"|'([^']*)')/g
    let match: RegExpExecArray | null
    while ((match = attrRegex.exec(attrString)) !== null) {
      attrs[match[1]] = decodeXmlEntities(match[2] ?? match[3] ?? '')
    }
    return attrs
  }

  private normalizeElementType(wdaType: string): string {
    return wdaType.replace('XCUIElementType', '')
  }

  findElementAtPoint(elements: UIElement[], x: number, y: number): UIElement | null {
    let best: UIElement | null = null
    let bestArea = Infinity

    for (const el of elements) {
      const frame = el.frame
      if (!frame || frame.width <= 0 || frame.height <= 0) continue
      if (x >= frame.x && x <= frame.x + frame.width && y >= frame.y && y <= frame.y + frame.height) {
        const area = frame.width * frame.height
        if (area < bestArea) {
          bestArea = area
          best = el
        }
      }
    }

    return best
  }

  async activateApp(bundleId: string): Promise<void> {
    const sessionId = await this.ensureSession()
    await this.request<unknown>('POST', `/session/${sessionId}/wda/apps/activate`, { bundleId })
  }

  async terminateApp(bundleId: string): Promise<void> {
    const sessionId = await this.ensureSession()
    await this.request<unknown>('POST', `/session/${sessionId}/wda/apps/terminate`, { bundleId })
  }

  async openUrl(url: string): Promise<void> {
    const sessionId = await this.ensureSession()
    await this.request<unknown>('POST', `/session/${sessionId}/url`, { url })
  }

  async getPasteboard(): Promise<string> {
    const sessionId = await this.ensureSession()
    const response = await this.request<{ value: string }>('POST', `/session/${sessionId}/wda/getPasteboard`, {
      contentType: 'plaintext',
    })
    return Buffer.from(response.value ?? '', 'base64').toString('utf-8')
  }

  async setPasteboard(content: string): Promise<void> {
    const sessionId = await this.ensureSession()
    await this.request<unknown>('POST', `/session/${sessionId}/wda/setPasteboard`, {
      content: Buffer.from(content, 'utf-8').toString('base64'),
      contentType: 'plaintext',
    })
  }

  async getClipboard(): Promise<string> {
    return this.getPasteboard()
  }

  async setClipboard(content: string): Promise<void> {
    return this.setPasteboard(content)
  }

  async getAlert(): Promise<{ text: string | null; buttons: string[] }> {
    const sessionId = await this.ensureSession()
    let text: string | null = null
    try {
      const response = await this.request<{ value: string }>('GET', `/session/${sessionId}/alert/text`)
      text = response.value
    } catch {
      return { text: null, buttons: [] }
    }
    let buttons: string[] = []
    try {
      const response = await this.request<{ value: string[] }>('GET', `/session/${sessionId}/wda/alert/buttons`)
      buttons = response.value ?? []
    } catch { /* alert may have vanished between the two reads */ }
    return { text, buttons }
  }

  async acceptAlert(buttonLabel?: string): Promise<void> {
    const sessionId = await this.ensureSession()
    await this.request<unknown>('POST', `/session/${sessionId}/alert/accept`, buttonLabel ? { name: buttonLabel } : {})
  }

  async dismissAlert(buttonLabel?: string): Promise<void> {
    const sessionId = await this.ensureSession()
    await this.request<unknown>('POST', `/session/${sessionId}/alert/dismiss`, buttonLabel ? { name: buttonLabel } : {})
  }

  async dismissKeyboard(): Promise<void> {
    const sessionId = await this.ensureSession()
    await this.request<unknown>('POST', `/session/${sessionId}/wda/keyboard/dismiss`, {
      keyNames: ['done', 'Done', 'return', 'Return', 'search', 'Search', 'go', 'Go', 'send', 'Send', 'next', 'Next', 'continue', 'Continue', 'join', 'Join', 'route', 'Route'],
    })
  }

  async lock(): Promise<void> {
    const sessionId = await this.ensureSession()
    await this.request<unknown>('POST', `/session/${sessionId}/wda/lock`, {})
  }

  async unlock(): Promise<void> {
    const sessionId = await this.ensureSession()
    await this.request<unknown>('POST', `/session/${sessionId}/wda/unlock`, {})
  }

  async isLocked(): Promise<boolean> {
    const sessionId = await this.ensureSession()
    const response = await this.request<{ value: boolean }>('GET', `/session/${sessionId}/wda/locked`)
    return response.value === true
  }

  async getDeviceInfo(): Promise<Record<string, unknown>> {
    const sessionId = await this.ensureSession()
    const response = await this.request<{ value: Record<string, unknown> }>('GET', `/session/${sessionId}/wda/device/info`)
    return response.value ?? {}
  }

  async getBatteryInfo(): Promise<{ level: number; state: number }> {
    const sessionId = await this.ensureSession()
    const response = await this.request<{ value: { level: number; state: number } }>('GET', `/session/${sessionId}/wda/batteryInfo`)
    return response.value
  }

  async getActiveAppInfo(): Promise<Record<string, unknown>> {
    const response = await this.request<{ value: Record<string, unknown> }>('GET', '/wda/activeAppInfo')
    return response.value ?? {}
  }

  async getOrientation(): Promise<string> {
    const sessionId = await this.ensureSession()
    const response = await this.request<{ value: string }>('GET', `/session/${sessionId}/orientation`)
    return response.value
  }

  async setOrientation(orientation: 'PORTRAIT' | 'LANDSCAPE'): Promise<void> {
    const sessionId = await this.ensureSession()
    await this.request<unknown>('POST', `/session/${sessionId}/orientation`, { orientation })
  }

  async shutdown(): Promise<void> {
    await this.destroySession()
    WDAClient.removeInstance(this.udid, this.port)
    log('WDAClient', 'log', `[${this.udid}] Shutdown complete`)
  }
}

export function getWDAClient(udid: string, port: number = 8100): WDAClient {
  return WDAClient.getInstance(udid, port)
}
