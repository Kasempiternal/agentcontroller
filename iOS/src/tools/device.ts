import type { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js'
import { z } from 'zod'
import { bootSimulator, shutdownSimulator, listAllSimulators } from '../idb/idb-client.js'
import { AXScanClient } from '../idb/ax-scan-client.js'
import { getPhysicalDeviceClient, getSimulatorClient } from '../device-client.js'
import { isPhysicalDeviceUdid } from '../types.js'
import { listPhysicalDevices } from '../wda/device-discovery.js'
import { detectExecutionContext } from '../execution-context.js'
import { prewarmSimulator } from '../prewarm.js'
import { wdaManager } from '../wda/wda-manager.js'
import { log } from '../logger.js'
import { ToolContext, ok, jsonOk, err, errorMessage, type ToolExtra } from './context.js'

export function registerDeviceTools(server: McpServer, ctx: ToolContext): void {
  server.registerTool(
    'list_devices',
    {
      description: 'List all available iPhones and simulators. Simulators include shutdown ones, which can be started with boot_simulator.',
      inputSchema: {},
      annotations: { readOnlyHint: true },
    },
    async () => {
      log('MCP', 'log', 'list_devices')
      try {
        const [simulators, physicalDevices] = await Promise.all([
          listAllSimulators().catch(() => []),
          listPhysicalDevices(),
        ])
        return jsonOk({ simulators, physicalDevices })
      } catch (error) {
        return err(`Error listing devices: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'get_execution_context',
    {
      description: `Get the current execution context: which iPhone(s) or simulators are available.

Call this first to discover available devices. Returns:
- target: 'simulator' - one simulator booted, use the returned udid
- target: 'device' - one physical device connected, use the returned udid. viewer_url is an optional live view; mention it only if the user wants to watch.
- target: 'ambiguous' - several devices. Pick the one the task names (model, name, simulator vs phone) and carry on; with nothing to tell them apart, drive each one the task needs, or the first physical iPhone. Ask only when the choice would change the result.
- target: 'none' - nothing booted. Boot a simulator yourself (boot_simulator, headless; never open Simulator.app). Ask the user only when the task needs a physical iPhone and none is connected.

Pass the returned udid to all subsequent tool calls.`,
      inputSchema: {},
      annotations: { readOnlyHint: true },
    },
    async () => {
      log('MCP', 'log', 'get_execution_context')
      try {
        const execCtx = await detectExecutionContext(ctx.viewerPort)

        if (execCtx.target === 'simulator') {
          let screenSize: { width: number; height: number } | null = null
          try {
            screenSize = await AXScanClient.getInstance(execCtx.udid).getScreenSize()
          } catch { /* unavailable */ }

          return jsonOk({
            target: 'simulator',
            udid: execCtx.udid,
            name: execCtx.name,
            screen_size: screenSize,
          })
        }

        if (execCtx.target === 'device') {
          let screenSize: { width: number; height: number } | null = null
          try {
            const client = await getPhysicalDeviceClient(execCtx.udid)
            screenSize = await client.getWindowSize()
          } catch { /* unavailable */ }

          return jsonOk({
            target: 'device',
            udid: execCtx.udid,
            device_name: execCtx.name,
            model: execCtx.model,
            connection_type: execCtx.connectionType,
            viewer_url: execCtx.viewerUrl,
            screen_size: screenSize,
          })
        }

        if (execCtx.target === 'ambiguous') {
          return jsonOk({
            target: 'ambiguous',
            message: 'Multiple devices found. Pick the one the task names (model or name below) and continue; ask the user only if the choice would change the result.',
            simulators: execCtx.simulators,
            physical_devices: execCtx.physicalDevices,
          })
        }

        return jsonOk({ target: 'none', message: execCtx.message })
      } catch (error) {
        return err(`Error getting execution context: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'setup_device',
    {
      description: `Build, install, and launch WebDriverAgent on a physical iPhone. This is required before any other tool can interact with a physical device.

Call this when get_execution_context shows a physical device with wdaRunning: false. The process takes 1-3 minutes (building WDA, installing on device, establishing connection).

Prerequisites:
- iPhone connected via USB and trusted
- Developer Mode enabled on iPhone (Settings > Privacy & Security > Developer Mode)
- Apple ID signed into Xcode (Xcode > Settings > Accounts)

After setup completes, use the returned udid for all subsequent tool calls. viewer_url is an optional live view of the device; mention it only if the user wants to watch.`,
      inputSchema: {
        udid: z.string().describe('Physical device UDID from list_devices or get_execution_context'),
      },
      annotations: { readOnlyHint: false, destructiveHint: false, openWorldHint: true },
    },
    async ({ udid }) => {
      log('MCP', 'log', `setup_device udid=${udid}`)

      if (await wdaManager.isWDARunning(udid)) {
        try {
          const tunnelIP = await wdaManager.getTunnelAddress(udid)
          const client = wdaManager.getClient(udid, tunnelIP)
          await client.createSession()
          let screenSize: { width: number; height: number } | null = null
          try { screenSize = await client.getWindowSize() } catch { /* unavailable */ }
          const viewerUrl = `http://localhost:${ctx.viewerPort}?udid=${encodeURIComponent(udid)}`
          return ok(
            JSON.stringify({ status: 'connected', udid, viewer_url: viewerUrl, screen_size: screenSize })
            + `\n\nOptional live view of the device: ${viewerUrl} (mention it only if the user wants to watch).`,
          )
        } catch (error) {
          return err(`Error connecting to WDA: ${errorMessage(error)}`)
        }
      }

      try {
        const wdaPath = wdaManager.getWdaProjectPathOrNull()
        const teamId = await wdaManager.detectTeamIdPublic()
        const derivedData = wdaManager.getDerivedDataPathPublic()

        const cloneCmd = wdaPath
          ? null
          : `git clone --depth 1 https://github.com/appium/WebDriverAgent.git "${derivedData}/WebDriverAgent"`
        const projectPath = wdaPath ?? `${derivedData}/WebDriverAgent`

        const buildCmd = `xcodebuild build-for-testing -project "${projectPath}/WebDriverAgent.xcodeproj" -scheme WebDriverAgentRunner -destination 'generic/platform=iOS' -derivedDataPath "${derivedData}" -allowProvisioningUpdates DEVELOPMENT_TEAM=${teamId}`
        const launchCmd = `xcodebuild test-without-building -project "${projectPath}/WebDriverAgent.xcodeproj" -scheme WebDriverAgentRunner -destination 'id=${udid}' -derivedDataPath "${derivedData}"`

        const steps = [
          cloneCmd ? `1. Clone WebDriverAgent:\n\`\`\`\n${cloneCmd}\n\`\`\`` : null,
          `${cloneCmd ? '2' : '1'}. Build WDA (watch for a macOS keychain dialog and click "Always Allow"):\n\`\`\`\n${buildCmd}\n\`\`\``,
          `${cloneCmd ? '3' : '2'}. Install and launch WDA in the background and wait for "ServerURLHere" in output:\n\`\`\`\n${launchCmd}\n\`\`\``,
          `${cloneCmd ? '4' : '3'}. Once "ServerURLHere" appears, call setup_device again to connect immediately.`,
        ].filter(Boolean).join('\n\n')

        return ok(`WebDriverAgent is not running on this device. Run the following commands using your Bash tool, then call setup_device again:\n\n${steps}\n\nKeep the iPhone unlocked throughout.`)
      } catch (error) {
        return err(`Error preparing setup instructions: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'get_device_info',
    {
      description: 'Get device details. Physical iPhones report model, OS, battery level and charging state, thermal state, lock state, and the currently active app. Simulators report name, runtime, state, and light/dark appearance.',
      annotations: { readOnlyHint: true },
      inputSchema: {
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
      },
    },
    async ({ udid = 'booted' }) => {
      log('MCP', 'log', `get_device_info udid=${udid}`)
      try {
        if (isPhysicalDeviceUdid(udid)) {
          const client = await getPhysicalDeviceClient(udid)
          const [device, battery, locked, activeApp] = await Promise.all([
            client.getDeviceInfo().catch(() => null),
            client.getBatteryInfo().catch(() => null),
            client.isLocked().catch(() => null),
            client.getActiveAppInfo().catch(() => null),
          ])
          const batteryStates = ['unknown', 'unplugged', 'charging', 'full']
          return jsonOk({
            target: 'device',
            udid,
            device,
            battery: battery ? { level: battery.level, state: batteryStates[battery.state] ?? battery.state } : null,
            locked,
            active_app: activeApp,
          })
        }

        const resolvedUdid = await ctx.resolveActionUdid(udid)
        const simClient = getSimulatorClient(resolvedUdid)
        const [simulators, appearance, contentSize] = await Promise.all([
          listAllSimulators(),
          simClient.getAppearance().catch(() => null),
          simClient.getContentSize().catch(() => null),
        ])
        const sim = simulators.find(s => s.udid === resolvedUdid)
        if (!sim) return err(`Simulator ${resolvedUdid} not found.`)
        return jsonOk({ target: 'simulator', ...sim, appearance, content_size: contentSize })
      } catch (error) {
        return err(`Error getting device info: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'boot_simulator',
    {
      description: 'Boot a shutdown iOS simulator by UDID and wait until it finishes booting. Get UDIDs from list_devices. The simulator runs headless; all tools work against it without the Simulator app being open.',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        udid: z.string().describe('Simulator UDID to boot'),
      },
    },
    async ({ udid }, extra: ToolExtra) => {
      log('MCP', 'log', `boot_simulator udid=${udid}`)
      if (isPhysicalDeviceUdid(udid)) {
        return err('boot_simulator only boots simulators; physical devices boot themselves.')
      }
      try {
        await bootSimulator(udid, extra?.signal)
        prewarmSimulator(udid)
        return ok(`Simulator ${udid} booted`)
      } catch (error) {
        return err(`Error booting simulator: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'shutdown_simulator',
    {
      description: 'Shut down a running iOS simulator by UDID, closing all its apps.',
      annotations: { readOnlyHint: false, destructiveHint: true },
      inputSchema: {
        udid: z.string().describe('Simulator UDID to shut down'),
      },
    },
    async ({ udid }) => {
      log('MCP', 'log', `shutdown_simulator udid=${udid}`)
      if (isPhysicalDeviceUdid(udid)) {
        return err('shutdown_simulator only shuts down simulators.')
      }
      try {
        await shutdownSimulator(udid)
        await ctx.invalidateSimulator(udid)
        return ok(`Simulator ${udid} shut down`)
      } catch (error) {
        return err(`Error shutting down simulator: ${errorMessage(error)}`)
      }
    },
  )
}
