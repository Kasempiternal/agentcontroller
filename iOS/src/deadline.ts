/**
 * Hard ceiling for device calls that can stall (locked phone, wedged WebDriverAgent,
 * busy idb companion). Passes an AbortSignal so cancellable loops and child processes
 * stop immediately on timeout instead of running orphaned in the background.
 */
export class DeadlineError extends Error {
  constructor(message: string) {
    super(message)
    this.name = 'DeadlineError'
  }
}

export function withDeadline<T>(
  work: Promise<T> | ((signal: AbortSignal) => Promise<T>),
  ms: number,
  what: string,
): Promise<T> {
  const controller = new AbortController()
  let timer: ReturnType<typeof setTimeout> | undefined

  const timeout = new Promise<never>((_, reject) => {
    timer = setTimeout(() => {
      const error = new DeadlineError(
        `${what} did not finish within ${Math.round(ms / 1000)}s. The device may be locked, its WebDriverAgent stalled, or the simulator busy. ` +
        'Check with get_screenshot, use unlock_screen for a locked phone or setup_device to restart WebDriverAgent, then retry once. Do not wait on it again.',
      )
      controller.abort(error)
      reject(error)
    }, ms)
  })

  const task = typeof work === 'function'
    ? Promise.resolve().then(() => work(controller.signal))
    : work

  // Prevent unhandled rejection if the underlying task rejects after timeout wins the race.
  task.catch(() => {})

  return Promise.race([task, timeout]).finally(() => {
    if (timer !== undefined) clearTimeout(timer)
  })
}

export function sleep(ms: number, signal?: AbortSignal): Promise<void> {
  if (signal?.aborted) {
    return Promise.reject(signal.reason instanceof Error ? signal.reason : new Error('Aborted'))
  }
  return new Promise<void>((resolve, reject) => {
    const onAbort = () => {
      clearTimeout(timer)
      reject(signal?.reason instanceof Error ? signal.reason : new Error('Aborted'))
    }
    const timer = setTimeout(() => {
      signal?.removeEventListener('abort', onAbort)
      resolve()
    }, ms)
    signal?.addEventListener('abort', onAbort, { once: true })
  })
}
