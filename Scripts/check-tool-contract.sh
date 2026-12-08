#!/bin/bash
# Verifies the cross-platform MCP tool contract against contracts/desktop-tools.json.
#
# Checks:
#   1. contracts/desktop-tools.json is valid and matches macOS, Windows, and Linux tool names.
#   2. docs/TOOLS.md matches `python3 Scripts/generate-tools-doc.py --check`.
#   3. Linux Python registry passes full schema + annotation parity against contracts/desktop-tools.json.
#   4. Windows and Linux unsupported tool sets match contracts/desktop-tools.json and README docs.
#   5. iOS tool registrations across iOS/src/**/*.ts match iOS/README.md.
#   6. Prose tool counts match real registry counts.
#   7. SwiftPM product names are unique case-insensitively.
#
# Usage: ./Scripts/check-tool-contract.sh

set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

FAILED=0
fail() { printf '\033[1;31mFAIL:\033[0m %s\n' "$*" >&2; FAILED=1; }
ok()   { printf '\033[1;32mok:\033[0m   %s\n' "$*"; }
note() { printf '       %s\n' "$*" >&2; }

CONTRACT="contracts/desktop-tools.json"
if [ ! -f "$CONTRACT" ]; then
    fail "missing canonical contract at $CONTRACT"
    exit 1
fi

python3 - "$CONTRACT" "$WORK/contract" "$WORK/win_unsup_contract" "$WORK/lin_unsup_contract" <<'PY' || fail "invalid JSON in $CONTRACT"
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
names = sorted(t["name"] for t in data["tools"])
if len(names) != len(set(names)):
    raise SystemExit("duplicate tool names in contract")
open(sys.argv[2], "w").write("\n".join(names) + "\n")
open(sys.argv[3], "w").write("\n".join(sorted(data["summary"]["windowsUnsupported"])) + "\n")
open(sys.argv[4], "w").write("\n".join(sorted(data["summary"]["linuxUnsupported"])) + "\n")
PY

# --- Extract tool registrations across all four backends --------------------
python3 - "$WORK/macos" "$WORK/windows" "$WORK/linux" "$WORK/ios" <<'PY'
import glob, os, re, sys

def write_names(path, names):
    with open(path, "w", encoding="utf-8") as f:
        if names:
            f.write("\n".join(sorted(names)) + "\n")

macos = set()
for p in glob.glob("Sources/MCPTools/**/*.swift", recursive=True):
    text = open(p, encoding="utf-8").read()
    for m in re.finditer(r'\bname\s*:\s*"([a-z_]+)"', text):
        macos.add(m.group(1))
write_names(sys.argv[1], macos)

windows = set()
for p in glob.glob("Windows/**/*.cs", recursive=True):
    text = open(p, encoding="utf-8").read()
    for m in re.finditer(r'\bRegister\(\s*"([a-z_]+)"', text):
        windows.add(m.group(1))
write_names(sys.argv[2], windows)

sys.path.insert(0, os.path.abspath("Linux/src"))
from agentcontroller_linux.registry import ToolRegistry
linux = set(ToolRegistry().names())
write_names(sys.argv[3], linux)

ios = set()
for p in glob.glob("iOS/src/**/*.ts", recursive=True):
    text = open(p, encoding="utf-8").read()
    for m in re.finditer(r"registerTool\(\s*['\"]([a-z_]+)['\"]", text):
        ios.add(m.group(1))
    for m in re.finditer(r"\.tool\(\s*['\"]([a-z_]+)['\"]", text):
        ios.add(m.group(1))
write_names(sys.argv[4], ios)
PY

{ grep -oE '^\| `[a-z_]+`' iOS/README.md 2>/dev/null || true; } \
    | grep -oE '[a-z_]+' | sort -u > "$WORK/ios_docs"

CONTRACT_N=$(wc -l < "$WORK/contract" | tr -d ' ')
MACOS_N=$(wc -l < "$WORK/macos" | tr -d ' ')
WINDOWS_N=$(wc -l < "$WORK/windows" | tr -d ' ')
LINUX_N=$(wc -l < "$WORK/linux" | tr -d ' ')
IOS_N=$(wc -l < "$WORK/ios" | tr -d ' ')
IOS_DOCS_N=$(wc -l < "$WORK/ios_docs" | tr -d ' ')

[ "$CONTRACT_N" -gt 0 ] || fail "extracted 0 tools from $CONTRACT"
[ "$MACOS_N" -gt 0 ]    || fail "extracted 0 tools from Sources/MCPTools"
[ "$WINDOWS_N" -gt 0 ]  || fail "extracted 0 tools from Windows/"
[ "$LINUX_N" -gt 0 ]    || fail "extracted 0 tools from Linux/src/"
[ "$IOS_N" -gt 0 ]      || fail "extracted 0 tools from iOS/src/"
[ "$IOS_DOCS_N" -gt 0 ] || fail "extracted 0 tools from iOS/README.md"

if [ "$FAILED" != 0 ]; then
    printf '\n\033[1;31mTool contract check could not run.\033[0m\n' >&2
    exit 1
fi

# --- Registries must match contracts/desktop-tools.json exactly -------------
if diff -q "$WORK/contract" "$WORK/macos" >/dev/null 2>&1 \
   && diff -q "$WORK/contract" "$WORK/windows" >/dev/null 2>&1 \
   && diff -q "$WORK/contract" "$WORK/linux" >/dev/null 2>&1; then
    ok "all three desktop backends match contracts/desktop-tools.json ($CONTRACT_N tools)"
else
    fail "desktop tool registries diverge from $CONTRACT"
    comm -23 "$WORK/contract" "$WORK/macos"   | while read -r t; do note "missing on macOS: $t"; done
    comm -13 "$WORK/contract" "$WORK/macos"   | while read -r t; do note "extra on macOS: $t"; done
    comm -23 "$WORK/contract" "$WORK/windows" | while read -r t; do note "missing on Windows: $t"; done
    comm -13 "$WORK/contract" "$WORK/windows" | while read -r t; do note "extra on Windows: $t"; done
    comm -23 "$WORK/contract" "$WORK/linux"   | while read -r t; do note "missing on Linux: $t"; done
    comm -13 "$WORK/contract" "$WORK/linux"   | while read -r t; do note "extra on Linux: $t"; done
fi

# --- Deep schema + annotation parity check on Linux Python registry ---------
if PYTHONPATH=Linux/src python3 -m unittest discover -s Linux/tests -p 'test_registry.py' >/dev/null 2>&1; then
    ok "Linux registry passes deep JSON schema and annotation parity against $CONTRACT"
else
    fail "Linux registry failed deep schema parity test (run: PYTHONPATH=Linux/src python3 -m unittest Linux/tests/test_registry.py)"
fi

# --- docs/TOOLS.md must match generated output byte-for-byte ----------------
if python3 Scripts/generate-tools-doc.py --check >/dev/null 2>&1; then
    ok "docs/TOOLS.md matches generated output from $CONTRACT ($CONTRACT_N tools)"
else
    fail "docs/TOOLS.md is out of sync with $CONTRACT (run: python3 Scripts/generate-tools-doc.py)"
fi

# --- iOS registry must match iOS/README.md ----------------------------------
if diff -q "$WORK/ios" "$WORK/ios_docs" >/dev/null 2>&1; then
    ok "iOS/README.md documents all $IOS_N iOS tools and no others"
else
    fail "iOS/README.md tool table is out of sync with iOS/src/"
    comm -23 "$WORK/ios" "$WORK/ios_docs" | while read -r t; do note "registered on iOS but undocumented: $t"; done
    comm -13 "$WORK/ios" "$WORK/ios_docs" | while read -r t; do note "documented in iOS/README.md but unregistered: $t"; done
fi

# --- Prose tool counts must match reality -----------------------------------
changelog_current() {
    awk '/^## \[[0-9]/ { seen++ } seen < 2 { print }' CHANGELOG.md
}

COUNT_DRIFT=0
for doc in README.md Windows/README.md Linux/README.md iOS/README.md CHANGELOG.md docs/TOOLS.md NOTICE; do
    [ -f "$doc" ] || continue
    if [ "$doc" = "CHANGELOG.md" ]; then
        changelog_current > "$WORK/changelog-current"
        source_text="$WORK/changelog-current"
    else
        source_text="$doc"
    fi
    claims=$({ grep -ohE '(^|[^A-Za-z0-9_])[0-9]+\*?\*?[[:space:]-]+(MCP[[:space:]]+)?tools?\b' "$source_text" || true; } \
                | grep -oE '[0-9]+' | sort -u)
    for claimed in $claims; do
        if [ "$claimed" != "$CONTRACT_N" ] && [ "$claimed" != "$IOS_N" ]; then
            fail "$doc claims $claimed tools, registries have $CONTRACT_N (desktop) and $IOS_N (iOS)"
            COUNT_DRIFT=1
        fi
    done
done
[ "$COUNT_DRIFT" = 0 ] && ok "every tool-count claim in the docs matches a registry ($CONTRACT_N desktop, $IOS_N iOS)"

# --- Native-vs-unsupported split (Windows and Linux) ------------------------
check_unsupported() {
    local label="$1"
    local root="$2"
    local needle="$3"
    local extract_files="$4"
    local total="$5"
    local expected_file="$6"

    local unsupported_n
    unsupported_n=$({ grep -rhoF "$needle" "$root" || true; } | wc -l | tr -d ' ')
    local native_n=$((total - unsupported_n))

    if grep -qE "\b$native_n\b[^.]*nativ" README.md Windows/README.md Linux/README.md CHANGELOG.md docs/TOOLS.md 2>/dev/null; then
        ok "$label native count ($native_n native, $unsupported_n unsupported) matches the docs"
    else
        fail "$label has $native_n native tools and $unsupported_n unsupported, but no doc states $native_n"
    fi

    local names_file="$WORK/unsupported_$label"
    # shellcheck disable=SC2086
    awk '/registry\.[Rr]egister\(/ {
            line=$0
            if (match(line, /"[a-z_]+"/)) {
                name=substr(line, RSTART+1, RLENGTH-2)
            } else {
                getline nextline
                if (match(nextline, /"[a-z_]+"/)) {
                    name=substr(nextline, RSTART+1, RLENGTH-2)
                }
            }
         }
         /_ => ToolResult\.Error\(/ || /lambda _: ToolResult\.error\(/ {
            if (name != "") { print name; name="" }
         }' $extract_files 2>/dev/null | sort -u > "$names_file"

    if diff -q "$expected_file" "$names_file" >/dev/null 2>&1; then
        ok "$label unsupported set matches $CONTRACT ($unsupported_n tools)"
    else
        fail "$label unsupported set diverges from $CONTRACT"
        comm -23 "$expected_file" "$names_file" | while read -r t; do note "expected unsupported on $label: $t"; done
        comm -13 "$expected_file" "$names_file" | while read -r t; do note "unexpected unsupported on $label: $t"; done
    fi

    while read -r t; do
        [ -z "$t" ] && continue
        if grep -qF "$t" README.md 2>/dev/null; then
            ok "README names unsupported $label tool '$t'"
        else
            fail "'$t' is unsupported on $label but README.md never says so"
        fi
    done < "$names_file"
}

check_unsupported Windows Windows/ '_ => ToolResult.Error(' \
    "Windows/AgentController.Windows/Tools/*.cs" "$WINDOWS_N" "$WORK/win_unsup_contract"
check_unsupported Linux Linux/src/ 'lambda _: ToolResult.error(' \
    "Linux/src/agentcontroller_linux/tools/*.py" "$LINUX_N" "$WORK/lin_unsup_contract"

# --- SwiftPM product names must not collide case-insensitively --------------
{ grep -oE '\.(executable|library)\(name:[[:space:]]*"[^"]+"' Package.swift || true; } \
    | grep -oE '"[^"]+"' | tr -d '"' > "$WORK/products"
PRODUCTS_N=$(wc -l < "$WORK/products" | tr -d ' ')
if [ "$PRODUCTS_N" -eq 0 ]; then
    fail "extracted 0 products from Package.swift"
else
    COLLISIONS=$(tr '[:upper:]' '[:lower:]' < "$WORK/products" | sort | uniq -d)
    if [ -n "$COLLISIONS" ]; then
        fail "SwiftPM product names collide on a case-insensitive filesystem"
        for c in $COLLISIONS; do
            note "colliding (lowercased): $c"
        done
    else
        ok "all $PRODUCTS_N SwiftPM product names are unique case-insensitively"
    fi
fi

if [ "$FAILED" != 0 ]; then
    printf '\n\033[1;31mTool contract check failed.\033[0m\n' >&2
    exit 1
fi
printf '\n\033[1;32mTool contract intact: %s desktop tools on all three backends, %s iOS tools, docs in sync.\033[0m\n' "$CONTRACT_N" "$IOS_N"
