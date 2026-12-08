import type { UIElement } from './types.js'

const INTERACTIVE_TYPES = new Set([
  'Button', 'Link', 'TextField', 'SecureTextField', 'TextView',
  'SearchField', 'Switch', 'TabBar', 'Icon', 'Cell',
  'Slider', 'Toggle', 'Picker', 'SegmentedControl', 'Stepper',
  'MenuItem', 'MenuBarItem', 'Tab',
])

export function filterUnlabeledOther(elements: UIElement[]): UIElement[] {
  return elements.filter(el =>
    el.type !== 'Other' || Boolean(el.AXLabel || el.label || el.title || el.name)
  )
}

export function filterVisibleCoords(
  elements: UIElement[],
  screenWidth: number,
  screenHeight: number,
): UIElement[] {
  return elements.filter(el => {
    const f = el.frame
    if (!f) return false
    const cx = f.x + f.width / 2
    const cy = f.y + f.height / 2
    return cx >= 0 && cx <= screenWidth && cy >= 0 && cy <= screenHeight
  })
}

export function filterInteractiveTypes(elements: UIElement[]): UIElement[] {
  return elements.filter(el => el.type && INTERACTIVE_TYPES.has(el.type))
}

export function dedup(elements: UIElement[]): UIElement[] {
  const seen = new Set<string>()
  return elements.filter(el => {
    const label = el.AXLabel ?? el.label ?? el.title ?? ''
    const f = el.frame
    const key = `${el.type}|${label}|${f?.x},${f?.y},${f?.width},${f?.height}`
    if (seen.has(key)) return false
    seen.add(key)
    return true
  })
}

function escapeRegex(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}

function elementMatchesQuery(el: UIElement, re: RegExp): boolean {
  const fields = [el.AXLabel, el.label, el.title, el.name, el.AXValue, el.value]
  for (const f of fields) {
    if (f && re.test(f as string)) return true
  }
  return false
}

function grepElements(elements: UIElement[], query: string): UIElement[] {
  const re = new RegExp(escapeRegex(query), 'i')
  return elements.filter(el => elementMatchesQuery(el, re))
}

export interface ScanResult {
  elements: UIElement[]
  warning?: string
}

export function applyScanUiFilters(
  rawElements: UIElement[],
  screenWidth: number,
  screenHeight: number,
  query?: string,
): ScanResult {
  const base = dedup(filterUnlabeledOther(rawElements))
  const visible = filterVisibleCoords(base, screenWidth, screenHeight)
  const interactive = filterInteractiveTypes(base)
  const visibleInteractive = filterInteractiveTypes(visible)

  if (!query) {
    return { elements: visibleInteractive }
  }

  const p1 = grepElements(visibleInteractive, query)
  if (p1.length > 0) return { elements: p1 }

  const p2 = grepElements(interactive, query)
  if (p2.length > 0) {
    return {
      elements: p2,
      warning: `Matched ${p2.length} interactive element(s) but they may be off-screen. Scroll to bring them into view.`,
    }
  }

  const p3 = grepElements(visible, query)
  if (p3.length > 0) {
    const hasOversizedContainer = p3.some(el => {
      if (el.type !== 'Other') return false
      const f = el.frame
      if (!f) return false
      return f.width > screenWidth * 0.8 && f.height > screenHeight * 0.4
    })
    return {
      elements: p3,
      warning: hasOversizedContainer
        ? `Matched element(s) contain "${query}" in their label but are large container elements. The exact tap target is somewhere within that frame; use coordinate guessing or describe_point to narrow it down.`
        : undefined,
    }
  }

  const p4 = grepElements(base, query)
  if (p4.length > 0) {
    return {
      elements: p4,
      warning: `No visible interactive match. Found ${p4.length} element(s) matching "${query}" (may be off-screen or non-interactive).`,
    }
  }

  return {
    elements: visibleInteractive,
    warning: `No elements matching "${query}" found. Returning all ${visibleInteractive.length} visible interactive elements instead.`,
  }
}

// Visible elements matching a query — the predicate wait_for_element polls.
// Containers and chrome that also carry the queried text (a NavigationBar is
// titled after the screen it heads) must rank below genuinely tappable
// elements, or tap_element taps the chrome instead of the row.
const LOW_PRIORITY_MATCH_TYPES = new Set([
  'NavigationBar', 'TabBar', 'ToolBar', 'StatusBar', 'Window', 'Application',
  'Group', 'ScrollView', 'Table', 'CollectionView', 'Other',
])

export function queryVisibleMatches(
  rawElements: UIElement[],
  screenWidth: number,
  screenHeight: number,
  query: string,
  role?: string,
): UIElement[] {
  const visible = filterVisibleCoords(dedup(filterUnlabeledOther(rawElements)), screenWidth, screenHeight)
  let matches = grepElements(visible, query)
  if (role) {
    const normalizedRole = role.trim().toLowerCase().replace(/^xcuielementtype/, '')
    matches = matches.filter(el => String(el.type ?? '').toLowerCase() === normalizedRole)
  }
  return [...matches].sort((a, b) => {
    const aLow = LOW_PRIORITY_MATCH_TYPES.has(String(a.type ?? '')) ? 1 : 0
    const bLow = LOW_PRIORITY_MATCH_TYPES.has(String(b.type ?? '')) ? 1 : 0
    return aLow - bLow
  })
}

export function applyDescribeScreenFilters(
  rawElements: UIElement[],
  screenWidth: number,
  screenHeight: number,
): UIElement[] {
  return filterVisibleCoords(filterUnlabeledOther(rawElements), screenWidth, screenHeight)
}

function meaningful(v: unknown): v is string {
  return typeof v === 'string' && v.trim() !== ''
}

// Tool-output shape for elements. Raw idb elements carry fields that either
// duplicate one another (AXFrame/role/role_description mirror frame and type)
// or are always-noise (pid, content_required, nulls); every scan the agent
// reads pays for those tokens. Emit one compact shape for both transports:
// label/value/title/id are deduplicated, frames are integer points, and
// enabled/visible appear only in the non-default (false) case.
export function compactElements(elements: UIElement[]): Record<string, unknown>[] {
  return elements.map(el => {
    const e = el as Record<string, unknown>
    const out: Record<string, unknown> = {}
    if (meaningful(e.type)) out.type = e.type
    const label = meaningful(e.AXLabel) ? e.AXLabel : meaningful(e.label) ? e.label : null
    if (label !== null) out.label = label
    const value = meaningful(e.AXValue) ? e.AXValue : meaningful(e.value) ? e.value : null
    if (value !== null) out.value = value
    if (meaningful(e.title) && e.title !== label) out.title = e.title
    if (meaningful(e.name) && e.name !== label && e.name !== e.title) out.name = e.name
    if (meaningful(e.AXUniqueId) && e.AXUniqueId !== label) out.id = e.AXUniqueId
    const f = e.frame as { x?: number; y?: number; width?: number; height?: number } | undefined
    if (f) {
      out.frame = {
        x: Math.round(f.x ?? 0),
        y: Math.round(f.y ?? 0),
        width: Math.round(f.width ?? 0),
        height: Math.round(f.height ?? 0),
      }
    }
    if (e.enabled === false) out.enabled = false
    if (e.visible === false) out.visible = false
    if (meaningful(e.help)) out.help = e.help
    if (Array.isArray(e.custom_actions) && e.custom_actions.length > 0) out.actions = e.custom_actions
    return out
  })
}
