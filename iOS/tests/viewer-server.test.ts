import { describe, it } from 'node:test'
import assert from 'node:assert/strict'
import http from 'node:http'
import { WebSocket } from 'ws'
import { createViewerServer } from '../src/viewer/server.js'

function rawHttpRequest(port: number, path: string, headers: Record<string, string> = {}): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, path, method: 'GET', headers }, (res) => {
      let body = ''
      res.on('data', (chunk: Buffer) => { body += chunk.toString() })
      res.on('end', () => resolve({ status: res.statusCode ?? 0, body }))
    })
    req.on('error', reject)
    req.end()
  })
}

function expectWsRejected(url: string, headers: Record<string, string>): Promise<number> {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url, { headers })
    ws.on('open', () => {
      ws.close()
      reject(new Error(`Expected WebSocket ${url} to be rejected`))
    })
    ws.on('unexpected-response', (_req, res) => {
      res.resume()
      resolve(res.statusCode ?? 0)
    })
    ws.on('error', () => {
      // unexpected-response handles HTTP rejections; swallow follow-on socket error.
    })
  })
}

describe('viewer server security and lifecycle', () => {
  it('enforces loopback Host, rejects HTTP Origin and cross-origin WS, survives malformed URI, and cleans up early disconnects', async () => {
    let resolveSlowClient: (() => void) | null = null
    const pngSample = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])

    const viewer = createViewerServer({
      pollIntervalMs: 25,
      getClient: async (udid) => {
        if (udid === 'SLOW-DISCONNECT') {
          await new Promise<void>(resolve => { resolveSlowClient = resolve })
        }
        return { screenshot: async () => pngSample }
      },
    })

    const port = await viewer.start(0)
    try {
      // 1. Valid loopback HTTP succeeds
      const okHealth = await rawHttpRequest(port, '/health', { Host: `127.0.0.1:${port}` })
      assert.equal(okHealth.status, 200)
      assert.deepEqual(JSON.parse(okHealth.body), { ok: true })

      // 2. Non-loopback Host and port-omitted Host on non-80 port rejected (DNS rebinding defense)
      const badHost = await rawHttpRequest(port, '/health', { Host: `evil.example:${port}` })
      assert.equal(badHost.status, 403)
      const omittedPortHost = await rawHttpRequest(port, '/health', { Host: 'localhost' })
      assert.equal(omittedPortHost.status, 403)

      // 3. Non-empty HTTP Origin rejected
      const badOriginHttp = await rawHttpRequest(port, '/health', {
        Host: `127.0.0.1:${port}`,
        Origin: 'https://evil.example',
      })
      assert.equal(badOriginHttp.status, 403)

      // 4. Cross-origin, wrong-port, and port-omitted Host WebSocket upgrades rejected with 403
      assert.equal(
        await expectWsRejected(`ws://127.0.0.1:${port}/stream/DEV-1`, { Origin: 'https://evil.example' }),
        403,
      )
      assert.equal(
        await expectWsRejected(`ws://127.0.0.1:${port}/stream/DEV-1`, { Origin: `http://127.0.0.1:${port + 1}` }),
        403,
      )
      assert.equal(
        await expectWsRejected(`ws://127.0.0.1:${port}/stream/DEV-1`, { Host: `evil.example:${port}` }),
        403,
      )
      assert.equal(
        await expectWsRejected(`ws://127.0.0.1:${port}/stream/DEV-1`, { Host: 'localhost', Origin: 'http://localhost' }),
        403,
      )

      // 5. Malformed percent-encoded URI returns 400 and does NOT crash the server
      assert.equal(
        await expectWsRejected(`ws://127.0.0.1:${port}/stream/%E0%A4%A`, { Host: `127.0.0.1:${port}` }),
        400,
      )
      const stillAlive = await rawHttpRequest(port, '/health', { Host: `127.0.0.1:${port}` })
      assert.equal(stillAlive.status, 200)

      // 6. Early WS disconnect while getClient awaits does not leak a relay interval
      await new Promise<void>((resolve, reject) => {
        const ws = new WebSocket(`ws://127.0.0.1:${port}/stream/SLOW-DISCONNECT`, {
          headers: { Origin: `http://127.0.0.1:${port}` },
        })
        ws.on('open', () => {
          ws.close()
        })
        ws.on('close', () => resolve())
        ws.on('error', reject)
      })
      // Unblock getClient after socket already closed and verify zero relays started
      if (resolveSlowClient) (resolveSlowClient as () => void)()
      await new Promise(resolve => setTimeout(resolve, 40))
      assert.equal(viewer.activeRelayCount(), 0)

      // 7. Same-origin WS streams binary frames and stops relay on close
      const received = await new Promise<Buffer>((resolve, reject) => {
        const ws = new WebSocket(`ws://127.0.0.1:${port}/stream/DEV-OK`, {
          headers: { Origin: `http://127.0.0.1:${port}` },
        })
        ws.once('message', (data) => {
          const buf = Buffer.isBuffer(data) ? data : Buffer.from(data as ArrayBuffer)
          ws.close()
          resolve(buf)
        })
        ws.once('error', reject)
      })
      assert.deepEqual(received, pngSample)
      await new Promise(resolve => setTimeout(resolve, 40))
      assert.equal(viewer.activeRelayCount(), 0)
    } finally {
      await viewer.close()
    }
  })
})
