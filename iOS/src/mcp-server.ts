import { existsSync, readFileSync } from 'node:fs'
import { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js'
import { withDeadline, DeadlineError } from './deadline.js'
import { ToolContext, err } from './tools/context.js'
import { registerDeviceTools } from './tools/device.js'
import { registerScreenTools } from './tools/screen.js'
import { registerActionTools } from './tools/actions.js'
import { registerAppTools } from './tools/apps.js'
import { registerSettingsTools } from './tools/settings.js'

function loadPackageMeta(): { name: string; version: string } {
  for (const rel of ['../package.json', '../../package.json']) {
    const candidate = new URL(rel, import.meta.url)
    if (existsSync(candidate)) {
      return JSON.parse(readFileSync(candidate, 'utf-8')) as { name: string; version: string }
    }
  }
  return { name: 'agentcontroller-ios', version: '4.0.0' }
}

const packageJson = loadPackageMeta()

const SERVER_INSTRUCTIONS = [
  'AUTONOMY: this server drives iOS simulators and the physical iPhones/iPads connected to this Mac. Use it yourself instead of asking the user to tap, read the screen, pick a device or report what the phone shows.',
  'Start with get_execution_context (or list_devices). A physical device needs setup_device once (WebDriverAgent, 1-3 min); then pass its udid to every call. Simulators run headless: boot_simulator, never open Simulator.app, never take the user\'s focus.',
  'Loop: scan_ui (or describe_screen) -> tap_element / device_actions in one batch -> get_screenshot to verify. Use wait_for_element instead of sleeping. If a call reports a deadline, check get_screenshot and unlock_screen/setup_device, then retry once.',
  'Ask the user only for what needs a human: unlocking a phone with a passcode, a Face ID/Touch ID prompt, a system permission sheet a test must not accept, listening to audio, or physically plugging a device in.',
].join('\n\n')

export function deadlineFor(tool: string, args: Record<string, unknown> | undefined): number {
  switch (tool) {
    case 'setup_device':
    case 'install_app':
      return 600_000
    case 'boot_simulator':
    case 'start_recording':
    case 'stop_recording':
      return 300_000
    case 'wait_for_element': {
      const requestedSec = typeof args?.timeout === 'number' ? args.timeout * 1000 : undefined
      const requestedMs = requestedSec ?? (typeof args?.timeoutMs === 'number' ? args.timeoutMs : 10_000)
      return Math.max(0, requestedMs) + 30_000
    }
    default:
      return 120_000
  }
}

function guardEveryToolWithADeadline(server: McpServer): void {
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  const register = server.registerTool.bind(server) as (...a: any[]) => any
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  ;(server as any).registerTool = (name: string, config: unknown, handler: (...a: any[]) => any) =>
    register(name, config, async (args: Record<string, unknown> | undefined, extra: Record<string, unknown> | undefined) => {
      try {
        return await withDeadline((deadlineSignal) => {
          const existingSignal = extra?.signal instanceof AbortSignal ? extra.signal : undefined
          const combinedSignal = existingSignal
            ? AbortSignal.any([existingSignal, deadlineSignal])
            : deadlineSignal
          return Promise.resolve(handler(args, { ...(extra ?? {}), signal: combinedSignal }))
        }, deadlineFor(name, args), name)
      } catch (error) {
        if (error instanceof DeadlineError) {
          return err(error.message)
        }
        throw error
      }
    })
}

export interface CreatedMcpServer {
  server: McpServer
  context: ToolContext
}

export function createMcpServerWithContext(viewerPort: number): CreatedMcpServer {
  const server = new McpServer(
    { name: packageJson.name, version: packageJson.version },
    { instructions: SERVER_INSTRUCTIONS },
  )
  guardEveryToolWithADeadline(server)

  const context = new ToolContext(viewerPort)
  registerScreenTools(server, context)
  registerActionTools(server, context)
  registerDeviceTools(server, context)
  registerAppTools(server, context)
  registerSettingsTools(server, context)

  return { server, context }
}

export function createMcpServer(viewerPort: number): McpServer {
  return createMcpServerWithContext(viewerPort).server
}
