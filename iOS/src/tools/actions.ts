import type { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js'
import { z } from 'zod'
import { AXScanClient } from '../idb/ax-scan-client.js'
import { getDeviceClient, getPhysicalDeviceClient } from '../device-client.js'
import { isPhysicalDeviceUdid, type ButtonType, type DeviceClient, type ScanRegion, type UIElement } from '../types.js'
import { wdaScanGrid } from '../wda/wda-scan.js'
import { queryVisibleMatches, compactElements } from '../ui-filters.js'
import { sleep } from '../deadline.js'
import { log } from '../logger.js'
import {
  ToolContext,
  DEFAULT_FRAME,
  scanRegionSchema,
  elementInRegion,
  ok,
  jsonOk,
  err,
  errorMessage,
  type ToolExtra,
} from './context.js'

const actionKindSchema = z.enum(['tap', 'double-tap', 'swipe', 'button', 'input-text', 'key', 'key-sequence'])
type ActionKind = z.infer<typeof actionKindSchema>

const tapParamsSchema = z.object({
  x: z.number().describe('X coordinate to tap'),
  y: z.number().describe('Y coordinate to tap'),
  duration: z.number().optional().describe('Tap duration in seconds'),
})

const swipeAliases: Record<string, string> = {
  startX: 'fromX', startY: 'fromY', endX: 'toX', endY: 'toY',
  x1: 'fromX', y1: 'fromY', x2: 'toX', y2: 'toY',
}

export function normalizeSwipeParams(params: unknown): unknown {
  if (!params || typeof params !== 'object' || Array.isArray(params)) return params
  const out: Record<string, unknown> = { ...(params as Record<string, unknown>) }
  for (const [alias, name] of Object.entries(swipeAliases)) {
    if (out[name] === undefined && out[alias] !== undefined) out[name] = out[alias]
    delete out[alias]
  }
  return out
}

const swipeParamsSchema = z.object({
  fromX: z.number().describe('Starting X coordinate'),
  fromY: z.number().describe('Starting Y coordinate'),
  toX: z.number().describe('Ending X coordinate'),
  toY: z.number().describe('Ending Y coordinate'),
  duration: z.number().optional().describe('Swipe duration in seconds'),
  delta: z.number().optional().describe('Pixels between touch points'),
})

const buttonParamsSchema = z.object({
  button: z.enum(['HOME', 'LOCK', 'SIDE_BUTTON', 'APPLE_PAY', 'SIRI', 'VOLUME_UP', 'VOLUME_DOWN']).describe('Button to press (VOLUME_* are physical-device only)'),
  duration: z.number().optional().describe('Press duration in seconds'),
})

const inputTextParamsSchema = z.object({
  text: z.string().describe('Text to type'),
})

const keyParamsSchema = z.object({
  key: z.union([z.number(), z.string()]).describe('HID keycode (number) or character (string)'),
  duration: z.number().optional().describe('Key press duration in seconds'),
})

const keySequenceParamsSchema = z.object({
  keySequence: z.array(z.union([z.number(), z.string()])).describe('Sequence of HID keycodes or characters'),
})

const describeAfterSchema = z.object({
  point: z.object({ x: z.number(), y: z.number() }).optional().describe('Describe element at this point after action'),
  all: z.boolean().optional().describe('Describe all elements on screen after action'),
  delay: z.number().optional().describe('Delay in ms before capturing screen state (default: 500)'),
}).optional()

type DescribeAfter = z.infer<typeof describeAfterSchema>

const singleActionSchema = z.object({
  action: actionKindSchema.describe('Type of action to perform'),
  params: z.record(z.string(), z.unknown()).describe('Action-specific parameters'),
})

async function executeSingleAction(
  ctx: ToolContext,
  client: DeviceClient,
  resolvedUdid: string,
  action: ActionKind,
  params: Record<string, unknown>,
  actionCommand: 'device_action' | 'device_actions',
  actionIndex: number,
  signal?: AbortSignal,
): Promise<string> {
  switch (action) {
    case 'tap': {
      const p = tapParamsSchema.parse(params)
      await ctx.emitVisualizationForAction({ action: 'tap', udid: resolvedUdid, actionCommand, actionIndex, tap: p })
      await client.tap(p.x, p.y, p.duration)
      return `Tapped at (${p.x}, ${p.y})`
    }
    case 'double-tap': {
      const p = tapParamsSchema.parse(params)
      await ctx.emitVisualizationForAction({ action: 'tap', udid: resolvedUdid, actionCommand, actionIndex, tap: p })
      await client.tap(p.x, p.y)
      await sleep(80, signal)
      await client.tap(p.x, p.y)
      return `Double-tapped at (${p.x}, ${p.y})`
    }
    case 'swipe': {
      const p = swipeParamsSchema.parse(normalizeSwipeParams(params))
      await ctx.emitVisualizationForAction({ action: 'swipe', udid: resolvedUdid, actionCommand, actionIndex, swipe: p })
      await client.swipe(p.fromX, p.fromY, p.toX, p.toY, p.duration, p.delta)
      return `Swiped from (${p.fromX}, ${p.fromY}) to (${p.toX}, ${p.toY})`
    }
    case 'button': {
      const p = buttonParamsSchema.parse(params)
      await client.pressButton(p.button as ButtonType, p.duration)
      return `Pressed ${p.button} button`
    }
    case 'input-text': {
      const p = inputTextParamsSchema.parse(params)
      await client.inputText(p.text)
      return `Typed text: "${p.text}"`
    }
    case 'key': {
      const p = keyParamsSchema.parse(params)
      await client.pressKey(p.key, p.duration)
      return `Pressed key: ${p.key}`
    }
    case 'key-sequence': {
      const p = keySequenceParamsSchema.parse(params)
      await client.pressKeySequence(p.keySequence)
      return `Pressed key sequence: ${p.keySequence.join(', ')}`
    }
  }
}

async function runDescribeAfter(
  client: DeviceClient,
  describeAfter: DescribeAfter,
  signal?: AbortSignal,
): Promise<unknown> {
  if (!describeAfter) return null
  await sleep(describeAfter.delay ?? 500, signal)
  if (describeAfter.all) {
    const raw = await client.describeAll(false)
    return compactElements((Array.isArray(raw) ? raw : [raw]) as UIElement[])
  }
  if (describeAfter.point) {
    const raw = await client.describePoint(describeAfter.point.x, describeAfter.point.y, false)
    return raw ? compactElements([raw as UIElement])[0] : raw
  }
  return null
}

export function registerActionTools(server: McpServer, ctx: ToolContext): void {
  server.registerTool(
    'device_action',
    {
      description: `Execute a single device action on the iPhone.

Actions available:
- tap: Tap at coordinates { x, y, duration? }
- double-tap: Two quick taps at coordinates { x, y }
- swipe: Swipe gesture { fromX, fromY, toX, toY, duration?, delta? } (startX/endX and x1/x2 aliases also accepted)
- button: Press button { button: 'HOME'|'LOCK'|'SIDE_BUTTON'|'APPLE_PAY'|'SIRI'|'VOLUME_UP'|'VOLUME_DOWN', duration? } (VOLUME_* physical devices only)
- input-text: Type text { text }
- key: Press key { key: number (HID keycode) | string (character), duration? }
- key-sequence: Press key sequence { keySequence: (number|string)[] }

Use describe_after to see the screen state after the action.`,
      inputSchema: {
        action: actionKindSchema.describe('Type of action'),
        params: z.record(z.string(), z.unknown()).describe('Action parameters (depends on action type)'),
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
        describe_after: describeAfterSchema.describe('Optional: describe screen after action'),
      },
      annotations: { readOnlyHint: false, destructiveHint: false },
    },
    async ({ action, params, udid = 'booted', describe_after }, extra: ToolExtra) => {
      log('MCP', 'log', `device_action action=${action} udid=${udid}`)
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        const client = await getDeviceClient(resolvedUdid)
        const actionResult = await executeSingleAction(ctx, client, resolvedUdid, action, params, 'device_action', 0, extra?.signal)
        const descriptionResult = await runDescribeAfter(client, describe_after, extra?.signal)

        const result: { action_result: string; screen_description?: unknown } = { action_result: actionResult }
        if (descriptionResult) result.screen_description = descriptionResult
        return jsonOk(result)
      } catch (error) {
        return err(`Error executing ${action}: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'device_actions',
    {
      description: `Execute multiple device actions in sequence on the iPhone.

Each action in the array should have:
- action: 'tap' | 'double-tap' | 'swipe' | 'button' | 'input-text' | 'key' | 'key-sequence'
- params: Action-specific parameters (for swipe, startX/endX and x1/x2 aliases are accepted)

Use describe_after to see the screen state after all actions complete.`,
      inputSchema: {
        actions: z.array(singleActionSchema).describe('Array of actions to execute in sequence'),
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
        describe_after: describeAfterSchema.describe('Optional: describe screen after all actions'),
      },
      annotations: { readOnlyHint: false, destructiveHint: false },
    },
    async ({ actions, udid = 'booted', describe_after }, extra: ToolExtra) => {
      log('MCP', 'log', `device_actions count=${actions.length} udid=${udid}`)
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        const client = await getDeviceClient(resolvedUdid)
        const results: string[] = []

        for (const [index, { action, params }] of actions.entries()) {
          if (extra?.signal?.aborted) {
            throw extra.signal.reason instanceof Error ? extra.signal.reason : new Error('device_actions aborted')
          }
          results.push(await executeSingleAction(ctx, client, resolvedUdid, action, params, 'device_actions', index, extra?.signal))
        }

        const descriptionResult = await runDescribeAfter(client, describe_after, extra?.signal)
        const result: { action_results: string[]; screen_description?: unknown } = { action_results: results }
        if (descriptionResult) result.screen_description = descriptionResult
        return jsonOk(result)
      } catch (error) {
        return err(`Error executing actions: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'tap_element',
    {
      description: `Find an element by text and tap the center of it in one call (scan_ui + tap combined). Matches element labels, titles, and values (case-insensitive).

Supports optional role (e.g. "Button", "Cell") and 0-based index when multiple elements match. Prefer this over separate scan_ui and device_action calls when you know what you want to tap.`,
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        query: z.string().describe('Text identifying the element to tap (e.g. "Add to Cart", "Settings")'),
        role: z.string().optional().describe('Optional element type filter (e.g. "Button", "StaticText", "Cell")'),
        index: z.number().int().min(0).optional().describe('0-based index when multiple elements match (default: 0)'),
        region: scanRegionSchema.optional().describe('Screen region to search (default: "full")'),
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
      },
    },
    async ({ query, role, index = 0, region = 'full', udid = 'booted' }, extra: ToolExtra) => {
      log('MCP', 'log', `tap_element query=${query} role=${role ?? '*'} index=${index} region=${region} udid=${udid}`)
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        const frame = await ctx.resolveReferenceFrame(resolvedUdid).catch(() => DEFAULT_FRAME)
        let matches: UIElement[] = []

        if (isPhysicalDeviceUdid(resolvedUdid)) {
          const raw = await wdaScanGrid(await getPhysicalDeviceClient(resolvedUdid), region as ScanRegion, frame, extra?.signal)
          matches = queryVisibleMatches(raw, frame.width, frame.height, query, role)
        } else {
          try {
            const raw = await (await getDeviceClient(resolvedUdid)).describeAll(false)
            matches = queryVisibleMatches((Array.isArray(raw) ? raw : [raw]) as UIElement[], frame.width, frame.height, query, role)
              .filter(el => elementInRegion(el, region as ScanRegion, frame.width, frame.height))
          } catch { /* fast path unavailable; grid scan decides */ }
          if (matches.length === 0) {
            const raw = await AXScanClient.getInstance(resolvedUdid).scan(region as ScanRegion, 25, extra?.signal)
            matches = queryVisibleMatches(raw as UIElement[], frame.width, frame.height, query, role)
          }
        }

        if (matches.length === 0) {
          const roleNote = role ? ` with role "${role}"` : ''
          return err(`No visible element matching "${query}"${roleNote} found. Use scan_ui to see what is on screen, or scroll if the element may be off-screen.`)
        }
        if (index >= matches.length) {
          return err(`Match index ${index} out of bounds: only ${matches.length} visible element(s) matched "${query}".`)
        }

        const target = matches[index]
        const f = target.frame ?? { x: 0, y: 0, width: 0, height: 0 }
        const x = Math.round(f.x + f.width / 2)
        const y = Math.round(f.y + f.height / 2)

        await ctx.emitVisualizationForAction({
          action: 'tap',
          udid: resolvedUdid,
          actionCommand: 'tap_element',
          actionIndex: 0,
          tap: { x, y },
        })
        const client = await getDeviceClient(resolvedUdid)
        await client.tap(x, y)

        return jsonOk({
          tapped: { x, y },
          element: compactElements([target])[0],
          other_matches: matches.length - 1,
        })
      } catch (error) {
        return err(`Error tapping element: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'read_alert',
    {
      description: 'Read the currently displayed system or app alert on a physical iPhone: its text and available buttons. Returns text: null when no alert is showing. Not supported on simulators (use describe_screen there).',
      annotations: { readOnlyHint: true },
      inputSchema: {
        udid: z.string().describe('Physical device identifier'),
      },
    },
    async ({ udid }) => {
      log('MCP', 'log', `read_alert udid=${udid}`)
      if (!isPhysicalDeviceUdid(udid)) {
        return err('read_alert is only available on physical devices via WebDriverAgent; on simulators alerts appear in describe_screen output.')
      }
      try {
        const alert = await (await getPhysicalDeviceClient(udid)).getAlert()
        return jsonOk(alert)
      } catch (error) {
        return err(`Error reading alert: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'handle_alert',
    {
      description: 'Accept or dismiss the currently displayed alert on a physical iPhone, optionally by tapping a specific button label. Not supported on simulators (tap the alert button directly there).',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        action: z.enum(['accept', 'dismiss']).describe('accept taps the default/confirm button; dismiss taps cancel'),
        buttonLabel: z.string().optional().describe('Tap this specific button label instead of the default'),
        udid: z.string().describe('Physical device identifier'),
      },
    },
    async ({ action, buttonLabel, udid }) => {
      log('MCP', 'log', `handle_alert action=${action} udid=${udid}`)
      if (!isPhysicalDeviceUdid(udid)) {
        return err('handle_alert is only available on physical devices via WebDriverAgent; on simulators tap the alert button directly.')
      }
      try {
        const client = await getPhysicalDeviceClient(udid)
        if (action === 'accept') await client.acceptAlert(buttonLabel)
        else await client.dismissAlert(buttonLabel)
        return ok(`Alert ${action}ed${buttonLabel ? ` via "${buttonLabel}"` : ''}`)
      } catch (error) {
        return err(`Error handling alert: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'dismiss_keyboard',
    {
      description: 'Dismiss the on-screen keyboard on a physical iPhone. Not supported on simulators (press the keyboard return/done key instead).',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        udid: z.string().describe('Physical device identifier'),
      },
    },
    async ({ udid }) => {
      log('MCP', 'log', `dismiss_keyboard udid=${udid}`)
      if (!isPhysicalDeviceUdid(udid)) {
        return err('dismiss_keyboard is only available on physical devices via WebDriverAgent.')
      }
      try {
        await (await getPhysicalDeviceClient(udid)).dismissKeyboard()
        return ok('Keyboard dismissed')
      } catch (error) {
        return err(`Error dismissing keyboard: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'lock_screen',
    {
      description: 'Lock the screen of a physical iPhone (like pressing the side button). Not supported on simulators.',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        udid: z.string().describe('Physical device identifier'),
      },
    },
    async ({ udid }) => {
      log('MCP', 'log', `lock_screen udid=${udid}`)
      if (!isPhysicalDeviceUdid(udid)) {
        return err('lock_screen is only available on physical devices via WebDriverAgent.')
      }
      try {
        await (await getPhysicalDeviceClient(udid)).lock()
        return ok('Screen locked')
      } catch (error) {
        return err(`Error locking screen: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'unlock_screen',
    {
      description: 'Unlock the screen of a physical iPhone. Only works when the device has no passcode, or is passcode-unlocked but showing the lock screen.',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        udid: z.string().describe('Physical device identifier'),
      },
    },
    async ({ udid }) => {
      log('MCP', 'log', `unlock_screen udid=${udid}`)
      if (!isPhysicalDeviceUdid(udid)) {
        return err('unlock_screen is only available on physical devices via WebDriverAgent.')
      }
      try {
        await (await getPhysicalDeviceClient(udid)).unlock()
        return ok('Screen unlocked')
      } catch (error) {
        return err(`Error unlocking screen: ${errorMessage(error)}`)
      }
    },
  )
}
