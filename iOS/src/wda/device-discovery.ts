import { execFile } from 'child_process'
import { promisify } from 'util'
import { log } from '../logger.js'
import { childEnv } from '../child-env.js'
import { WDAClient } from './wda-client.js'

const execFileAsync = promisify(execFile)
const DISCOVERY_TIMEOUT_MS = 10_000

export interface PhysicalDevice {
  udid: string
  name: string
  model: string
  connectionType: 'usb' | 'wifi' | 'both'
  paired: boolean
  developerModeEnabled: boolean
  wdaInstalled: boolean
  wdaRunning: boolean
  tunnelIP?: string
}

/**
 * Extract reachable iOS/iPadOS devices from `xcrun devicectl list devices --json-output`.
 * Filters out historically paired offline devices and sorts USB-wired devices first.
 */
export function reachableDevices(json: unknown): PhysicalDevice[] {
  const list = (json as { result?: { devices?: unknown[] } })?.result?.devices ?? []
  const devices: Map<string, PhysicalDevice> = new Map()
  for (const d of list as Record<string, any>[]) {
    const udid = d.hardwareProperties?.udid ?? d.identifier
    if (!udid) continue
    const platform = d.hardwareProperties?.platform
    if (platform !== 'iOS' && platform !== 'iPadOS') continue
    const transport = d.connectionProperties?.transportType
    if (transport !== 'wired' && transport !== 'localNetwork') continue
    const tunnelIP = typeof d.connectionProperties?.tunnelIPAddress === 'string'
      ? d.connectionProperties.tunnelIPAddress
      : undefined

    devices.set(udid, {
      udid,
      name: d.deviceProperties?.name ?? 'iPhone',
      model: d.hardwareProperties?.marketingName ?? d.hardwareProperties?.productType ?? 'iPhone',
      connectionType: transport === 'wired' ? 'usb' : 'wifi',
      paired: true,
      developerModeEnabled: d.deviceProperties?.developerModeStatus === 'enabled',
      wdaInstalled: false,
      wdaRunning: false,
      ...(tunnelIP ? { tunnelIP } : {}),
    })
  }
  return Array.from(devices.values())
    .sort((a, b) => Number(b.connectionType === 'usb') - Number(a.connectionType === 'usb'))
}

export interface ProbeReachabilityDeps {
  getExistingClient?: (udid: string) => { isReachable(): Promise<boolean> } | null
  probeHost?: (host?: string, port?: number) => Promise<boolean>
}

/**
 * Check WDA reachability for each discovered device without populating the
 * WDAClient singleton cache (preventing localhost:8100 cache poisoning when
 * a device uses an iOS 17+ CoreDevice IPv6 tunnel).
 */
export async function probeDiscoveredDevices(
  deviceList: PhysicalDevice[],
  deps: ProbeReachabilityDeps = {},
): Promise<PhysicalDevice[]> {
  const getExisting = deps.getExistingClient ?? ((udid: string) => WDAClient.getExistingInstance(udid))
  const probeHost = deps.probeHost ?? ((host?: string, port: number = 8100) => WDAClient.probeReachable(host, port))

  await Promise.all(
    deviceList.map(async (device) => {
      try {
        const existing = getExisting(device.udid)
        const running = existing
          ? await existing.isReachable()
          : await probeHost(device.tunnelIP, 8100)
        device.wdaRunning = running
        device.wdaInstalled = running
      } catch {
        device.wdaRunning = false
        device.wdaInstalled = false
      }
    }),
  )

  return deviceList
}

export async function listPhysicalDevices(): Promise<PhysicalDevice[]> {
  const devices: Map<string, PhysicalDevice> = new Map()
  let devicectlAnswered = false

  try {
    const { stdout } = await execFileAsync(
      'xcrun',
      ['devicectl', 'list', 'devices', '--json-output', '/dev/stdout'],
      { env: childEnv(), timeout: DISCOVERY_TIMEOUT_MS },
    )
    const jsonStart = stdout.indexOf('{')
    if (jsonStart < 0) throw new Error('No JSON in devicectl output')
    for (const device of reachableDevices(JSON.parse(stdout.substring(jsonStart)))) {
      devices.set(device.udid, device)
    }
    devicectlAnswered = true
  } catch {
    log('DeviceDiscovery', 'log', 'xcrun devicectl not available, falling back to system_profiler')
  }

  if (!devicectlAnswered) {
    try {
      const { stdout } = await execFileAsync(
        'system_profiler',
        ['SPUSBDataType', '-json'],
        { env: childEnv(), timeout: DISCOVERY_TIMEOUT_MS },
      )
      const json = JSON.parse(stdout)
      const usbItems = json?.SPUSBDataType ?? []

      const findIPhones = (items: Record<string, unknown>[]): void => {
        for (const item of items) {
          const name = item._name as string | undefined
          const serial = item.serial_num as string | undefined
          if (name && serial && (name.includes('iPhone') || name.includes('iPad'))) {
            devices.set(serial, {
              udid: serial,
              name,
              model: name,
              connectionType: 'usb',
              paired: true,
              developerModeEnabled: true,
              wdaInstalled: false,
              wdaRunning: false,
            })
          }
          if (item._items && Array.isArray(item._items)) {
            findIPhones(item._items as Record<string, unknown>[])
          }
        }
      }

      findIPhones(usbItems)
    } catch {
      log('DeviceDiscovery', 'log', 'system_profiler fallback also failed')
    }
  }

  return probeDiscoveredDevices(Array.from(devices.values()))
}

export async function getPhysicalDevice(udid: string): Promise<PhysicalDevice | null> {
  const devices = await listPhysicalDevices()
  return devices.find(d => d.udid === udid) ?? null
}
