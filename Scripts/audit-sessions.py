#!/usr/bin/env python3
"""Audit AgentController MCP usage, errors, latency, and escape hatches across agent session logs.

Scans local Claude Code (~/.claude/projects), Antigravity (~/.gemini/antigravity/brain),
and Codex (~/.codex/sessions) transcripts to measure error rates across release epochs
(v3.1.x vs v3.2-3.3.1 vs v4.0+), backend reliability, payload size, and retry storms.

Usage:
  python3 Scripts/audit-sessions.py
  python3 Scripts/audit-sessions.py --since 2026-11-16 --json-out /tmp/ac-audit.json
  python3 Scripts/audit-sessions.py --markdown-out /tmp/ac-audit.md
"""

from __future__ import annotations

import argparse
import json
import os
import re
import time
from collections import Counter, defaultdict
from datetime import datetime
from pathlib import Path
from typing import Any

ESCAPE_RE = re.compile(
    r"\b(screencapture|osascript|playwright|puppeteer|xcrun\s+simctl|cliclick|xdotool|chrome\s+--headless|google\s+chrome.*--screenshot)\b",
    re.I,
)
OPEN_FOCUS_RE = re.compile(r"(?:^|[;&|]\s*)open\s+(?!-[a-zA-Z]*g\b)", re.M)


def parse_iso(ts: Any) -> float | None:
    if not ts or not isinstance(ts, str):
        return None
    try:
        return datetime.fromisoformat(ts.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def parse_agy_latency(content: str) -> float | None:
    m1 = re.search(r"Created At:\s*([^\n]+)", content)
    m2 = re.search(r"Completed At:\s*([^\n]+)", content)
    if m1 and m2:
        t1 = parse_iso(m1.group(1).strip())
        t2 = parse_iso(m2.group(1).strip())
        if t1 is not None and t2 is not None and 0 <= t2 - t1 < 600:
            return round(t2 - t1, 3)
    return None


def get_epoch(ts_str: str | None) -> str:
    if not ts_str:
        return "unknown"
    day = ts_str[:10]
    if day < "2026-10-06":
        return "pre-3.0"
    if day < "2026-10-15":
        return "v3.0"
    if day < "2026-11-16":
        return "v3.1.x"
    if day < "2026-12-07":
        return "v3.2-3.3.1"
    return "v4.0+"


def classify_error(err_text: str) -> str:
    tl = (err_text or "").strip().lower()
    if not tl:
        return "empty_error"
    if "focus guard" in tl or "focus-guard" in tl or ("refusing" in tl and "foreground" in tl):
        return "focus_guard_blocked"
    if "not found or not running" in tl or "no running application" in tl or "app not found" in tl:
        return "app_not_found"
    if "missing required parameter" in tl or "unknown parameter" in tl or ("invalid" in tl and "argument" in tl):
        return "invalid_or_missing_param"
    if "stale" in tl or ("elementid" in tl and any(w in tl for w in ("expired", "invalid", "not found", "no longer", "retired"))):
        return "stale_or_missing_handle"
    if "timed out" in tl or "timeout" in tl or "deadline" in tl:
        return "timeout"
    if "no matching element" in tl or ("not found" in tl and any(w in tl for w in ("element", "match", "selector", "label"))):
        return "element_not_found"
    if any(k in tl for k in ("no window", "window not found", "no capturable", "backing", "minimized", "off-screen", "off screen", "inactive space", "full screen", "fullscreen")):
        return "window_or_space_unavailable"
    if "safari" in tl:
        return "safari_error"
    if "webkit" in tl:
        return "webkit_error"
    if any(k in tl for k in ("cdp", "chrome", "devtools", "websocket")):
        return "cdp_chrome_error"
    if any(k in tl for k in ("not running", "connection refused", "cannot reach", "bridge", "failed to connect")):
        return "bridge_or_server_unreachable"
    if any(k in tl for k in ("permission", "accessibility", "screen recording", "tcc")):
        return "permission_error"
    if any(k in tl for k in ("wda", "webdriveragent", "idb", "simulator", "devicectl", "udid", "no booted", "ax-scan")):
        return "ios_device_or_wda_idb_error"
    if "menu" in tl:
        return "menu_error"
    if "assert" in tl or "expected" in tl:
        return "assertion_failed"
    if "cancelled" in tl or "canceled" in tl:
        return "cancelled"
    if "consent" in tl or "run_app_code" in tl or "javascript exception" in tl:
        return "code_exec_or_js_error"
    return "other_error"


def check_param_misuse(tool_name: str, args_dict: Any, counter: Counter[str]) -> None:
    if not isinstance(args_dict, dict):
        return
    if "pid" in args_dict and tool_name != "launch_app":
        counter[f"{tool_name}:pid_param"] += 1
    if "element_id" in args_dict:
        counter[f"{tool_name}:snake_case_element_id"] += 1
    if "window_title" in args_dict:
        counter[f"{tool_name}:snake_case_window_title"] += 1
    if "foreground" in args_dict and args_dict.get("foreground") in (True, "true"):
        counter[f"{tool_name}:foreground_true"] += 1


def new_bucket() -> dict[str, Any]:
    return {
        "sessions_scanned": 0,
        "sessions_with_ac": 0,
        "calls_total": 0,
        "errors_total": 0,
        "by_server": Counter(),
        "by_tool": Counter(),
        "errors_by_tool": Counter(),
        "error_categories": Counter(),
        "by_epoch": Counter(),
        "errors_by_epoch": Counter(),
        "by_backend": Counter(),
        "errors_by_backend": Counter(),
        "param_patterns": Counter(),
        "latencies_by_tool": defaultdict(list),
        "image_bytes_by_tool": defaultdict(list),
        "escape_hatches": Counter(),
        "retry_storms": 0,
    }


def _backend_of(srv: str, inp: dict[str, Any]) -> str | None:
    if srv == "agentcontroller-ios":
        return "ios"
    br = str(inp.get("browser", "")).lower()
    app = str(inp.get("app", "")).lower()
    if br == "webkit" or app == "webkit":
        return "webkit"
    if br == "safari" or "safari" in app:
        return "safari"
    if br == "chrome" or "chrome" in app or inp.get("headless") is True:
        return "chrome_cdp"
    return "ax"


def scan_antigravity(root: Path, since: str | None, limit: int | None) -> dict[str, Any]:
    bucket = new_bucket()
    if not root.is_dir():
        return bucket
    for dirpath, _dirnames, filenames in os.walk(root):
        if "transcript.jsonl" not in filenames or ".system_generated/logs" not in dirpath:
            continue
        if limit is not None and bucket["sessions_scanned"] >= limit:
            break
        path = Path(dirpath) / "transcript.jsonl"
        bucket["sessions_scanned"] += 1
        try:
            raw = path.read_bytes()
        except OSError:
            continue
        if b"agentcontroller" not in raw:
            continue
        events: list[dict[str, Any]] = []
        for line in raw.decode("utf-8", errors="replace").splitlines():
            if not line.strip():
                continue
            try:
                events.append(json.loads(line))
            except json.JSONDecodeError:
                pass
        sess_calls = 0
        streak = 0
        escapes: Counter[str] = Counter()
        for idx, ev in enumerate(events):
            if ev.get("type") != "PLANNER_RESPONSE":
                continue
            ts = ev.get("created_at") or ""
            if since and ts[:10] and ts[:10] < since:
                continue
            tcs = ev.get("tool_calls") or []
            res_steps: list[dict[str, Any]] = []
            j = idx + 1
            while j < len(events) and len(res_steps) < len(tcs):
                if events[j].get("type") == "PLANNER_RESPONSE":
                    break
                if events[j].get("type") == "GENERIC":
                    res_steps.append(events[j])
                j += 1
            epoch = get_epoch(ts)
            for pos, tc in enumerate(tcs):
                tname = tc.get("name", "")
                raw_args = tc.get("args") or {}
                res_ev = res_steps[pos] if pos < len(res_steps) else None
                res_content = str(res_ev.get("content", "")) if res_ev else ""
                res_err = res_ev.get("error") if res_ev else None
                if tname == "call_mcp_tool":
                    srv = str(raw_args.get("ServerName", "")).strip('"')
                    if srv not in ("agentcontroller", "agentcontroller-ios"):
                        continue
                    tool = str(raw_args.get("ToolName", "")).strip('"')
                    args_dict: dict[str, Any] = {}
                    arg_val = raw_args.get("Arguments", "{}")
                    if isinstance(arg_val, str):
                        try:
                            parsed = json.loads(arg_val)
                            if isinstance(parsed, str):
                                parsed = json.loads(parsed)
                            if isinstance(parsed, dict):
                                args_dict = parsed
                        except json.JSONDecodeError:
                            pass
                    elif isinstance(arg_val, dict):
                        args_dict = arg_val
                    sess_calls += 1
                    key = f"{srv}:{tool}"
                    backend = _backend_of(srv, args_dict)
                    bucket["calls_total"] += 1
                    bucket["by_server"][srv] += 1
                    bucket["by_tool"][key] += 1
                    bucket["by_epoch"][epoch] += 1
                    if backend:
                        bucket["by_backend"][backend] += 1
                    check_param_misuse(tool, args_dict, bucket["param_patterns"])
                    lat = parse_agy_latency(res_content)
                    if lat is not None:
                        bucket["latencies_by_tool"][key].append(lat)
                    is_err = bool(res_err) or "Encountered error in step execution:" in res_content or '"isError":true' in res_content
                    if is_err:
                        bucket["errors_total"] += 1
                        bucket["errors_by_tool"][key] += 1
                        bucket["errors_by_epoch"][epoch] += 1
                        if backend:
                            bucket["errors_by_backend"][backend] += 1
                        bucket["error_categories"][classify_error(f"{res_err or ''} {res_content}")] += 1
                        streak += 1
                    else:
                        if streak >= 3:
                            bucket["retry_storms"] += 1
                        streak = 0
                elif tname == "run_command":
                    cmd = str(raw_args.get("CommandLine", ""))
                    for m in ESCAPE_RE.finditer(cmd):
                        escapes[m.group(1).lower().split()[0]] += 1
                    if OPEN_FOCUS_RE.search(cmd):
                        escapes["open_without_g"] += 1
        if sess_calls > 0:
            bucket["sessions_with_ac"] += 1
            bucket["escape_hatches"].update(escapes)
            if streak >= 3:
                bucket["retry_storms"] += 1
    return bucket


def scan_claude(root: Path, since: str | None, limit: int | None) -> dict[str, Any]:
    bucket = new_bucket()
    if not root.is_dir():
        return bucket
    for dirpath, _dirnames, filenames in os.walk(root):
        for fn in filenames:
            if not fn.endswith(".jsonl"):
                continue
            if limit is not None and bucket["sessions_scanned"] >= limit:
                return bucket
            path = Path(dirpath) / fn
            bucket["sessions_scanned"] += 1
            try:
                raw = path.read_bytes()
            except OSError:
                continue
            if b"mcp__agentcontroller" not in raw:
                continue
            pending: dict[str, tuple[str, str, dict[str, Any], str, float | None]] = {}
            sess_calls = 0
            streak = 0
            escapes: Counter[str] = Counter()
            for line in raw.decode("utf-8", errors="replace").splitlines():
                if not line.strip() or '"type":"api-request-' in line or '"type": "api-request-' in line:
                    continue
                try:
                    obj = json.loads(line)
                except json.JSONDecodeError:
                    continue
                otype = obj.get("type")
                ts = obj.get("timestamp") or ""
                if since and ts[:10] and ts[:10] < since:
                    continue
                ts_sec = parse_iso(ts)
                if otype == "assistant":
                    for block in obj.get("message", {}).get("content") or []:
                        if not isinstance(block, dict) or block.get("type") != "tool_use":
                            continue
                        tname = str(block.get("name", ""))
                        inp = block.get("input") if isinstance(block.get("input"), dict) else {}
                        if tname.startswith("mcp__agentcontroller"):
                            parts = tname.split("__")
                            srv = parts[1] if len(parts) > 2 else "agentcontroller"
                            tool = parts[2] if len(parts) > 2 else tname
                            pending[str(block.get("id", ""))] = (srv, tool, inp, get_epoch(ts), ts_sec)
                            sess_calls += 1
                            key = f"{srv}:{tool}"
                            backend = _backend_of(srv, inp)
                            bucket["calls_total"] += 1
                            bucket["by_server"][srv] += 1
                            bucket["by_tool"][key] += 1
                            bucket["by_epoch"][get_epoch(ts)] += 1
                            if backend:
                                bucket["by_backend"][backend] += 1
                            check_param_misuse(tool, inp, bucket["param_patterns"])
                        elif tname == "Bash":
                            cmd = str(inp.get("command", ""))
                            for m in ESCAPE_RE.finditer(cmd):
                                escapes[m.group(1).lower().split()[0]] += 1
                            if OPEN_FOCUS_RE.search(cmd):
                                escapes["open_without_g"] += 1
                elif otype == "user":
                    content = obj.get("message", {}).get("content")
                    if not isinstance(content, list):
                        continue
                    for block in content:
                        if not isinstance(block, dict) or block.get("type") != "tool_result":
                            continue
                        tid = str(block.get("tool_use_id", ""))
                        if tid not in pending:
                            continue
                        srv, tool, inp, epoch, started = pending.pop(tid)
                        key = f"{srv}:{tool}"
                        backend = _backend_of(srv, inp)
                        if started is not None and ts_sec is not None and 0 <= ts_sec - started < 600:
                            bucket["latencies_by_tool"][key].append(round(ts_sec - started, 3))
                        rc = block.get("content")
                        text_parts: list[str] = []
                        img_bytes = 0
                        if isinstance(rc, str):
                            text_parts.append(rc)
                        elif isinstance(rc, list):
                            for item in rc:
                                if not isinstance(item, dict):
                                    continue
                                if item.get("type") == "text":
                                    text_parts.append(str(item.get("text", "")))
                                elif item.get("type") == "image":
                                    img_bytes += len(str((item.get("source") or {}).get("data", "")))
                        if img_bytes > 0:
                            bucket["image_bytes_by_tool"][key].append(img_bytes)
                        full_text = "\n".join(text_parts)
                        is_err = bool(block.get("is_error")) or '"isError":true' in full_text or full_text.startswith("Error:")
                        if is_err:
                            bucket["errors_total"] += 1
                            bucket["errors_by_tool"][key] += 1
                            bucket["errors_by_epoch"][epoch] += 1
                            if backend:
                                bucket["errors_by_backend"][backend] += 1
                            bucket["error_categories"][classify_error(full_text)] += 1
                            streak += 1
                        else:
                            if streak >= 3:
                                bucket["retry_storms"] += 1
                            streak = 0
            if sess_calls > 0:
                bucket["sessions_with_ac"] += 1
                bucket["escape_hatches"].update(escapes)
                if streak >= 3:
                    bucket["retry_storms"] += 1
    return bucket


def _pct(vals: list[float], q: float) -> float | None:
    if not vals:
        return None
    ordered = sorted(vals)
    return ordered[min(len(ordered) - 1, max(0, int(len(ordered) * q)))]


def finalize(bucket: dict[str, Any]) -> dict[str, Any]:
    lat_summary = {
        k: {"n": len(v), "p50": _pct(v, 0.50), "p90": _pct(v, 0.90), "max": max(v)}
        for k, v in bucket["latencies_by_tool"].items()
        if len(v) >= 3
    }
    img_summary = {
        k: {
            "n": len(v),
            "p50_kb": round((_pct(v, 0.50) or 0) / 1024, 1),
            "p90_kb": round((_pct(v, 0.90) or 0) / 1024, 1),
            "total_mb": round(sum(v) / (1024 * 1024), 2),
        }
        for k, v in bucket["image_bytes_by_tool"].items()
        if v
    }
    return {
        "sessions_scanned": bucket["sessions_scanned"],
        "sessions_with_ac": bucket["sessions_with_ac"],
        "calls_total": bucket["calls_total"],
        "errors_total": bucket["errors_total"],
        "error_rate_pct": round(100.0 * bucket["errors_total"] / max(1, bucket["calls_total"]), 2),
        "retry_storms": bucket["retry_storms"],
        "by_server": dict(bucket["by_server"].most_common()),
        "by_epoch": dict(sorted(bucket["by_epoch"].items())),
        "errors_by_epoch": dict(sorted(bucket["errors_by_epoch"].items())),
        "by_backend": dict(bucket["by_backend"].most_common()),
        "errors_by_backend": dict(bucket["errors_by_backend"].most_common()),
        "top_tools": dict(bucket["by_tool"].most_common(20)),
        "top_error_tools": dict(bucket["errors_by_tool"].most_common(15)),
        "error_categories": dict(bucket["error_categories"].most_common(20)),
        "param_patterns": dict(bucket["param_patterns"].most_common(15)),
        "escape_hatches": dict(bucket["escape_hatches"].most_common(15)),
        "latencies_p90_top": dict(sorted(lat_summary.items(), key=lambda kv: -(kv[1]["p90"] or 0))[:15]),
        "image_bytes": img_summary,
    }


def render_summary(report: dict[str, Any]) -> str:
    lines = ["# AgentController Session Telemetry Audit", ""]
    for label in ("claude_code", "antigravity"):
        h = report[label]
        lines.append(f"## {label}")
        lines.append(
            f"- Sessions scanned: {h['sessions_scanned']} (active AC: {h['sessions_with_ac']})"
        )
        lines.append(
            f"- Calls: {h['calls_total']} | Errors: {h['errors_total']} ({h['error_rate_pct']}%) | Retry storms: {h['retry_storms']}"
        )
        if h["by_epoch"]:
            lines.append("- Epochs:")
            for ep, cnt in h["by_epoch"].items():
                ec = h["errors_by_epoch"].get(ep, 0)
                rate = round(100.0 * ec / max(1, cnt), 1)
                lines.append(f"  - `{ep}`: {cnt} calls, {ec} errors ({rate}%)")
        if h["by_backend"]:
            lines.append("- Backends:")
            for b, cnt in h["by_backend"].items():
                ec = h["errors_by_backend"].get(b, 0)
                rate = round(100.0 * ec / max(1, cnt), 1)
                lines.append(f"  - `{b}`: {cnt} calls, {ec} errors ({rate}%)")
        if h["error_categories"]:
            top_cats = ", ".join(f"{k}={v}" for k, v in list(h["error_categories"].items())[:8])
            lines.append(f"- Top error categories: {top_cats}")
        lines.append("")
    lines.append(f"Elapsed: {report['elapsed_sec']}s")
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Audit local AgentController MCP session telemetry.")
    parser.add_argument("--since", help="Filter events on or after YYYY-MM-DD.")
    parser.add_argument("--agy-root", default=os.path.expanduser("~/.gemini/antigravity/brain"))
    parser.add_argument("--claude-root", default=os.path.expanduser("~/.claude/projects"))
    parser.add_argument("--limit-sessions", type=int, default=None, help="Cap sessions scanned per harness.")
    parser.add_argument("--json-out", help="Write full JSON report to this path.")
    parser.add_argument("--markdown-out", help="Write markdown summary to this path.")
    args = parser.parse_args(argv)

    t0 = time.time()
    report = {
        "since": args.since,
        "claude_code": finalize(scan_claude(Path(args.claude_root), args.since, args.limit_sessions)),
        "antigravity": finalize(scan_antigravity(Path(args.agy_root), args.since, args.limit_sessions)),
        "elapsed_sec": round(time.time() - t0, 2),
    }

    summary = render_summary(report)
    print(summary, end="")

    if args.json_out:
        out = Path(args.json_out)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    if args.markdown_out:
        out = Path(args.markdown_out)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(summary, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
