import { describe, it } from 'node:test'
import assert from 'node:assert/strict'
import { AXScanClient } from '../src/idb/ax-scan-client.js'

const MOCK_DAEMON_SCRIPT = `
const readline = require('readline');
const mode = process.argv[1] || 'normal';
if (mode === 'noisy-ready') {
  process.stdout.write('loading frameworks...\\nREADY\\n');
} else {
  process.stdout.write('READY\\n');
}
let count = 0;
const rl = readline.createInterface({ input: process.stdin });
rl.on('line', (line) => {
  count++;
  const cmd = JSON.parse(line);
  if (mode === 'crash-on-cmd') {
    process.exit(42);
  }
  const delay = mode === 'slow-first' && count === 1 ? 60 : 5;
  setTimeout(() => {
    const payload = [{ type: 'Button', AXLabel: 'seq-' + count + '-x' + cmd.x_start, frame: { x: cmd.x_start, y: cmd.y_start, width: 40, height: 20 } }];
    process.stdout.write(JSON.stringify(payload) + '\\n---\\n');
  }, delay);
});
`

function createMockClient(mode: string, scanTimeoutMs = 2000): AXScanClient {
  return AXScanClient.createForTest(`SIM-TEST-${mode}`, {
    spawnCommand: { command: process.execPath, args: ['-e', MOCK_DAEMON_SCRIPT, mode] },
    screenSizeResolver: async () => ({ width: 400, height: 800 }),
    startupTimeoutMs: 3000,
    scanTimeoutMs,
  })
}

describe('AXScanClient queue and framing', () => {
  it('serializes concurrent scans cleanly without losing promises or corrupting READY framing', async () => {
    const client = createMockClient('slow-first')
    try {
      const [first, second, third] = await Promise.all([
        client.scan('top-left', 20),
        client.scan('bottom-right', 20),
        client.scan('full', 20),
      ])

      assert.equal((first[0] as { AXLabel: string }).AXLabel, 'seq-1-x10')
      assert.equal((second[0] as { AXLabel: string }).AXLabel, 'seq-2-x200')
      assert.equal((third[0] as { AXLabel: string }).AXLabel, 'seq-3-x10')
    } finally {
      await client.shutdown()
    }
  })

  it('ignores non-READY startup log lines before exact READY banner', async () => {
    const client = createMockClient('noisy-ready')
    try {
      const result = await client.scan('full', 20)
      assert.equal((result[0] as { AXLabel: string }).AXLabel, 'seq-1-x10')
    } finally {
      await client.shutdown()
    }
  })

  it('rejects pending and queued scans immediately when daemon exits unexpectedly', async () => {
    const client = createMockClient('crash-on-cmd', 5000)
    const startedAt = Date.now()
    try {
      const results = await Promise.allSettled([
        client.scan('full', 20),
        client.scan('top-half', 20),
      ])
      for (const r of results) {
        assert.equal(r.status, 'rejected')
        assert.match(String(r.reason), /exited unexpectedly/i)
      }
      assert.ok(Date.now() - startedAt < 2000, 'should fail immediately rather than waiting for scan timeout')
    } finally {
      await client.shutdown()
    }
  })

  it('aborts a queued scan cleanly without disturbing the active scan', async () => {
    const client = createMockClient('slow-first')
    try {
      const controller = new AbortController()
      const first = client.scan('top-left', 20)
      const second = client.scan('bottom-right', 20, controller.signal)
      controller.abort(new Error('cancelled by caller'))

      await assert.rejects(() => second, /cancelled by caller/)
      const firstRes = await first
      assert.equal((firstRes[0] as { AXLabel: string }).AXLabel, 'seq-1-x10')
    } finally {
      await client.shutdown()
    }
  })
})
