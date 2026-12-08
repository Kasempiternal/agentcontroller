import { describe, it } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { applyScanUiFilters, queryVisibleMatches, compactElements } from '../src/ui-filters.js'
import { normalizeSwipeParams } from '../src/tools/actions.js'
import { withDeadline, DeadlineError, sleep } from '../src/deadline.js'
import { createMcpServer } from '../src/mcp-server.js'
import type { UIElement } from '../src/types.js'

describe('ui-filters, swipe normalization & deadlines', () => {
  const sampleElements: UIElement[] = [
    { type: 'Other', AXLabel: null, frame: { x: 0, y: 0, width: 393, height: 852 } },
    { type: 'NavigationBar', AXLabel: 'Settings', frame: { x: 0, y: 0, width: 393, height: 44 } },
    { type: 'Button', AXLabel: 'Settings', AXUniqueId: 'settings-btn', frame: { x: 20, y: 120, width: 100, height: 44 } },
    { type: 'Button', AXLabel: 'Offscreen Save', frame: { x: 20, y: 1200, width: 100, height: 44 } },
    { type: 'StaticText', AXLabel: 'Settings', frame: { x: 20, y: 200, width: 100, height: 20 } },
  ]

  it('ranks interactive elements above container chrome and filters by role', () => {
    const allMatches = queryVisibleMatches(sampleElements, 393, 852, 'Settings')
    assert.equal(allMatches.length, 3)
    assert.equal(allMatches[0].type, 'Button')
    assert.equal(allMatches[2].type, 'NavigationBar')

    const buttonsOnly = queryVisibleMatches(sampleElements, 393, 852, 'Settings', 'XCUIElementTypeButton')
    assert.equal(buttonsOnly.length, 1)
    assert.equal(buttonsOnly[0].AXUniqueId, 'settings-btn')
  })

  it('warns when query only matches off-screen interactive elements and compacts output', () => {
    const offscreen = applyScanUiFilters(sampleElements, 393, 852, 'Offscreen Save')
    assert.equal(offscreen.elements.length, 1)
    assert.match(offscreen.warning ?? '', /off-screen/i)

    const compacted = compactElements([sampleElements[2]])
    assert.deepEqual(compacted, [{
      type: 'Button',
      label: 'Settings',
      id: 'settings-btn',
      frame: { x: 20, y: 120, width: 100, height: 44 },
    }])
  })

  it('normalizes swipe coordinate aliases', () => {
    assert.deepEqual(
      normalizeSwipeParams({ startX: 10, startY: 20, endX: 30, endY: 40, duration: 0.2 }),
      { fromX: 10, fromY: 20, toX: 30, toY: 40, duration: 0.2 },
    )
    assert.deepEqual(
      normalizeSwipeParams({ x1: 1, y1: 2, x2: 3, y2: 4 }),
      { fromX: 1, fromY: 2, toX: 3, toY: 4 },
    )
  })

  it('aborts AbortSignal on deadline timeout and wakes sleep immediately', async () => {
    let aborted = false
    const startedAt = Date.now()
    await assert.rejects(
      () => withDeadline(async (signal) => {
        signal.addEventListener('abort', () => { aborted = true })
        await sleep(5_000, signal)
      }, 40, 'test_op'),
      DeadlineError,
    )
    assert.equal(aborted, true)
    assert.ok(Date.now() - startedAt < 500)
  })
})

describe('iOS MCP tool registry contract', () => {
  it('registers the exact 36 tools documented in iOS/README.md', () => {
    const server = createMcpServer(0)
    const registeredMap = (server as unknown as { _registeredTools?: Record<string, unknown> })._registeredTools ?? {}
    const registeredNames = Object.keys(registeredMap).sort()

    const readme = readFileSync(new URL('../../README.md', import.meta.url), 'utf8')
    const documentedNames = Array.from(readme.matchAll(/^\| `([a-z_]+)` \|/gm), m => m[1]).sort()

    assert.equal(registeredNames.length, 36)
    assert.deepEqual(registeredNames, documentedNames)
  })
})
