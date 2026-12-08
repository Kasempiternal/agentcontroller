# AgentController x Antigravity

First-class Antigravity integration mirroring `Integrations/claude/`.

## Install or verify

```bash
~/.agentcontroller/bin/agentcontroller install-antigravity
~/.agentcontroller/bin/agentcontroller install-antigravity --check
~/.agentcontroller/bin/agentcontroller install-antigravity --uninstall
```

Or from a source checkout:

```bash
bash Integrations/antigravity/install.sh
bash Integrations/antigravity/install.sh --check
bash Integrations/antigravity/install.sh --uninstall
```

What it configures:
- Registers `agentcontroller` (`~/.agentcontroller/bin/agentcontroller mcp`) and `agentcontroller-ios` (`node ~/.agentcontroller/ios-server/dist/cli.js`) with `"disabled": false` in `~/.gemini/config/mcp_config.json`, preserving all existing servers.
- Installs the managed v4 autonomy rule at `~/.gemini/config/rules/agentcontroller-autonomy.md`.
- Wires the single canonical `Integrations/claude/hooks/focus-guard.py` hook (handling both Claude Code `Bash` and Antigravity `run_command` payloads) into `~/.gemini/config/hooks.json` under the `agentcontroller-focus-guard` group, preserving existing hook groups.
