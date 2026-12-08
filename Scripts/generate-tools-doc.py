#!/usr/bin/env python3
"""Generate docs/TOOLS.md deterministically from contracts/desktop-tools.json.

Usage:
  python3 Scripts/generate-tools-doc.py           # write docs/TOOLS.md
  python3 Scripts/generate-tools-doc.py --check   # exit 0 if docs/TOOLS.md is in sync, 1 otherwise
"""

from __future__ import annotations

import argparse
import json
import sys
from collections import defaultdict
from pathlib import Path
from typing import Any

CATEGORY_ORDER = [
    "App control",
    "Browser tabs",
    "Snapshot",
    "Inspection",
    "Assertions",
    "Text",
    "Input",
    "Windows",
    "Screenshots & video",
    "Menus",
    "Clipboard",
    "Flows",
    "System",
    "Routing",
]


def _fmt_type(prop: dict[str, Any]) -> str:
    t = str(prop.get("type", "any"))
    if t == "array" and isinstance(prop.get("items"), dict):
        t = f"array<{prop['items'].get('type', 'any')}>"
    if "enum" in prop and isinstance(prop["enum"], list):
        vals = " | ".join(f"`{v}`" for v in prop["enum"])
        t = f"{t} ({vals})"
    return t


def _fmt_default(prop: dict[str, Any]) -> str:
    if "default" not in prop:
        return "-"
    val = prop["default"]
    if isinstance(val, bool):
        return f"`{'true' if val else 'false'}`"
    if isinstance(val, str):
        return f"`{val}`"
    return f"`{val}`"


def _escape_cell(text: str) -> str:
    return text.replace("|", "\\|").replace("\n", " ").strip()


def render_markdown(contract: dict[str, Any]) -> str:
    version = contract.get("version", "4.0.0")
    tools: list[dict[str, Any]] = sorted(contract["tools"], key=lambda t: t["name"])
    summary = contract["summary"]

    by_category: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for tool in tools:
        by_category[tool.get("category", "Other")].append(tool)

    ordered_cats = [c for c in CATEGORY_ORDER if c in by_category]
    for c in sorted(by_category):
        if c not in ordered_cats:
            ordered_cats.append(c)

    lines: list[str] = [
        "# Tool Reference",
        "",
        f"Generated from `contracts/desktop-tools.json` (v{version}). Do not edit by hand; run `python3 Scripts/generate-tools-doc.py`.",
        "",
        f"Desktop contract: **{summary['desktopToolCount']} tools** ({summary['readOnlyCount']} read-only, {summary['destructiveCount']} destructive). "
        f"macOS implements all {summary['macosNativeCount']} natively; Windows and Linux implement {summary['windowsNativeCount']} natively and return explicit unsupported errors for "
        + ", ".join(f"`{t}`" for t in summary["windowsUnsupported"])
        + ".",
        "",
        "## Cross-platform v4 conventions",
        "",
        "- **Target identification:** Every app-targeting tool accepts `app` (bundle ID, app name, decimal PID string, URL, or simulator UDID) or numeric `pid`. When `elementId` is supplied, the target app is resolved automatically from the handle registry.",
        "- **Timeouts:** All timeout parameters (`timeout`, `pollInterval`) are in **seconds** across macOS, Windows, and Linux.",
        "- **WebKit target (`browser:\"webkit\"`):** Off-screen WebKit view inside AgentController on macOS (no window, no Space, no focus). Supports `profile`, `page`, `width`, `height`, `deviceScaleFactor`, `colorScheme`, `allowFile`, `settleMs`, and `reload`.",
        "- **Screenshots:** Default `format:\"jpeg\"`, `maxLongestSide:1280`, `quality:0.75`. Pass `outputPath` to write directly to disk without inline base64, and `fullPage:true` on `screenshot_window` for full scrollable WebKit/CDP documents.",
        "",
        "## Index",
        "",
        "| Category | Tools |",
        "|---|---|",
    ]

    for cat in ordered_cats:
        tool_links = " · ".join(f"[`{t['name']}`](#{t['name']})" for t in by_category[cat])
        lines.append(f"| {cat} | {tool_links} |")

    lines.append("")

    for cat in ordered_cats:
        lines.append(f"## {cat}")
        lines.append("")
        for tool in by_category[cat]:
            name = tool["name"]
            desc = tool["description"].strip()
            ann = tool.get("annotations", {})
            badges = []
            if ann.get("readOnlyHint"):
                badges.append("read-only")
            if ann.get("destructiveHint"):
                badges.append("destructive")
            platforms = tool.get("platforms", {})
            plat_str = ", ".join(
                f"{p}" if ok else f"{p} (unsupported stub)"
                for p, ok in (("macOS", platforms.get("macos", True)), ("Windows", platforms.get("windows", True)), ("Linux", platforms.get("linux", True)))
            )
            backends = ", ".join(f"`{b}`" for b in tool.get("backends", []))

            lines.append(f"### `{name}`")
            lines.append("")
            lines.append(desc)
            lines.append("")
            meta_parts = [f"**Platforms:** {plat_str}"]
            if backends:
                meta_parts.append(f"**Backends:** {backends}")
            if badges:
                meta_parts.append(f"**Annotations:** {', '.join(badges)}")
            lines.append(" | ".join(meta_parts))
            lines.append("")

            schema = tool.get("inputSchema", {})
            props: dict[str, Any] = schema.get("properties", {})
            req = set(schema.get("required", []))
            if props:
                lines.append("| Parameter | Type | Required | Default | Description |")
                lines.append("|---|---|---|---|---|")
                for pname in sorted(props):
                    pdef = props[pname]
                    pdesc = _escape_cell(str(pdef.get("description", "")))
                    lines.append(
                        f"| `{pname}` | {_escape_cell(_fmt_type(pdef))} | {'yes' if pname in req else 'no'} | {_fmt_default(pdef)} | {pdesc} |"
                    )
                lines.append("")
            else:
                lines.append("*No parameters.*")
                lines.append("")

            returns = tool.get("returns")
            if returns:
                lines.append(f"**Returns:** `{returns}`")
                lines.append("")

    return "\n".join(lines).rstrip() + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Generate docs/TOOLS.md from contracts/desktop-tools.json.")
    parser.add_argument("--check", action="store_true", help="Exit 1 if docs/TOOLS.md is out of date.")
    args = parser.parse_args(argv)

    repo_root = Path(__file__).resolve().parent.parent
    contract_path = repo_root / "contracts" / "desktop-tools.json"
    out_path = repo_root / "docs" / "TOOLS.md"

    contract = json.loads(contract_path.read_text(encoding="utf-8"))
    rendered = render_markdown(contract)

    if args.check:
        current = out_path.read_text(encoding="utf-8") if out_path.is_file() else ""
        if current != rendered:
            print("FAIL: docs/TOOLS.md is out of sync with contracts/desktop-tools.json. Run: python3 Scripts/generate-tools-doc.py", file=sys.stderr)
            return 1
        print(f"ok:   docs/TOOLS.md matches contracts/desktop-tools.json ({len(contract['tools'])} tools)")
        return 0

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(rendered, encoding="utf-8")
    print(f"Generated {out_path} ({len(contract['tools'])} tools)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
