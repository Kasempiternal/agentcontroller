export type ButtonType = 'HOME' | 'LOCK' | 'SIDE_BUTTON' | 'APPLE_PAY' | 'SIRI' | 'VOLUME_UP' | 'VOLUME_DOWN'

export interface DeviceActionMap {
  tap: { x: number; y: number; duration?: number }
  'double-tap': { x: number; y: number }
  swipe: { fromX: number; fromY: number; toX: number; toY: number; duration?: number; delta?: number }
  button: { button: ButtonType; duration?: number }
  'input-text': { text: string }
  key: { key: number | string; duration?: number }
  'key-sequence': { keySequence: (number | string)[] }
  'describe-all': { nested?: boolean }
  'describe-point': { x: number; y: number; nested?: boolean }
}

export type DeviceAction = keyof DeviceActionMap

export interface DeviceClientBase {
  readonly kind: 'simulator' | 'device'
  tap(x: number, y: number, duration?: number): Promise<void>
  swipe(fromX: number, fromY: number, toX: number, toY: number, duration?: number, delta?: number): Promise<void>
  pressButton(button: ButtonType, duration?: number): Promise<void>
  inputText(text: string): Promise<void>
  pressKey(key: number | string, duration?: number): Promise<void>
  pressKeySequence(keySequence: (number | string)[]): Promise<void>
  describeAll(nested?: boolean): Promise<unknown>
  describePoint(x: number, y: number, nested?: boolean): Promise<unknown>
  screenshot(): Promise<Buffer>
  openUrl(url: string): Promise<void>
  terminateApp(bundleId: string): Promise<void>
  getClipboard(): Promise<string>
  setClipboard(content: string): Promise<void>
}

export interface SimulatorAppInfo {
  bundleId: string
  name: string
  type: 'System' | 'User'
}

export interface SimulatorClient extends DeviceClientBase {
  readonly kind: 'simulator'
  warmup(): Promise<void>
  listApps(): Promise<SimulatorAppInfo[]>
  launch(bundleId: string): Promise<void>
  installApp(appPath: string): Promise<void>
  uninstallApp(bundleId: string): Promise<void>
  sendPush(bundleId: string, payload: Record<string, unknown>): Promise<void>
  setLocation(latitude: number, longitude: number): Promise<void>
  clearLocation(): Promise<void>
  setPermission(action: 'grant' | 'revoke' | 'reset', service: string, bundleId?: string): Promise<void>
  setAppearance(appearance: 'light' | 'dark'): Promise<void>
  getAppearance(): Promise<string>
  setContentSize(size: string): Promise<void>
  getContentSize(): Promise<string>
  setStatusBar(overrides: string[]): Promise<void>
  clearStatusBar(): Promise<void>
  shutdown(): Promise<void>
}

export interface PhysicalDeviceClient extends DeviceClientBase {
  readonly kind: 'device'
  isReachable(): Promise<boolean>
  createSession(): Promise<void>
  destroySession(): Promise<void>
  getWindowSize(): Promise<{ width: number; height: number }>
  getSource(signal?: AbortSignal): Promise<string>
  parseAccessibilityXml(xml: string, nested?: boolean): UIElement[]
  activateApp(bundleId: string): Promise<void>
  getPasteboard(): Promise<string>
  setPasteboard(content: string): Promise<void>
  getAlert(): Promise<{ text: string | null; buttons: string[] }>
  acceptAlert(buttonLabel?: string): Promise<void>
  dismissAlert(buttonLabel?: string): Promise<void>
  dismissKeyboard(): Promise<void>
  lock(): Promise<void>
  unlock(): Promise<void>
  isLocked(): Promise<boolean>
  getDeviceInfo(): Promise<Record<string, unknown>>
  getBatteryInfo(): Promise<{ level: number; state: number }>
  getActiveAppInfo(): Promise<Record<string, unknown>>
  getOrientation(): Promise<string>
  setOrientation(orientation: 'PORTRAIT' | 'LANDSCAPE'): Promise<void>
  shutdown(): Promise<void>
}

export type DeviceClient = SimulatorClient | PhysicalDeviceClient

const SIMULATOR_UUID_RE = /^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$/

export function isPhysicalDeviceUdid(udid: string): boolean {
  if (udid === 'booted') return false
  return !SIMULATOR_UUID_RE.test(udid)
}

export interface UIElement {
  type?: string
  AXLabel?: string | null
  label?: string | null
  title?: string | null
  name?: string | null
  AXValue?: string | null
  value?: string | null
  AXUniqueId?: string | null
  enabled?: boolean
  visible?: boolean
  frame?: { x: number; y: number; width: number; height: number }
  [key: string]: unknown
}

export type ScanRegion =
  | 'full'
  | 'top-half'
  | 'bottom-half'
  | 'top-left'
  | 'top-right'
  | 'bottom-left'
  | 'bottom-right'

export interface ScanCommand {
  grid_step: number
  x_start: number
  y_start: number
  x_end: number
  y_end: number
  timeout_ms?: number
}
