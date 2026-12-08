#!/bin/bash
# Day-1 Architectural Entropy Guardrails (ADR-001).
#
# Enforces structural invariants so eliminated entropy cannot creep back:
#   - SwiftPM module DAG: no AccessibilityEngine -> MCPServer inversion,
#     no phantom ScreenCapture -> AccessibilityEngine dep, leaf CoreJSON.
#   - No forbidden cross-layer imports in Sources/AccessibilityEngine or Sources/ScreenCapture.
#   - Retired legacy files stay deleted (Scripts/agentcontroller-mcp-bridge.sh,
#     Sources/App/PermissionsView.swift).
#   - Single canonical focus-guard.py (no duplicated hook copies) and self-test passes.
#   - Valid contracts/desktop-tools.json and zero broken legacy script paths.
#
# Usage: ./Scripts/arch-guardrails.sh

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

FAILED=0
fail() { printf '\033[1;31mFAIL:\033[0m %s\n' "$*" >&2; FAILED=1; }
ok()   { printf '\033[1;32mok:\033[0m   %s\n' "$*"; }

# 1. Validate contracts/desktop-tools.json
if python3 - <<'PY'
import json
d = json.load(open("contracts/desktop-tools.json", encoding="utf-8"))
assert d["version"] == "4.0.0", f"expected 4.0.0, got {d['version']}"
names = [t["name"] for t in d["tools"]]
assert len(names) == 52 and len(set(names)) == 52, f"expected 52 unique tools, got {len(names)}"
PY
then
    ok "contracts/desktop-tools.json valid (v4.0.0, 52 unique tools)"
else
    fail "contracts/desktop-tools.json validation failed"
fi

# 2. Enforce Package.swift module DAG
if python3 - <<'PY'
import re, sys

text = open("Package.swift", encoding="utf-8").read()

def target_deps(name: str) -> list[str]:
    pattern = rf'\.(?:target|executableTarget|testTarget)\(\s*name:\s*"{re.escape(name)}"(.*?)\n\s*\)'
    m = re.search(pattern, text, re.S)
    if not m:
        raise SystemExit(f"target {name} not found in Package.swift")
    block = m.group(1)
    dm = re.search(r'dependencies:\s*\[(.*?)\]', block, re.S)
    if not dm:
        return []
    return re.findall(r'"([^"]+)"', dm.group(1))

core_deps = target_deps("CoreJSON")
ax_deps = target_deps("AccessibilityEngine")
sc_deps = target_deps("ScreenCapture")

errors = []
if core_deps:
    errors.append(f"CoreJSON must be a leaf target with 0 internal deps, found {core_deps}")
if "MCPServer" in ax_deps:
    errors.append(f"AccessibilityEngine must not depend on MCPServer (layer inversion), found {ax_deps}")
if "AccessibilityEngine" in sc_deps or "MCPServer" in sc_deps:
    errors.append(f"ScreenCapture must not depend on AccessibilityEngine or MCPServer, found {sc_deps}")

if errors:
    for e in errors:
        print(e, file=sys.stderr)
    raise SystemExit(1)
PY
then
    ok "Package.swift module DAG clean (CoreJSON leaf, no AccessibilityEngine->MCPServer or ScreenCapture->AccessibilityEngine)"
else
    fail "Package.swift module DAG violation"
fi

# 3. Enforce Swift import boundaries
if grep -rnE '^\s*(@_exported\s+)?import\s+MCPServer\b' Sources/AccessibilityEngine/ >/dev/null 2>&1; then
    fail "Sources/AccessibilityEngine/ imports MCPServer"
else
    ok "Sources/AccessibilityEngine/ has zero MCPServer imports"
fi

if grep -rnE '^\s*(@_exported\s+)?import\s+(AccessibilityEngine|MCPServer)\b' Sources/ScreenCapture/ >/dev/null 2>&1; then
    fail "Sources/ScreenCapture/ imports AccessibilityEngine or MCPServer"
else
    ok "Sources/ScreenCapture/ has zero AccessibilityEngine/MCPServer imports"
fi

# 4. Retired legacy files must stay deleted
for retired in Scripts/agentcontroller-mcp-bridge.sh Sources/App/PermissionsView.swift; do
    if [ -e "$retired" ]; then
        fail "retired legacy file still exists: $retired"
    else
        ok "retired file absent: $retired"
    fi
done

# 5. Single canonical focus-guard.py + passing self-test
HOOK_COUNT=$(find Integrations -name 'focus-guard.py' | wc -l | tr -d ' ')
if [ "$HOOK_COUNT" -ne 1 ]; then
    fail "expected exactly 1 canonical focus-guard.py under Integrations/, found $HOOK_COUNT"
else
    ok "single canonical focus-guard.py under Integrations/"
fi

if python3 -I Integrations/claude/hooks/focus-guard.py --self-test >/dev/null 2>&1; then
    ok "focus-guard.py --self-test passed"
else
    fail "focus-guard.py --self-test failed"
fi

# 6. No stale broken script references
if grep -rnF 'Scripts/install-claude-autonomy.sh' Sources/ Integrations/ Scripts/ docs/ README.md 2>/dev/null | grep -v 'arch-guardrails.sh' >/dev/null; then
    fail "stale reference to deleted Scripts/install-claude-autonomy.sh found"
else
    ok "no stale Scripts/install-claude-autonomy.sh references"
fi

if [ "$FAILED" != 0 ]; then
    printf '\n\033[1;31mArchitecture guardrails failed.\033[0m\n' >&2
    exit 1
fi
printf '\n\033[1;32mAll Day-1 architecture guardrails passed.\033[0m\n'
