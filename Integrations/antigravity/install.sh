#!/bin/bash
# AgentController x Antigravity: registers both MCP servers in Antigravity's
# ~/.gemini/config/mcp_config.json, installs the managed autonomy rule, and wires
# the canonical focus-guard.py hook into ~/.gemini/config/hooks.json.
# Idempotent; every file modified is backed up first under ~/.agentcontroller/backups/.
#
#   install.sh             install or refresh everything
#   install.sh --check     report what is installed and working; changes nothing (exit 1 on a gap)
#   install.sh --uninstall remove the managed Antigravity rule and focus-guard hook entry
#
# Reuses the single canonical focus-guard.py at Integrations/claude/hooks/focus-guard.py
# (staged to ~/.agentcontroller/claude/focus-guard.py) with zero duplicated hook logic.

set -uo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
REPO_INTEGRATIONS="$(cd "$SRC/.." && pwd)"
AC="$HOME/.agentcontroller"
CLAUDE_KIT="$AC/claude"
BACKUPS="$AC/backups"
AGY_CONFIG_DIR="$HOME/.gemini/config"
MCP_CONFIG="$AGY_CONFIG_DIR/mcp_config.json"
RULES_DIR="$AGY_CONFIG_DIR/rules"
RULE_DEST="$RULES_DIR/agentcontroller-autonomy.md"
HOOKS_JSON="$AGY_CONFIG_DIR/hooks.json"
CLI="$AC/bin/agentcontroller"
IOS_CLI="$AC/ios-server/dist/cli.js"
HOOK_CMD='/bin/sh -c '"'"'f="$HOME/.agentcontroller/claude/focus-guard.py"; if [ -f "$f" ]; then python3 "$f"; else printf "{\"decision\":\"allow\"}\n"; fi; exit 0'"'"''
MODE="${1:-install}"

ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$*"; GAPS=$((GAPS + 1)); }
info() { printf '  · %s\n' "$*"; }
GAPS=0

backup() { # $1 = file
    [ -f "$1" ] || return 0
    mkdir -p "$BACKUPS"
    cp -p "$1" "$BACKUPS/$(basename "$1").$(date +%Y%m%d-%H%M%S)-$$.bak"
}

canonical_hook() {
    if [ -f "$REPO_INTEGRATIONS/claude/hooks/focus-guard.py" ]; then
        echo "$REPO_INTEGRATIONS/claude/hooks/focus-guard.py"
    elif [ -f "$REPO_INTEGRATIONS/claude/focus-guard.py" ]; then
        echo "$REPO_INTEGRATIONS/claude/focus-guard.py"
    else
        echo "$CLAUDE_KIT/focus-guard.py"
    fi
}

sync_hook() {
    local src_hook
    src_hook="$(canonical_hook)"
    [ -f "$src_hook" ] || return 1
    mkdir -p "$CLAUDE_KIT"
    if [ "$src_hook" != "$CLAUDE_KIT/focus-guard.py" ]; then
        cp "$src_hook" "$CLAUDE_KIT/.focus-guard.py.$$.tmp"
        chmod 700 "$CLAUDE_KIT/.focus-guard.py.$$.tmp"
        mv -f "$CLAUDE_KIT/.focus-guard.py.$$.tmp" "$CLAUDE_KIT/focus-guard.py"
    fi
    chmod 700 "$CLAUDE_KIT"
}

mcp_tool() { # $1 = install|check
    python3 -I - "$1" "$MCP_CONFIG" "$CLI" "$IOS_CLI" <<'PY'
import json, os, shutil, sys, tempfile

mode, target, cli, ios_cli = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

def load_dict(path):
    if not os.path.exists(path):
        return {}
    try:
        with open(path, encoding="utf-8") as f:
            raw = f.read()
        if not raw.strip():
            return {}
        parsed = json.loads(raw)
    except Exception as exc:
        print(f"invalid JSON in {path}: {exc}", file=sys.stderr)
        sys.exit(1)
    if not isinstance(parsed, dict):
        print(f"expected JSON object in {path}", file=sys.stderr)
        sys.exit(1)
    return parsed

def write_atomic(path, payload):
    parent = os.path.dirname(path) or "."
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".ac-mcp-", suffix=".tmp", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(payload, f, indent=2)
            f.write("\n")
        if os.path.exists(path):
            shutil.copymode(path, tmp_path)
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise

data = load_dict(target)
servers = data.get("mcpServers")
if servers is None:
    servers = {}
    data["mcpServers"] = servers
elif not isinstance(servers, dict):
    print(f"expected 'mcpServers' object in {target}", file=sys.stderr)
    sys.exit(1)

def matches(entry, cmd, args):
    return (
        isinstance(entry, dict)
        and entry.get("command") == cmd
        and entry.get("args") == args
        and not entry.get("disabled", False)
    )

if mode == "check":
    ok_d = matches(servers.get("agentcontroller"), cli, ["mcp"])
    ok_i = matches(servers.get("agentcontroller-ios"), "node", [ios_cli]) if os.path.isfile(ios_cli) else False
    sys.exit(0 if (ok_d and ok_i) else 1)

changed = False
if not matches(servers.get("agentcontroller"), cli, ["mcp"]):
    entry = dict(servers.get("agentcontroller") or {}) if isinstance(servers.get("agentcontroller"), dict) else {}
    entry.update({"command": cli, "args": ["mcp"], "disabled": False})
    servers["agentcontroller"] = entry
    changed = True
if os.path.isfile(ios_cli) and not matches(servers.get("agentcontroller-ios"), "node", [ios_cli]):
    entry = dict(servers.get("agentcontroller-ios") or {}) if isinstance(servers.get("agentcontroller-ios"), dict) else {}
    entry.update({"command": "node", "args": [ios_cli], "disabled": False})
    servers["agentcontroller-ios"] = entry
    changed = True
if changed:
    write_atomic(target, data)
PY
}

hook_tool() { # $1 = install|remove|check
    python3 -I - "$1" "$HOOKS_JSON" "$HOOK_CMD" <<'PY'
import json, os, shutil, sys, tempfile

mode, target, command = sys.argv[1], sys.argv[2], sys.argv[3]
want = [{"matcher": "run_command", "hooks": [{"type": "command", "command": command, "timeout": 10}]}]

def load_dict(path):
    if not os.path.exists(path):
        return {}
    try:
        with open(path, encoding="utf-8") as f:
            raw = f.read()
        if not raw.strip():
            return {}
        parsed = json.loads(raw)
    except Exception as exc:
        print(f"invalid JSON in {path}: {exc}", file=sys.stderr)
        sys.exit(1)
    if not isinstance(parsed, dict):
        print(f"expected JSON object in {path}", file=sys.stderr)
        sys.exit(1)
    return parsed

def write_atomic(path, payload):
    parent = os.path.dirname(path) or "."
    os.makedirs(parent, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".ac-hooks-", suffix=".tmp", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(payload, f, indent=2)
            f.write("\n")
        if os.path.exists(path):
            shutil.copymode(path, tmp_path)
        os.replace(tmp_path, path)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise

data = load_dict(target)

if mode == "check":
    group = data.get("agentcontroller-focus-guard")
    ok_group = isinstance(group, dict) and group.get("PreToolUse") == want
    sys.exit(0 if ok_group else 1)

if mode == "remove":
    if "agentcontroller-focus-guard" in data:
        del data["agentcontroller-focus-guard"]
        write_atomic(target, data)
    sys.exit(0)

group = data.get("agentcontroller-focus-guard")
if not (isinstance(group, dict) and group.get("PreToolUse") == want):
    new_group = dict(group) if isinstance(group, dict) else {}
    new_group["PreToolUse"] = want
    data["agentcontroller-focus-guard"] = new_group
    write_atomic(target, data)
PY
}

case "$MODE" in
--check)
    echo "AgentController x Antigravity"
    if pgrep -f '/AgentController.app/Contents/MacOS/AgentController' >/dev/null; then ok "menu-bar app running"; else bad "menu-bar app not running (open -g -j /Applications/AgentController.app)"; fi
    if [ -x "$CLI" ] && "$CLI" mcp --check >/dev/null 2>&1; then ok "CLI + compiled bridge ($CLI)"; else bad "CLI missing or too old at $CLI"; fi
    if [ -x "$CLI" ] && "$CLI" status >/dev/null 2>&1; then ok "server answers on loopback"; else bad "server does not answer (agentcontroller status)"; fi
    if [ -f "$IOS_CLI" ]; then ok "iOS MCP server staged ($IOS_CLI)"; else bad "iOS MCP server missing at $IOS_CLI (launch app once or run build.sh)"; fi
    if mcp_tool check; then ok "MCP servers registered in $MCP_CONFIG"; else bad "MCP servers missing or outdated in $MCP_CONFIG"; fi
    if [ -f "$RULE_DEST" ] && cmp -s "$RULE_DEST" "$SRC/autonomy-rule.md"; then ok "autonomy rule at $RULE_DEST"; else bad "autonomy rule missing or outdated at $RULE_DEST"; fi
    if hook_tool check; then ok "focus-guard hook in $HOOKS_JSON"; else bad "focus-guard hook missing or outdated in $HOOKS_JSON"; fi
    if python3 -I "$(canonical_hook)" --self-test >/dev/null 2>&1; then ok "canonical focus-guard self-test"; else bad "canonical focus-guard self-test fails"; fi
    [ "$GAPS" -eq 0 ] && echo "All good." || echo "$GAPS gap(s). Fix with: $CLI install-antigravity"
    if [ "$GAPS" -eq 0 ]; then exit 0; else exit 1; fi
    ;;
--uninstall)
    echo "Removing AgentController Antigravity rule and focus-guard hook"
    if [ -f "$RULE_DEST" ]; then
        backup "$RULE_DEST"
        rm -f "$RULE_DEST" && ok "rule removed from $RULE_DEST"
    fi
    if hook_tool check >/dev/null 2>&1; then
        backup "$HOOKS_JSON"
    fi
    hook_tool remove && ok "focus-guard hook removed from $HOOKS_JSON"
    info "MCP registrations left in $MCP_CONFIG"
    exit 0
    ;;
install|--install)
    echo "Installing AgentController for Antigravity"
    if sync_hook; then ok "canonical focus-guard staged at $CLAUDE_KIT/focus-guard.py"; else bad "missing canonical focus-guard.py"; fi
    if [ ! -f "$IOS_CLI" ]; then
        info "iOS server not staged yet at $IOS_CLI (launch AgentController.app once or run build.sh)"
    fi
    if [ -x "$CLI" ] && "$CLI" mcp --check >/dev/null 2>&1; then
        if ! mcp_tool check >/dev/null 2>&1; then
            backup "$MCP_CONFIG"
            mcp_tool install && ok "MCP servers registered in $MCP_CONFIG" || bad "failed updating $MCP_CONFIG"
        else
            ok "MCP servers already current in $MCP_CONFIG"
        fi
    else
        bad "compiled bridge missing at $CLI: launch AgentController.app once or run build.sh, then rerun"
    fi
    mkdir -p "$RULES_DIR"
    if [ ! -f "$RULE_DEST" ] || ! cmp -s "$RULE_DEST" "$SRC/autonomy-rule.md"; then
        backup "$RULE_DEST"
        cp "$SRC/autonomy-rule.md" "$RULE_DEST" && ok "autonomy rule installed at $RULE_DEST"
    else
        ok "autonomy rule already current at $RULE_DEST"
    fi
    if ! hook_tool check >/dev/null 2>&1; then
        backup "$HOOKS_JSON"
        hook_tool install && ok "focus-guard hook (PreToolUse run_command) in $HOOKS_JSON" || bad "failed updating $HOOKS_JSON"
    else
        ok "focus-guard hook already current in $HOOKS_JSON"
    fi
    echo "Done. Restart Antigravity sessions to pick up updated MCP servers and hooks."
    [ "$GAPS" -eq 0 ] || exit 1
    ;;
*)
    echo "usage: install.sh [--check | --uninstall]" >&2
    exit 2
    ;;
esac
