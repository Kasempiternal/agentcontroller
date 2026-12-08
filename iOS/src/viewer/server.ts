import express from 'express'
import { createServer, type IncomingMessage, type Server } from 'node:http'
import type { Duplex } from 'node:stream'
import { WebSocketServer, WebSocket } from 'ws'
import { log } from '../logger.js'
import { getDeviceClient } from '../device-client.js'
import type { DeviceClient } from '../types.js'

const VIEWER_HTML = `<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>AgentController iOS viewer</title>
<style>
  * { margin: 0; padding: 0; box-sizing: border-box; }
  body { background: #1a1a1a; display: flex; justify-content: center; align-items: center; height: 100vh; font-family: system-ui; }
  .device-frame {
    background: #2C2B2C;
    border-radius: 44px;
    padding: 16px;
    box-shadow: 0 20px 60px rgba(0,0,0,0.5), inset 0 1px 0 rgba(255,255,255,0.05);
  }
  .screen-container {
    background: #000;
    border-radius: 32px;
    overflow: hidden;
    position: relative;
  }
  canvas {
    display: block;
    width: 100%;
    height: 100%;
  }
  .status {
    position: fixed;
    bottom: 16px;
    left: 50%;
    transform: translateX(-50%);
    color: #666;
    font-size: 12px;
  }
  .no-device {
    color: #888;
    text-align: center;
    padding: 40px;
    font-size: 14px;
  }
</style>
</head>
<body>
<div id="root">
  <div class="no-device" id="no-device">Connecting to device...</div>
</div>
<div class="status" id="status"></div>
<script>
  const params = new URLSearchParams(location.search);
  const udid = params.get('udid');
  if (!udid) {
    document.getElementById('no-device').textContent = 'No device UDID specified. Use ?udid=DEVICE_UDID';
  } else {
    const root = document.getElementById('root');
    root.innerHTML = '';
    const frame = document.createElement('div');
    frame.className = 'device-frame';
    const container = document.createElement('div');
    container.className = 'screen-container';
    const canvas = document.createElement('canvas');
    container.appendChild(canvas);
    frame.appendChild(container);
    root.appendChild(frame);

    const ctx = canvas.getContext('2d');
    const status = document.getElementById('status');
    let frameCount = 0;
    let lastFpsTime = Date.now();

    const wsProto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    const ws = new WebSocket(wsProto + '//' + location.host + '/stream/' + encodeURIComponent(udid));
    ws.binaryType = 'arraybuffer';

    ws.onopen = () => { status.textContent = 'Connected'; };
    ws.onclose = () => { status.textContent = 'Disconnected'; };
    ws.onerror = () => { status.textContent = 'Connection error'; };

    ws.onmessage = (event) => {
      const blob = new Blob([event.data], { type: 'image/png' });
      const url = URL.createObjectURL(blob);
      const img = new Image();
      img.onload = () => {
        if (canvas.width !== img.width || canvas.height !== img.height) {
          canvas.width = img.width;
          canvas.height = img.height;
          const aspect = img.width / img.height;
          const maxH = window.innerHeight - 100;
          const h = Math.min(maxH, 800);
          container.style.width = Math.round(h * aspect) + 'px';
          container.style.height = h + 'px';
        }
        ctx.drawImage(img, 0, 0);
        URL.revokeObjectURL(url);
        frameCount++;
        const now = Date.now();
        if (now - lastFpsTime >= 1000) {
          status.textContent = frameCount + ' fps';
          frameCount = 0;
          lastFpsTime = now;
        }
      };
      img.src = url;
    };
  }
</script>
</body>
</html>`

const LOOPBACK_HOST_RE = /^(localhost|127\.0\.0\.1|\[::1\])(?::(\d+))?$/i

export function isLoopbackHost(hostHeader: string | undefined, boundPort?: number): boolean {
  if (!hostHeader) return false
  const match = hostHeader.trim().match(LOOPBACK_HOST_RE)
  if (!match) return false
  if (boundPort !== undefined) {
    const declaredPort = match[2] !== undefined ? Number(match[2]) : 80
    if (declaredPort !== boundPort) return false
  }
  return true
}

export function hasDisallowedOrigin(originHeader: string | string[] | undefined): boolean {
  if (originHeader === undefined) return false
  const value = Array.isArray(originHeader) ? originHeader.join(',') : originHeader
  return value.trim().length > 0
}

export function isAllowedWebSocketOrigin(
  originHeader: string | string[] | undefined,
  validatedLoopbackHost: string,
): boolean {
  if (originHeader === undefined) return true
  const raw = (Array.isArray(originHeader) ? originHeader[0] : originHeader)?.trim() ?? ''
  if (!raw) return true
  try {
    const parsed = new URL(raw)
    if (parsed.protocol !== 'http:') return false
    return parsed.host.toLowerCase() === validatedLoopbackHost.trim().toLowerCase()
  } catch {
    return false
  }
}

function rejectUpgrade(socket: Duplex, statusCode: number, reason: string): void {
  socket.write(`HTTP/1.1 ${statusCode} ${reason}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`)
  socket.destroy()
}

interface DeviceStreamRelay {
  clients: Set<WebSocket>
  intervalId: ReturnType<typeof setInterval>
}

const MAX_CONSECUTIVE_FAILURES = 10

export interface ViewerServerOptions {
  getClient?: (udid: string) => Promise<Pick<DeviceClient, 'screenshot'>>
  pollIntervalMs?: number
}

export interface ViewerServerHandle {
  server: Server
  start: (port: number) => Promise<number>
  close: () => Promise<void>
  activeRelayCount: () => number
}

export function createViewerServer(options: ViewerServerOptions = {}): ViewerServerHandle {
  const resolveClient = options.getClient ?? ((udid: string) => getDeviceClient(udid))
  const pollIntervalMs = options.pollIntervalMs ?? 50
  const activeRelays = new Map<string, DeviceStreamRelay>()
  let boundPort: number | undefined

  function startRelay(udid: string, client: Pick<DeviceClient, 'screenshot'>, ws: WebSocket): void {
    const existing = activeRelays.get(udid)
    if (existing) {
      existing.clients.add(ws)
      log('ViewerRelay', 'log', `Client joined relay for ${udid} (${existing.clients.size} clients)`)
      return
    }

    const clients = new Set<WebSocket>([ws])
    let pending = false
    let consecutiveFailures = 0

    const intervalId = setInterval(async () => {
      if (pending || clients.size === 0) return
      pending = true
      try {
        const pngBuffer = await client.screenshot()
        consecutiveFailures = 0
        for (const c of clients) {
          if (c.readyState === WebSocket.OPEN) c.send(pngBuffer)
        }
      } catch (e) {
        consecutiveFailures++
        if (consecutiveFailures <= 3 || consecutiveFailures === MAX_CONSECUTIVE_FAILURES) {
          log('ViewerRelay', 'warn', `Screenshot poll failed for ${udid} (${consecutiveFailures}/${MAX_CONSECUTIVE_FAILURES}): ${e}`)
        }
        if (consecutiveFailures >= MAX_CONSECUTIVE_FAILURES) {
          log('ViewerRelay', 'warn', `Stopping relay for ${udid} after ${MAX_CONSECUTIVE_FAILURES} consecutive failures`)
          for (const c of clients) c.close(1011, 'WDA session lost')
          clearInterval(intervalId)
          activeRelays.delete(udid)
        }
      } finally {
        pending = false
      }
    }, pollIntervalMs)

    activeRelays.set(udid, { clients, intervalId })
    log('ViewerRelay', 'log', `Started relay for ${udid}`)
  }

  function removeClientFromRelay(udid: string, ws: WebSocket): void {
    const relay = activeRelays.get(udid)
    if (!relay) return
    relay.clients.delete(ws)
    if (relay.clients.size === 0) {
      clearInterval(relay.intervalId)
      activeRelays.delete(udid)
      log('ViewerRelay', 'log', `Stopped relay for ${udid} (no clients)`)
    }
  }

  function stopAllRelays(): void {
    for (const [udid, relay] of activeRelays) {
      clearInterval(relay.intervalId)
      for (const c of relay.clients) {
        try { c.close(1001, 'Server shutting down') } catch { /* ignore */ }
      }
      log('ViewerRelay', 'log', `Stopped relay for ${udid} (shutdown)`)
    }
    activeRelays.clear()
  }

  const app = express()

  // Reject DNS rebinding and cross-origin browser probes before serving any route.
  app.use((req, res, next) => {
    if (!isLoopbackHost(req.headers.host, boundPort) || hasDisallowedOrigin(req.headers.origin)) {
      res.status(403).type('text/plain').send('Forbidden')
      return
    }
    next()
  })

  app.get('/', (_req, res) => {
    res.type('html').send(VIEWER_HTML)
  })

  app.get('/health', (_req, res) => {
    res.json({ ok: true })
  })

  const httpServer = createServer(app)
  const wss = new WebSocketServer({ noServer: true })

  httpServer.on('upgrade', (req: IncomingMessage, socket: Duplex, head: Buffer) => {
    const hostHeader = req.headers.host
    if (!isLoopbackHost(hostHeader, boundPort) || !isAllowedWebSocketOrigin(req.headers.origin, hostHeader!)) {
      rejectUpgrade(socket, 403, 'Forbidden')
      return
    }

    const rawUrl = req.url ?? ''
    let pathname = ''
    try {
      pathname = new URL(rawUrl, 'http://localhost').pathname
    } catch {
      rejectUpgrade(socket, 400, 'Bad Request')
      return
    }

    const match = pathname.match(/^\/stream\/([^/]+)$/)
    if (!match) {
      rejectUpgrade(socket, 404, 'Not Found')
      return
    }

    let decodedUdid: string
    try {
      decodedUdid = decodeURIComponent(match[1])
    } catch {
      rejectUpgrade(socket, 400, 'Bad Request')
      return
    }
    if (!decodedUdid) {
      rejectUpgrade(socket, 400, 'Bad Request')
      return
    }

    wss.handleUpgrade(req, socket, head, (ws) => {
      wss.emit('connection', ws, req, decodedUdid)
    })
  })

  wss.on('connection', (ws: WebSocket, _req: IncomingMessage, decodedUdid: string) => {
    log('ViewerRelay', 'log', `WS connected for device ${decodedUdid}`)

    let closed = false
    const onDisconnect = () => {
      closed = true
      removeClientFromRelay(decodedUdid, ws)
    }
    ws.on('close', onDisconnect)
    ws.on('error', onDisconnect)

    void (async () => {
      try {
        const client = await resolveClient(decodedUdid)
        if (closed || ws.readyState !== WebSocket.OPEN) {
          removeClientFromRelay(decodedUdid, ws)
          return
        }
        startRelay(decodedUdid, client, ws)
      } catch (e) {
        log('ViewerRelay', 'error', `Failed to start relay for ${decodedUdid}: ${e}`)
        if (!closed && ws.readyState === WebSocket.OPEN) {
          ws.close(1011, 'Failed to connect to device')
        }
      }
    })()
  })

  const start = (port: number): Promise<number> => {
    return new Promise((resolve, reject) => {
      const tryPort = (p: number) => {
        httpServer.once('error', (err: NodeJS.ErrnoException) => {
          if (err.code === 'EADDRINUSE' && p < port + 50 && port !== 0) {
            tryPort(p + 1)
          } else {
            reject(err)
          }
        })
        // Loopback only: the viewer streams the device screen unauthenticated,
        // so it must never be reachable from the network.
        httpServer.listen(p, '127.0.0.1', () => {
          const addr = httpServer.address()
          boundPort = typeof addr === 'object' && addr ? addr.port : p
          log('Viewer', 'log', `Viewer server listening on http://localhost:${boundPort}`)
          resolve(boundPort)
        })
      }
      tryPort(port)
    })
  }

  const close = async (): Promise<void> => {
    stopAllRelays()
    await new Promise<void>((resolve) => {
      wss.close(() => {
        if (httpServer.listening) {
          httpServer.close(() => resolve())
        } else {
          resolve()
        }
      })
    })
  }

  return {
    server: httpServer,
    start,
    close,
    activeRelayCount: () => activeRelays.size,
  }
}
