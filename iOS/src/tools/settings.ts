import type { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js'
import { z } from 'zod'
import { getPhysicalDeviceClient, getSimulatorClient } from '../device-client.js'
import { isPhysicalDeviceUdid } from '../types.js'
import { log } from '../logger.js'
import { ToolContext, ok, err, errorMessage } from './context.js'

export function registerSettingsTools(server: McpServer, ctx: ToolContext): void {
  server.registerTool(
    'get_clipboard',
    {
      description: 'Read the iPhone clipboard as plain text. On physical devices this requires WebDriverAgent to be foreground, per iOS pasteboard rules.',
      annotations: { readOnlyHint: true },
      inputSchema: {
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
      },
    },
    async ({ udid = 'booted' }) => {
      log('MCP', 'log', `get_clipboard udid=${udid}`)
      try {
        const text = isPhysicalDeviceUdid(udid)
          ? await (await getPhysicalDeviceClient(udid)).getClipboard()
          : await getSimulatorClient(await ctx.resolveActionUdid(udid)).getClipboard()
        return ok(text)
      } catch (error) {
        return err(`Error reading clipboard: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'set_clipboard',
    {
      description: 'Set the iPhone clipboard to the given text, replacing its current contents.',
      annotations: { readOnlyHint: false, destructiveHint: true },
      inputSchema: {
        text: z.string().describe('Text to place on the clipboard'),
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
      },
    },
    async ({ text, udid = 'booted' }) => {
      log('MCP', 'log', `set_clipboard chars=${text.length} udid=${udid}`)
      try {
        if (isPhysicalDeviceUdid(udid)) {
          await (await getPhysicalDeviceClient(udid)).setClipboard(text)
        } else {
          const resolvedUdid = await ctx.resolveActionUdid(udid)
          await getSimulatorClient(resolvedUdid).setClipboard(text)
        }
        return ok(`Clipboard set (${text.length} characters)`)
      } catch (error) {
        return err(`Error setting clipboard: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'get_orientation',
    {
      description: 'Get the current screen orientation of a physical iPhone (via WebDriverAgent). Not supported on simulators.',
      annotations: { readOnlyHint: true },
      inputSchema: {
        udid: z.string().describe('Physical device identifier'),
      },
    },
    async ({ udid }) => {
      log('MCP', 'log', `get_orientation udid=${udid}`)
      if (!isPhysicalDeviceUdid(udid)) {
        return err('get_orientation is not supported on simulators; orientation is only exposed through WebDriverAgent on physical devices.')
      }
      try {
        const orientation = await (await getPhysicalDeviceClient(udid)).getOrientation()
        return ok(orientation)
      } catch (error) {
        return err(`Error getting orientation: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'set_orientation',
    {
      description: 'Rotate a physical iPhone screen to portrait or landscape (via WebDriverAgent). Not supported on simulators.',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        orientation: z.enum(['PORTRAIT', 'LANDSCAPE']).describe('Target orientation'),
        udid: z.string().describe('Physical device identifier'),
      },
    },
    async ({ orientation, udid }) => {
      log('MCP', 'log', `set_orientation orientation=${orientation} udid=${udid}`)
      if (!isPhysicalDeviceUdid(udid)) {
        return err('set_orientation is not supported on simulators; orientation is only exposed through WebDriverAgent on physical devices.')
      }
      try {
        await (await getPhysicalDeviceClient(udid)).setOrientation(orientation)
        ctx.invalidateReferenceFrame(udid)
        return ok(`Orientation set to ${orientation}`)
      } catch (error) {
        return err(`Error setting orientation: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'send_push',
    {
      description: 'Send a simulated push notification to an app on an iOS simulator. The payload is a full APNS dictionary, e.g. {"aps":{"alert":{"title":"Hi","body":"There"},"badge":1,"sound":"default"}}. Not supported on physical devices.',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        bundleId: z.string().describe('Bundle ID of the app to receive the notification'),
        payload: z.record(z.string(), z.unknown()).describe('APNS payload object; must contain an "aps" key'),
        udid: z.string().optional().describe('Simulator identifier (default: "booted")'),
      },
    },
    async ({ bundleId, payload, udid = 'booted' }) => {
      log('MCP', 'log', `send_push bundleId=${bundleId} udid=${udid}`)
      if (isPhysicalDeviceUdid(udid)) {
        return err('send_push is not supported on physical devices; simctl can only inject notifications into simulators.')
      }
      if (!('aps' in payload)) {
        return err('The payload must contain an "aps" key, e.g. {"aps":{"alert":"Hello"}}.')
      }
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        await getSimulatorClient(resolvedUdid).sendPush(bundleId, payload)
        return ok(`Push notification delivered to ${bundleId}`)
      } catch (error) {
        return err(`Error sending push: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'set_location',
    {
      description: 'Set (or clear) the simulated GPS location of an iOS simulator. Not supported on physical devices.',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        latitude: z.number().optional().describe('Latitude in decimal degrees'),
        longitude: z.number().optional().describe('Longitude in decimal degrees'),
        clear: z.boolean().optional().describe('Clear the simulated location instead of setting one'),
        udid: z.string().optional().describe('Simulator identifier (default: "booted")'),
      },
    },
    async ({ latitude, longitude, clear, udid = 'booted' }) => {
      log('MCP', 'log', `set_location lat=${latitude} lon=${longitude} clear=${clear} udid=${udid}`)
      if (isPhysicalDeviceUdid(udid)) {
        return err('set_location is not supported on physical devices; simctl can only simulate location on simulators.')
      }
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        const simClient = getSimulatorClient(resolvedUdid)
        if (clear) {
          await simClient.clearLocation()
          return ok('Simulated location cleared')
        }
        if (latitude === undefined || longitude === undefined) {
          return err('Provide latitude and longitude, or clear: true.')
        }
        await simClient.setLocation(latitude, longitude)
        return ok(`Location set to (${latitude}, ${longitude})`)
      } catch (error) {
        return err(`Error setting location: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'set_permission',
    {
      description: `Grant, revoke, or reset a privacy permission for an app on an iOS simulator, bypassing the permission prompt. Not supported on physical devices.

Services: all, calendar, contacts, contacts-limited, location, location-always, media-library, microphone, motion, photos, photos-add, reminders, siri.`,
      annotations: { readOnlyHint: false, destructiveHint: true },
      inputSchema: {
        action: z.enum(['grant', 'revoke', 'reset']).describe('What to do with the permission'),
        service: z.enum(['all', 'calendar', 'contacts', 'contacts-limited', 'location', 'location-always', 'media-library', 'microphone', 'motion', 'photos', 'photos-add', 'reminders', 'siri'])
          .describe('The privacy service to modify'),
        bundleId: z.string().optional().describe('App bundle ID (omit to affect all apps, only valid with reset)'),
        udid: z.string().optional().describe('Simulator identifier (default: "booted")'),
      },
    },
    async ({ action, service, bundleId, udid = 'booted' }) => {
      log('MCP', 'log', `set_permission action=${action} service=${service} bundleId=${bundleId} udid=${udid}`)
      if (isPhysicalDeviceUdid(udid)) {
        return err('set_permission is not supported on physical devices; simctl privacy only works on simulators.')
      }
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        await getSimulatorClient(resolvedUdid).setPermission(action, service, bundleId)
        return ok(`Permission ${service}: ${action}${bundleId ? ` for ${bundleId}` : ''}`)
      } catch (error) {
        return err(`Error setting permission: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'set_appearance',
    {
      description: 'Switch an iOS simulator between light and dark appearance. Not supported on physical devices.',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        appearance: z.enum(['light', 'dark']).describe('Target appearance'),
        udid: z.string().optional().describe('Simulator identifier (default: "booted")'),
      },
    },
    async ({ appearance, udid = 'booted' }) => {
      log('MCP', 'log', `set_appearance appearance=${appearance} udid=${udid}`)
      if (isPhysicalDeviceUdid(udid)) {
        return err('set_appearance is not supported on physical devices; simctl ui only works on simulators.')
      }
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        await getSimulatorClient(resolvedUdid).setAppearance(appearance)
        return ok(`Appearance set to ${appearance}`)
      } catch (error) {
        return err(`Error setting appearance: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'set_status_bar',
    {
      description: 'Override the status bar of an iOS simulator (time, battery, network) for clean screenshots. Pass clear: true to remove all overrides. Not supported on physical devices.',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        time: z.string().optional().describe('Time string to display, e.g. "9:41"'),
        batteryLevel: z.number().optional().describe('Battery percentage 0-100'),
        batteryState: z.enum(['charging', 'charged', 'discharging']).optional().describe('Battery state'),
        operatorName: z.string().optional().describe('Carrier name to display'),
        dataNetwork: z.enum(['wifi', '3g', '4g', 'lte', 'lte-a', 'lte+', '5g', '5g+', '5g-uwb', '5g-uc']).optional().describe('Data network indicator'),
        wifiBars: z.number().optional().describe('Wi-Fi signal bars 0-3'),
        cellularBars: z.number().optional().describe('Cellular signal bars 0-4'),
        clear: z.boolean().optional().describe('Remove all status bar overrides'),
        udid: z.string().optional().describe('Simulator identifier (default: "booted")'),
      },
    },
    async ({ time, batteryLevel, batteryState, operatorName, dataNetwork, wifiBars, cellularBars, clear, udid = 'booted' }) => {
      log('MCP', 'log', `set_status_bar udid=${udid} clear=${clear}`)
      if (isPhysicalDeviceUdid(udid)) {
        return err('set_status_bar is not supported on physical devices; simctl status_bar only works on simulators.')
      }
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        const simClient = getSimulatorClient(resolvedUdid)
        if (clear) {
          await simClient.clearStatusBar()
          return ok('Status bar overrides cleared')
        }
        const overrides: string[] = []
        if (time !== undefined) overrides.push('--time', time)
        if (batteryLevel !== undefined) overrides.push('--batteryLevel', String(batteryLevel))
        if (batteryState !== undefined) overrides.push('--batteryState', batteryState)
        if (operatorName !== undefined) overrides.push('--operatorName', operatorName)
        if (dataNetwork !== undefined) overrides.push('--dataNetwork', dataNetwork)
        if (wifiBars !== undefined) overrides.push('--wifiMode', 'active', '--wifiBars', String(wifiBars))
        if (cellularBars !== undefined) overrides.push('--cellularMode', 'active', '--cellularBars', String(cellularBars))
        if (overrides.length === 0) {
          return err('Provide at least one override (time, batteryLevel, ...) or clear: true.')
        }
        await simClient.setStatusBar(overrides)
        return ok('Status bar overridden')
      } catch (error) {
        return err(`Error setting status bar: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'set_content_size',
    {
      description: 'Set the Dynamic Type content size of an iOS simulator for accessibility/text-scaling QA. An oversized setting also shrinks how much fits on screen, which affects what scan_ui can find. Not supported on physical devices.',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        size: z.enum([
          'extra-small', 'small', 'medium', 'large', 'extra-large', 'extra-extra-large', 'extra-extra-extra-large',
          'accessibility-medium', 'accessibility-large', 'accessibility-extra-large', 'accessibility-extra-extra-large', 'accessibility-extra-extra-extra-large',
        ]).describe('Dynamic Type size ("large" is the iOS default)'),
        udid: z.string().optional().describe('Simulator identifier (default: "booted")'),
      },
    },
    async ({ size, udid = 'booted' }) => {
      log('MCP', 'log', `set_content_size size=${size} udid=${udid}`)
      if (isPhysicalDeviceUdid(udid)) {
        return err('set_content_size is not supported on physical devices; simctl ui only works on simulators.')
      }
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        await getSimulatorClient(resolvedUdid).setContentSize(size)
        return ok(`Content size set to ${size}`)
      } catch (error) {
        return err(`Error setting content size: ${errorMessage(error)}`)
      }
    },
  )
}
