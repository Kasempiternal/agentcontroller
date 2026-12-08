import { execFile } from 'child_process'
import { promisify } from 'util'
import { existsSync, mkdirSync } from 'fs'
import { join } from 'path'
import { log } from '../logger.js'
import { childEnv } from '../child-env.js'
import { RUNTIME_HOME, runtimeRoots } from '../paths.js'
import { WDAClient } from './wda-client.js'

const execFileAsync = promisify(execFile)
const CMD_TIMEOUT_MS = 10_000

export class WDAManager {
  private static instance: WDAManager | null = null

  static getInstance(): WDAManager {
    if (!WDAManager.instance) {
      WDAManager.instance = new WDAManager()
    }
    return WDAManager.instance
  }

  getWdaProjectPathOrNull(): string | null {
    for (const root of runtimeRoots()) {
      const candidate = join(root, 'wda-build', 'WebDriverAgent')
      if (existsSync(join(candidate, 'WebDriverAgent.xcodeproj'))) return candidate
    }
    return null
  }

  getDerivedDataPathPublic(): string {
    for (const root of runtimeRoots()) {
      const dir = join(root, 'wda-build')
      if (existsSync(dir)) return dir
    }
    const dir = join(RUNTIME_HOME, 'wda-build')
    mkdirSync(dir, { recursive: true })
    return dir
  }

  async detectTeamIdPublic(): Promise<string> {
    for (const key of ['IDEProvisioningTeams', 'IDEProvisioningTeamByIdentifier']) {
      try {
        const { stdout } = await execFileAsync(
          'defaults',
          ['read', 'com.apple.dt.Xcode', key],
          { env: childEnv(), timeout: CMD_TIMEOUT_MS },
        )
        const match = stdout.match(/teamID\s*=\s*([A-Z0-9]{10})/)
        if (match) return match[1]
      } catch {
        // Key not available, try next
      }
    }
    throw new Error('No development team found. Sign in to Xcode with your Apple ID first (Xcode -> Settings -> Accounts).')
  }

  getClient(udid: string, tunnelIP: string, port: number = 8100): WDAClient {
    return WDAClient.getInstance(udid, port, tunnelIP)
  }

  async getTunnelAddress(udid: string): Promise<string> {
    try {
      const { stdout } = await execFileAsync(
        'xcrun',
        ['devicectl', 'list', 'devices', '--json-output', '/dev/stdout'],
        { env: childEnv(), timeout: CMD_TIMEOUT_MS },
      )
      const jsonStart = stdout.indexOf('{')
      if (jsonStart < 0) throw new Error('No JSON in devicectl output')
      const json = JSON.parse(stdout.substring(jsonStart))
      const devices = json?.result?.devices ?? []

      for (const d of devices) {
        const devUdid = d.hardwareProperties?.udid
        if (devUdid !== udid) continue
        const tunnelIP = d.connectionProperties?.tunnelIPAddress
        if (tunnelIP) {
          log('WDAManager', 'log', `Tunnel IP for ${udid}: ${tunnelIP}`)
          return tunnelIP
        }
      }
    } catch (e) {
      log('WDAManager', 'error', `Failed to get tunnel address: ${(e as Error).message}`)
    }
    throw new Error('No CoreDevice tunnel found. Ensure iPhone is connected via USB and trusted.')
  }

  async isWDARunning(udid: string, port: number = 8100): Promise<boolean> {
    try {
      const tunnelIP = await this.getTunnelAddress(udid)
      return await WDAClient.probeReachable(tunnelIP, port)
    } catch {
      return false
    }
  }
}

export const wdaManager = WDAManager.getInstance()
