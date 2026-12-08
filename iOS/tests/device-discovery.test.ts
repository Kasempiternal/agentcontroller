import { describe, it, afterEach } from 'node:test'
import assert from 'node:assert/strict'
import { reachableDevices, probeDiscoveredDevices } from '../src/wda/device-discovery.js'
import { WDAClient } from '../src/wda/wda-client.js'

const USB_UDID = '00008130-USBDEVICE0001'
const WIFI_UDID = '00008130-WIFIDEVICE002'

afterEach(() => {
  WDAClient.removeInstance(USB_UDID)
  WDAClient.removeInstance(WIFI_UDID)
})

describe('device-discovery', () => {
  it('filters reachable iOS/iPadOS devices, extracts tunnelIP, and sorts USB first', () => {
    const parsed = reachableDevices({
      result: {
        devices: [
          {
            hardwareProperties: { udid: 'WATCH-1', platform: 'watchOS', marketingName: 'Apple Watch' },
            connectionProperties: { transportType: 'wired' },
          },
          {
            hardwareProperties: { udid: 'OFFLINE-1', platform: 'iOS', marketingName: 'Old iPhone' },
            connectionProperties: { transportType: null },
          },
          {
            hardwareProperties: { udid: WIFI_UDID, platform: 'iOS', marketingName: 'iPhone 16' },
            deviceProperties: { name: 'WiFi Phone', developerModeStatus: 'enabled' },
            connectionProperties: { transportType: 'localNetwork', tunnelIPAddress: 'fd00::2' },
          },
          {
            hardwareProperties: { udid: USB_UDID, platform: 'iOS', marketingName: 'iPhone 17 Pro' },
            deviceProperties: { name: 'USB Phone', developerModeStatus: 'enabled' },
            connectionProperties: { transportType: 'wired', tunnelIPAddress: 'fd00::1' },
          },
        ],
      },
    })

    assert.equal(parsed.length, 2)
    assert.equal(parsed[0].udid, USB_UDID)
    assert.equal(parsed[0].connectionType, 'usb')
    assert.equal(parsed[0].tunnelIP, 'fd00::1')
    assert.equal(parsed[1].udid, WIFI_UDID)
    assert.equal(parsed[1].connectionType, 'wifi')
    assert.equal(parsed[1].tunnelIP, 'fd00::2')
  })

  it('probes discovered devices via tunnelIP without poisoning WDAClient singleton cache', async () => {
    const probedHosts: Array<string | undefined> = []
    const devices = reachableDevices({
      result: {
        devices: [
          {
            hardwareProperties: { udid: USB_UDID, platform: 'iOS', marketingName: 'iPhone 17 Pro' },
            deviceProperties: { name: 'USB Phone', developerModeStatus: 'enabled' },
            connectionProperties: { transportType: 'wired', tunnelIPAddress: 'fd00::42' },
          },
        ],
      },
    })

    const result = await probeDiscoveredDevices(devices, {
      probeHost: async (host) => {
        probedHosts.push(host)
        return host === 'fd00::42'
      },
    })

    assert.deepEqual(probedHosts, ['fd00::42'])
    assert.equal(result[0].wdaRunning, true)
    assert.equal(result[0].wdaInstalled, true)
    assert.equal(WDAClient.getExistingInstance(USB_UDID), null, 'discovery must never cache localhost WDAClient')
  })
})
