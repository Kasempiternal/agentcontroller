import { getIDBClient } from './idb/idb-client.js'
import { WDAClient } from './wda/wda-client.js'
import { wdaManager } from './wda/wda-manager.js'
import {
  isPhysicalDeviceUdid,
  type DeviceClient,
  type PhysicalDeviceClient,
  type SimulatorClient,
} from './types.js'

export async function getPhysicalDeviceClient(udid: string): Promise<PhysicalDeviceClient> {
  const existing = WDAClient.getExistingInstance(udid)
  if (existing) return existing

  const tunnelIP = await wdaManager.getTunnelAddress(udid)
  return WDAClient.getInstance(udid, 8100, tunnelIP)
}

export function getSimulatorClient(udid: string = 'booted'): SimulatorClient {
  return getIDBClient(udid)
}

export async function getDeviceClient(udid: string = 'booted'): Promise<DeviceClient> {
  if (isPhysicalDeviceUdid(udid)) {
    return getPhysicalDeviceClient(udid)
  }
  return getSimulatorClient(udid)
}
