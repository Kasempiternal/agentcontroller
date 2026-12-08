import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js'
import { createMcpServerWithContext } from './mcp-server.js'
import { createViewerServer, type ViewerServerHandle } from './viewer/server.js'
import { prewarmSimulator } from './prewarm.js'
import { shutdownAllIDBClients } from './idb/idb-client.js'
import { AXScanClient } from './idb/ax-scan-client.js'
import { WDAClient } from './wda/wda-client.js'
import { log } from './logger.js'

const DEFAULT_VIEWER_PORT = 5150

export async function startServer(): Promise<void> {
  log('Server', 'log', 'Starting agentcontroller-ios...')

  let viewer: ViewerServerHandle | null = null
  let viewerPort = 0
  try {
    viewer = createViewerServer()
    viewerPort = await viewer.start(DEFAULT_VIEWER_PORT)
    log('Server', 'log', `Viewer server listening on http://localhost:${viewerPort}`)
  } catch (e) {
    log('Server', 'warn', `Viewer server failed to start (non-fatal): ${e}`)
    viewer = null
  }

  const { server, context } = createMcpServerWithContext(viewerPort)
  const transport = new StdioServerTransport()
  await server.connect(transport)

  let shuttingDown = false
  const shutdown = async (signal: string) => {
    if (shuttingDown) return
    shuttingDown = true
    log('Server', 'log', `Received ${signal}, shutting down...`)
    await Promise.allSettled([
      viewer?.close() ?? Promise.resolve(),
      context.stopAllRecordings(),
      WDAClient.shutdownAll(),
      AXScanClient.shutdownAll(),
      shutdownAllIDBClients(),
    ])
    process.exit(0)
  }

  process.once('SIGINT', () => { void shutdown('SIGINT') })
  process.once('SIGTERM', () => { void shutdown('SIGTERM') })

  log('Server', 'log', `MCP server running (stdio).${viewerPort ? ` Viewer at http://localhost:${viewerPort}` : ''}`)

  if (process.env.AGENTCONTROLLER_IOS_NO_PREWARM !== '1') prewarmSimulator()
}
