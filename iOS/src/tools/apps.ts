import type { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js'
import { z } from 'zod'
import { getPhysicalDeviceClient, getSimulatorClient } from '../device-client.js'
import { isPhysicalDeviceUdid } from '../types.js'
import { log } from '../logger.js'
import { ToolContext, ok, err, errorMessage } from './context.js'

export function registerAppTools(server: McpServer, ctx: ToolContext): void {
  server.registerTool(
    'launch_app',
    {
      description: 'Launch an app on the iPhone by bundle ID.',
      inputSchema: {
        bundleId: z.string().describe('The bundle identifier of the app to launch (e.g. "com.apple.mobilesafari")'),
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
      },
      annotations: { readOnlyHint: false, destructiveHint: false },
    },
    async ({ bundleId, udid = 'booted' }) => {
      log('MCP', 'log', `launch_app bundleId=${bundleId} udid=${udid}`)
      try {
        if (isPhysicalDeviceUdid(udid)) {
          await (await getPhysicalDeviceClient(udid)).activateApp(bundleId)
        } else {
          const resolvedUdid = await ctx.resolveActionUdid(udid)
          await getSimulatorClient(resolvedUdid).launch(bundleId)
        }
        return ok(`Launched ${bundleId}`)
      } catch (error) {
        return err(`Error launching app: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'list_apps',
    {
      description: 'List installed apps on an iOS simulator. Not supported on physical devices via WebDriverAgent.',
      annotations: { readOnlyHint: true },
      inputSchema: {
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
      },
    },
    async ({ udid = 'booted' }) => {
      log('MCP', 'log', `list_apps udid=${udid}`)
      if (isPhysicalDeviceUdid(udid)) {
        return err('list_apps is not supported on physical devices via WebDriverAgent.')
      }
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        const apps = await getSimulatorClient(resolvedUdid).listApps()

        const userApps = apps.filter(a => a.type === 'User')
        const systemApps = apps.filter(a => a.type === 'System')

        let text = `User apps (${userApps.length}):\n`
        for (const app of userApps) {
          text += `  ${app.name} - ${app.bundleId}\n`
        }
        text += `\nSystem apps (${systemApps.length}):\n`
        for (const app of systemApps) {
          text += `  ${app.name} - ${app.bundleId}\n`
        }

        return ok(text.trim())
      } catch (error) {
        return err(`Error listing apps: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'open_url',
    {
      description: 'Open a URL on the iPhone: https:// links, deep links, and custom app schemes (e.g. "maps://", "myapp://path").',
      annotations: { readOnlyHint: false, destructiveHint: false, openWorldHint: true },
      inputSchema: {
        url: z.string().describe('The URL or deep link to open'),
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
      },
    },
    async ({ url, udid = 'booted' }) => {
      log('MCP', 'log', `open_url url=${url} udid=${udid}`)
      try {
        if (isPhysicalDeviceUdid(udid)) {
          await (await getPhysicalDeviceClient(udid)).openUrl(url)
        } else {
          const resolvedUdid = await ctx.resolveActionUdid(udid)
          await getSimulatorClient(resolvedUdid).openUrl(url)
        }
        return ok(`Opened ${url}`)
      } catch (error) {
        return err(`Error opening URL: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'terminate_app',
    {
      description: 'Terminate a running app on the iPhone by bundle ID.',
      annotations: { readOnlyHint: false, destructiveHint: true },
      inputSchema: {
        bundleId: z.string().describe('The bundle identifier of the app to terminate'),
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
      },
    },
    async ({ bundleId, udid = 'booted' }) => {
      log('MCP', 'log', `terminate_app bundleId=${bundleId} udid=${udid}`)
      try {
        if (isPhysicalDeviceUdid(udid)) {
          await (await getPhysicalDeviceClient(udid)).terminateApp(bundleId)
        } else {
          const resolvedUdid = await ctx.resolveActionUdid(udid)
          await getSimulatorClient(resolvedUdid).terminateApp(bundleId)
        }
        return ok(`Terminated ${bundleId}`)
      } catch (error) {
        return err(`Error terminating app: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'install_app',
    {
      description: 'Install an app on an iOS simulator from a local .app bundle path. Not supported on physical devices.',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        appPath: z.string().describe('Absolute path to the .app bundle to install'),
        udid: z.string().optional().describe('Simulator identifier (default: "booted")'),
      },
    },
    async ({ appPath, udid = 'booted' }) => {
      log('MCP', 'log', `install_app appPath=${appPath} udid=${udid}`)
      if (isPhysicalDeviceUdid(udid)) {
        return err('install_app is not supported on physical devices; it installs .app bundles on simulators via simctl. Use Xcode or devicectl for physical installs.')
      }
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        await getSimulatorClient(resolvedUdid).installApp(appPath)
        return ok(`Installed ${appPath}`)
      } catch (error) {
        return err(`Error installing app: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'uninstall_app',
    {
      description: 'Uninstall an app from an iOS simulator by bundle ID, removing its data. Not supported on physical devices.',
      annotations: { readOnlyHint: false, destructiveHint: true },
      inputSchema: {
        bundleId: z.string().describe('The bundle identifier of the app to uninstall'),
        udid: z.string().optional().describe('Simulator identifier (default: "booted")'),
      },
    },
    async ({ bundleId, udid = 'booted' }) => {
      log('MCP', 'log', `uninstall_app bundleId=${bundleId} udid=${udid}`)
      if (isPhysicalDeviceUdid(udid)) {
        return err('uninstall_app is not supported on physical devices; it removes simulator apps via simctl.')
      }
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        await getSimulatorClient(resolvedUdid).uninstallApp(bundleId)
        return ok(`Uninstalled ${bundleId}`)
      } catch (error) {
        return err(`Error uninstalling app: ${errorMessage(error)}`)
      }
    },
  )
}
