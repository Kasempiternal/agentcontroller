import { describe, it, afterEach } from 'node:test'
import assert from 'node:assert/strict'
import { createServer } from 'node:http'
import type { AddressInfo } from 'node:net'
import { WDAClient, decodeXmlEntities } from '../src/wda/wda-client.js'

const TEST_UDID = '00008130-0011223344556677'

afterEach(() => {
  WDAClient.removeInstance(TEST_UDID)
})

describe('WDAClient XML parsing & describePoint', () => {
  it('decodes XML entities and tolerates > inside quoted attribute values', () => {
    assert.equal(decodeXmlEntities('A &gt; B &amp; &quot;C&quot; &#39;D&#x21;'), 'A > B & "C" \'D!')

    const xml = [
      '<XCUIElementTypeApplication name="Demo" label="Demo" x="0" y="0" width="393" height="852" enabled="true" visible="true" accessible="false">',
      '  <XCUIElementTypeButton name="nextBtn" label="Continue &gt; Save &amp; Exit" value="1 &gt; 0" x="20" y="100" width="120" height="44" enabled="true" visible="true" accessible="true"/>',
      '  <XCUIElementTypeStaticText name="rawArrow" label="Price > $10" x="20" y="200" width="150" height="30" enabled="false" visible="true" accessible="true"/>',
      '</XCUIElementTypeApplication>',
    ].join('\n')

    const client = WDAClient.getInstance(TEST_UDID, 8100, '127.0.0.1')
    const elements = client.parseAccessibilityXml(xml, false)

    const btn = elements.find(e => e.type === 'Button')
    assert.ok(btn, 'Button should be parsed')
    assert.equal(btn.AXLabel, 'Continue > Save & Exit')
    assert.equal(btn.AXValue, '1 > 0')
    assert.equal(btn.AXUniqueId, 'nextBtn')
    assert.deepEqual(btn.frame, { x: 20, y: 100, width: 120, height: 44 })

    const text = elements.find(e => e.type === 'StaticText')
    assert.ok(text, 'StaticText with raw > in label should not truncate')
    assert.equal(text.AXLabel, 'Price > $10')
  })

  it('findElementAtPoint picks the smallest containing element by frame', () => {
    const xml = [
      '<XCUIElementTypeApplication name="App" x="0" y="0" width="393" height="852" enabled="true" visible="true">',
      '  <XCUIElementTypeCell name="Row" x="0" y="100" width="393" height="80" enabled="true" visible="true">',
      '    <XCUIElementTypeButton name="Action" label="Buy" x="300" y="120" width="70" height="40" enabled="true" visible="true" accessible="true"/>',
      '  </XCUIElementTypeCell>',
      '</XCUIElementTypeApplication>',
    ].join('\n')

    const client = WDAClient.getInstance(TEST_UDID, 8100, '127.0.0.1')
    const parsed = client.parseAccessibilityXml(xml, true)

    const hitBtn = client.findElementAtPoint(parsed, 330, 140)
    assert.ok(hitBtn)
    assert.equal(hitBtn.type, 'Button')
    assert.equal(hitBtn.AXLabel, 'Buy')

    const hitRow = client.findElementAtPoint(parsed, 50, 140)
    assert.ok(hitRow)
    assert.equal(hitRow.type, 'Cell')

    const miss = client.findElementAtPoint(parsed, 500, 900)
    assert.equal(miss, null)
  })
})

describe('WDAClient HTTP lifecycle', () => {
  it('probeReachable checks /status without populating WDAClient cache', async () => {
    const server = createServer((req, res) => {
      if (req.url === '/status') {
        res.writeHead(200, { 'Content-Type': 'application/json' })
        res.end(JSON.stringify({ value: { ready: true } }))
        return
      }
      res.writeHead(404).end()
    })
    await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
    const { port } = server.address() as AddressInfo

    try {
      const ok = await WDAClient.probeReachable('127.0.0.1', port, 2000)
      assert.equal(ok, true)
      assert.equal(WDAClient.getExistingInstance(TEST_UDID, port), null)
    } finally {
      await new Promise<void>(resolve => server.close(() => resolve()))
    }
  })

  it('retries stale 404 session and preserves custom timeoutMs', async () => {
    let sessionCount = 0
    let sourceCalls = 0
    const server = createServer((req, res) => {
      if (req.method === 'POST' && req.url === '/session') {
        sessionCount++
        res.writeHead(200, { 'Content-Type': 'application/json' })
        res.end(JSON.stringify({ value: { sessionId: `sess-${sessionCount}` }, sessionId: `sess-${sessionCount}` }))
        return
      }
      if (req.method === 'GET' && req.url?.endsWith('/source')) {
        sourceCalls++
        if (sourceCalls === 1) {
          res.writeHead(404, { 'Content-Type': 'application/json' })
          res.end(JSON.stringify({ value: { error: 'invalid session id', message: 'Session does not exist' } }))
          return
        }
        // Delay 250ms on retry so a short 80ms timeout proves timeoutMs survived 404 recursion.
        setTimeout(() => {
          if (!res.writableEnded) {
            res.writeHead(200, { 'Content-Type': 'application/json' })
            res.end(JSON.stringify({ value: '<XCUIElementTypeApplication x="0" y="0" width="393" height="852" enabled="true" visible="true"/>' }))
          }
        }, 250)
        return
      }
      res.writeHead(404).end()
    })
    await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve))
    const { port } = server.address() as AddressInfo

    try {
      const client = WDAClient.getInstance(TEST_UDID, port, '127.0.0.1')
      await client.createSession()
      // Call private request with short timeout to verify 404 retry forwards timeoutMs.
      const reqFn = (client as unknown as {
        request: <T>(m: string, p: string, b?: unknown, r?: boolean, t?: number) => Promise<T>
      }).request.bind(client)
      await assert.rejects(
        () => reqFn('GET', '/session/sess-1/source', undefined, false, 80),
        (err: unknown) => err instanceof Error && (err.name === 'TimeoutError' || /abort|timeout/i.test(err.message)),
      )
      assert.equal(sessionCount, 2)
      assert.equal(sourceCalls, 2)
    } finally {
      WDAClient.removeInstance(TEST_UDID, port)
      await new Promise<void>(resolve => server.close(() => resolve()))
    }
  })
})
