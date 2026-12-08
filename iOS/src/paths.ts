import { existsSync } from 'fs'
import { join } from 'path'
import { homedir } from 'os'

// Primary runtime directory for the AgentController iOS backend.
export const RUNTIME_HOME = join(homedir(), '.agentcontroller', 'ios')

export function runtimeRoots(): string[] {
  return [RUNTIME_HOME]
}

// Resolve a path under the runtime root if it exists, else null.
export function resolveRuntimeFile(...segments: string[]): string | null {
  for (const root of runtimeRoots()) {
    const candidate = join(root, ...segments)
    if (existsSync(candidate)) return candidate
  }
  return null
}
