import type { McpServer } from '@modelcontextprotocol/sdk/server/mcp.js'
import { z } from 'zod'
import { promises as fs } from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import { execFile, spawn } from 'node:child_process'
import { promisify } from 'node:util'
import { AXScanClient } from '../idb/ax-scan-client.js'
import { getDeviceClient, getPhysicalDeviceClient } from '../device-client.js'
import { isPhysicalDeviceUdid, type ScanRegion, type UIElement } from '../types.js'
import { wdaScanGrid } from '../wda/wda-scan.js'
import { applyScanUiFilters, applyDescribeScreenFilters, queryVisibleMatches, compactElements } from '../ui-filters.js'
import { withDeadline, sleep } from '../deadline.js'
import { childEnv } from '../child-env.js'
import { log } from '../logger.js'
import {
  ToolContext,
  DEFAULT_FRAME,
  SCAN_DEADLINE_MS,
  scanRegionSchema,
  pngDimensions,
  jsonOk,
  err,
  errorMessage,
  type ToolExtra,
} from './context.js'

const execFileAsync = promisify(execFile)

function computeResizedDimensions(
  width: number,
  height: number,
  maxLongestSide?: number,
): { width: number; height: number } {
  if (maxLongestSide !== undefined && maxLongestSide > 0) {
    const longest = Math.max(width, height)
    if (longest <= maxLongestSide) return { width, height }
    const scale = maxLongestSide / longest
    return {
      width: Math.max(1, Math.round(width * scale)),
      height: Math.max(1, Math.round(height * scale)),
    }
  }
  return {
    width: Math.max(1, Math.round(width / 3)),
    height: Math.max(1, Math.round(height / 3)),
  }
}

export function registerScreenTools(server: McpServer, ctx: ToolContext): void {
  server.registerTool(
    'describe_screen',
    {
      description: `Get the full UI element hierarchy of the current screen. Returns ALL element types (buttons, text, images, containers, etc.) that are currently visible on screen.

Filters applied automatically:
- Off-screen elements are excluded
- Generic unlabeled container nodes are excluded

For finding tappable elements specifically, prefer scan_ui instead.`,
      inputSchema: {
        udid: z.string().optional().describe('Device identifier (default: "booted" for current simulator)'),
        nested: z.boolean().optional().describe('Include nested element hierarchy'),
      },
      annotations: { readOnlyHint: true },
    },
    async ({ udid = 'booted', nested = false }) => {
      log('MCP', 'log', `describe_screen udid=${udid} nested=${nested}`)
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        const client = await getDeviceClient(resolvedUdid)
        const [raw, frame] = await Promise.all([
          client.describeAll(nested),
          ctx.resolveReferenceFrame(resolvedUdid).catch(() => DEFAULT_FRAME),
        ])

        const rawArray = Array.isArray(raw) ? raw : [raw]
        const filtered = applyDescribeScreenFilters(rawArray as UIElement[], frame.width, frame.height)
        return jsonOk(compactElements(filtered))
      } catch (error) {
        return err(`Error describing screen: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'scan_ui',
    {
      description: `Find interactive UI elements (buttons, links, text fields, switches, icons, etc.) on the current screen. Returns only tappable/interactive elements with their coordinates.

Use the "query" parameter to search for a specific element by label (e.g. "Add to Cart", "Settings"). When a query is provided:
- First searches visible interactive elements matching the query
- If not found on-screen, searches off-screen elements and warns you to scroll
- If no interactive match, falls back to all visible interactive elements

Without a query, returns all visible interactive elements on screen.

Region options optimize scan time:
- "top-left" / "top-right" / "bottom-left" / "bottom-right": ~250ms
- "top-half" / "bottom-half": ~500ms
- "full": ~1s (entire screen)

For the complete element tree (all types), use describe_screen instead.`,
      annotations: { readOnlyHint: true },
      inputSchema: {
        region: scanRegionSchema.describe('Screen region to scan'),
        query: z.string().optional().describe('Search for elements matching this text (case-insensitive)'),
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
      },
    },
    async ({ region, query, udid = 'booted' }, extra: ToolExtra) => {
      log('MCP', 'log', `scan_ui region=${region} query=${query ?? '(none)'} udid=${udid}`)
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        const frame = await ctx.resolveReferenceFrame(resolvedUdid).catch(() => DEFAULT_FRAME)

        const rawElements = await withDeadline(async (deadlineSignal) => {
          const signal = extra?.signal ? AbortSignal.any([extra.signal, deadlineSignal]) : deadlineSignal
          if (isPhysicalDeviceUdid(resolvedUdid)) {
            const client = await getPhysicalDeviceClient(resolvedUdid)
            return await wdaScanGrid(client, region as ScanRegion, frame, signal)
          }
          return await AXScanClient.getInstance(resolvedUdid).scan(region as ScanRegion, 25, signal)
        }, SCAN_DEADLINE_MS, 'scan_ui')

        const { elements, warning } = applyScanUiFilters(rawElements as UIElement[], frame.width, frame.height, query)
        const content: { type: 'text'; text: string }[] = []
        if (warning) content.push({ type: 'text', text: `Warning: ${warning}` })
        content.push({ type: 'text', text: JSON.stringify(compactElements(elements)) })
        return { content }
      } catch (error) {
        return err(`Error scanning UI: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'wait_for_element',
    {
      description: `Wait until an element whose label, title, or value matches the query is visible on screen. Polls the UI until it appears or the timeout elapses.

Returns {found: true, elapsedMs, elements} on match or {found: false, elapsedMs, message} on timeout (non-error, aligned with desktop wait_for_element). Use after taps or navigation instead of guessing fixed delays.`,
      annotations: { readOnlyHint: true },
      inputSchema: {
        query: z.string().describe('Text to match against element labels/titles/values (case-insensitive)'),
        timeout: z.number().optional().describe('How long to keep polling in seconds (default: 10)'),
        timeoutMs: z.number().optional().describe('How long to keep polling in ms (deprecated alias for timeout)'),
        intervalMs: z.number().optional().describe('Delay between polls in ms (default: adaptive, 250ms growing to 1000ms)'),
        role: z.string().optional().describe('Optional element type filter (e.g. "Button", "StaticText", "Cell")'),
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
      },
    },
    async ({ query, timeout, timeoutMs, intervalMs, role, udid = 'booted' }, extra: ToolExtra) => {
      const effectiveTimeoutMs = timeout !== undefined
        ? Math.max(0, Math.round(timeout * 1000))
        : (timeoutMs ?? 10_000)
      log('MCP', 'log', `wait_for_element query=${query} timeoutMs=${effectiveTimeoutMs} udid=${udid}`)
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        const frame = await ctx.resolveReferenceFrame(resolvedUdid).catch(() => DEFAULT_FRAME)
        const physical = isPhysicalDeviceUdid(resolvedUdid)
        const startedAt = Date.now()
        const deadline = startedAt + effectiveTimeoutMs
        const signal = extra?.signal

        let interval = intervalMs ?? 250
        let attempt = 0
        for (;;) {
          if (signal?.aborted) {
            throw signal.reason instanceof Error ? signal.reason : new Error('wait_for_element aborted')
          }

          attempt++
          let matches: UIElement[] = []
          try {
            const raw = physical
              ? await wdaScanGrid(await getPhysicalDeviceClient(resolvedUdid), 'full', frame, signal)
              : await (await getDeviceClient(resolvedUdid)).describeAll(false)
            const rawArray = (Array.isArray(raw) ? raw : [raw]) as UIElement[]
            matches = queryVisibleMatches(rawArray, frame.width, frame.height, query, role)
          } catch (e) {
            if (signal?.aborted) throw e
          }

          const remainingMs = deadline - Date.now()
          const lastChance = remainingMs <= 0 || remainingMs < interval
          if (matches.length === 0 && !physical && (attempt % 3 === 0 || lastChance)) {
            try {
              const raw = await AXScanClient.getInstance(resolvedUdid).scan('full', 25, signal)
              matches = queryVisibleMatches(raw as UIElement[], frame.width, frame.height, query, role)
            } catch (e) {
              if (signal?.aborted) throw e
            }
          }

          if (matches.length > 0) {
            return jsonOk({ found: true, elapsedMs: Date.now() - startedAt, elements: compactElements(matches) })
          }
          if (lastChance) break
          await sleep(Math.min(interval, Math.max(10, deadline - Date.now())), signal)
          if (intervalMs === undefined) interval = Math.min(Math.round(interval * 1.5), 1000)
        }

        return jsonOk({
          found: false,
          elapsedMs: Date.now() - startedAt,
          message: `No element matching "${query}" appeared within ${effectiveTimeoutMs}ms.`,
        })
      } catch (error) {
        return err(`Error waiting for element: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'get_screenshot',
    {
      description: 'Capture a screenshot of the current iPhone screen. Returns an inline downscaled JPEG preview (cleans up all temp files automatically) or saves full-resolution PNG to outputPath when requested.',
      annotations: { readOnlyHint: true },
      inputSchema: {
        udid: z.string().optional().describe('Device identifier (default: "booted")'),
        maxLongestSide: z.number().int().positive().optional().describe('Max longest pixel side for the inline preview (default: 1/3 native resolution)'),
        quality: z.number().int().min(10).max(100).optional().describe('JPEG quality 10-100 for inline preview (default: 80)'),
        outputPath: z.string().optional().describe('Optional absolute path where the full-resolution PNG should be saved'),
      },
    },
    async ({ udid = 'booted', maxLongestSide, quality = 80, outputPath }, extra: ToolExtra) => {
      log('MCP', 'log', `get_screenshot udid=${udid}`)
      const unique = `${Date.now()}-${Math.random().toString(36).slice(2, 8)}`
      const tempRawFile = path.join(os.tmpdir(), `agentcontroller-ios-screenshot-${unique}.png`)
      const rawFile = outputPath ? path.resolve(outputPath) : tempRawFile
      const resizedFile = path.join(os.tmpdir(), `agentcontroller-ios-screenshot-${unique}-sm.jpg`)

      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        if (outputPath) {
          await fs.mkdir(path.dirname(rawFile), { recursive: true })
        }

        let header: Buffer
        if (isPhysicalDeviceUdid(resolvedUdid)) {
          const client = await getPhysicalDeviceClient(resolvedUdid)
          const pngBuffer = await client.screenshot()
          await fs.writeFile(rawFile, pngBuffer)
          header = pngBuffer.subarray(0, 24)
        } else {
          await execFileAsync(
            'xcrun',
            ['simctl', 'io', resolvedUdid, 'screenshot', '--type=png', rawFile],
            { env: childEnv(), timeout: 10_000, signal: extra?.signal },
          )
          const fh = await fs.open(rawFile, 'r')
          try {
            header = Buffer.alloc(24)
            await fh.read(header, 0, 24, 0)
          } finally {
            await fh.close()
          }
        }

        const dims = pngDimensions(header)
        let imageFile = rawFile
        let mimeType = 'image/png'
        if (dims) {
          const target = computeResizedDimensions(dims.width, dims.height, maxLongestSide)
          await execFileAsync(
            'sips',
            [
              '--resampleWidth', String(target.width),
              '--resampleHeight', String(target.height),
              '-s', 'format', 'jpeg',
              '-s', 'formatOptions', String(quality),
              rawFile, '--out', resizedFile,
            ],
            { timeout: 5_000, signal: extra?.signal },
          )
          imageFile = resizedFile
          mimeType = 'image/jpeg'
        }

        const data = (await fs.readFile(imageFile)).toString('base64')
        const meta = {
          ...(outputPath ? { path: rawFile } : {}),
          ...(dims ? { width: dims.width, height: dims.height } : {}),
          format: mimeType === 'image/jpeg' ? 'jpeg' : 'png',
        }
        return {
          content: [
            { type: 'text', text: JSON.stringify(meta) },
            { type: 'image', data, mimeType },
          ],
        }
      } catch (error) {
        return err(`Error capturing screenshot: ${errorMessage(error)}`)
      } finally {
        await fs.unlink(resizedFile).catch(() => {})
        if (!outputPath) {
          await fs.unlink(tempRawFile).catch(() => {})
        }
      }
    },
  )

  server.registerTool(
    'start_recording',
    {
      description: 'Start recording an iOS simulator screen to an H.264 video file. Stop with stop_recording, which returns the file path. Not supported on physical devices.',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        udid: z.string().optional().describe('Simulator identifier (default: "booted")'),
        outputPath: z.string().optional().describe('Optional destination .mp4 path'),
      },
    },
    async ({ udid = 'booted', outputPath }, extra: ToolExtra) => {
      log('MCP', 'log', `start_recording udid=${udid}`)
      if (isPhysicalDeviceUdid(udid)) {
        return err('start_recording is not supported on physical devices; it records simulators via simctl.')
      }
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        if (ctx.activeRecordings.has(resolvedUdid)) {
          return err(`A recording is already running for ${resolvedUdid}. Call stop_recording first.`)
        }

        const outPath = outputPath
          ? path.resolve(outputPath)
          : path.join(os.tmpdir(), `agentcontroller-ios-recording-${Date.now()}-${Math.random().toString(36).slice(2, 6)}.mp4`)
        await fs.mkdir(path.dirname(outPath), { recursive: true })

        const proc = spawn(
          'xcrun',
          ['simctl', 'io', resolvedUdid, 'recordVideo', '--codec', 'h264', '--force', outPath],
          { env: childEnv(), stdio: ['ignore', 'ignore', 'pipe'] },
        )
        let stderr = ''
        proc.stderr?.on('data', (d: Buffer) => { stderr += d.toString() })
        proc.on('exit', () => { ctx.activeRecordings.delete(resolvedUdid) })

        await sleep(500, extra?.signal)
        if (proc.exitCode !== null) {
          return err(`Recording failed to start (exit ${proc.exitCode}): ${stderr.trim()}`)
        }

        ctx.activeRecordings.set(resolvedUdid, { proc, path: outPath })
        return jsonOk({ recording: true, udid: resolvedUdid, path: outPath })
      } catch (error) {
        return err(`Error starting recording: ${errorMessage(error)}`)
      }
    },
  )

  server.registerTool(
    'stop_recording',
    {
      description: 'Stop the active simulator screen recording and return the path of the finished video file.',
      annotations: { readOnlyHint: false, destructiveHint: false },
      inputSchema: {
        udid: z.string().optional().describe('Simulator identifier (default: "booted")'),
      },
    },
    async ({ udid = 'booted' }) => {
      log('MCP', 'log', `stop_recording udid=${udid}`)
      try {
        const resolvedUdid = await ctx.resolveActionUdid(udid)
        const recording = ctx.activeRecordings.get(resolvedUdid)
        if (!recording) {
          return err(`No active recording for ${resolvedUdid}.`)
        }

        await new Promise<void>((resolve) => {
          if (recording.proc.exitCode !== null) {
            resolve()
            return
          }
          const killTimer = setTimeout(() => {
            try { recording.proc.kill('SIGKILL') } catch { /* ignore */ }
            resolve()
          }, 10_000)
          recording.proc.once('exit', () => {
            clearTimeout(killTimer)
            resolve()
          })
          recording.proc.kill('SIGINT')
        })
        ctx.activeRecordings.delete(resolvedUdid)

        return jsonOk({ recording: false, path: recording.path })
      } catch (error) {
        return err(`Error stopping recording: ${errorMessage(error)}`)
      }
    },
  )
}
