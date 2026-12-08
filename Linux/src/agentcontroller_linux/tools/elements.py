"""Snapshot, search, wait, assertions, and text reads over AT-SPI."""

from __future__ import annotations

import time
from typing import Any

from ..args import (
    as_int,
    as_string,
    optional_bool,
    optional_number,
    optional_timeout,
    resolve_app,
)
from ..atspi_service import AtspiService
from ..result import ToolError, ToolResult
from ..schema import ToolSchema


def register(registry: Any, automation: AtspiService) -> None:
    snapshot_properties = ToolSchema.app_properties()
    snapshot_properties.update(ToolSchema.web_properties())
    snapshot_properties["mode"] = ToolSchema.string(
        "Snapshot mode: 'interactive' (default) or 'all'.", "interactive", ["interactive", "all"]
    )
    snapshot_properties["maxDepth"] = ToolSchema.integer("Maximum AT-SPI tree depth.", 12, 0, 30)
    snapshot_properties["maxElements"] = ToolSchema.integer("Maximum elements returned.", 250, 1, 2000)
    registry.register(
        "snapshot",
        "Return a compact AT-SPI snapshot with stable element IDs.",
        ToolSchema.object(snapshot_properties),
        lambda args: ToolResult.json(
            automation.snapshot(resolve_app(args) or "", _depth(args), _max_elements(args), _window(args))
        ),
        read_only=True,
    )

    tree_properties = ToolSchema.app_properties()
    tree_properties["detail"] = ToolSchema.string(
        "Detail level: 'minimal', 'standard', or 'full'.", "standard", ["minimal", "standard", "full"]
    )
    tree_properties["maxDepth"] = ToolSchema.integer("Maximum AT-SPI tree depth.", 12, 0, 30)
    tree_properties["maxElements"] = ToolSchema.integer("Maximum elements returned.", 1000, 1, 5000)
    registry.register(
        "get_element_tree",
        "Return the target window's AT-SPI tree as a flat depth-annotated list.",
        ToolSchema.object(tree_properties),
        lambda args: ToolResult.json(
            automation.snapshot(
                resolve_app(args) or "",
                _depth(args),
                as_int(args, "maxElements", 1000, 1, 5000),
                _window(args),
            )
        ),
        read_only=True,
    )

    find_properties = ToolSchema.selector_properties(include_element_id=False, include_web=True, scope_default="app")
    find_properties["maxResults"] = ToolSchema.integer("Maximum matches.", 20, 1, 500)
    registry.register(
        "find_elements",
        "Find AT-SPI elements using AgentController-compatible selectors.",
        ToolSchema.object(find_properties),
        lambda args: _find(automation, args),
        read_only=True,
    )

    registry.register(
        "get_element_attributes",
        "Return current properties and supported interfaces for one UI element.",
        ToolSchema.object(ToolSchema.selector_properties(include_element_id=True, include_web=False, scope_default="app")),
        lambda args: ToolResult.json(
            automation.describe(
                automation.resolve_element(resolve_app(args, optional=True), args),
                args.get("elementId") if isinstance(args.get("elementId"), str) else None,
            )
        ),
        read_only=True,
    )

    registry.register(
        "get_focused_element",
        "Return the focused AT-SPI element when it belongs to the target app.",
        ToolSchema.object(ToolSchema.target_properties()),
        lambda args: ToolResult.json(automation.focused(resolve_app(args) or "")),
        read_only=True,
    )

    wait_properties = ToolSchema.selector_properties(include_element_id=False, include_web=True, scope_default="app")
    wait_properties["timeout"] = ToolSchema.number("Seconds to wait before timing out.", 10)
    wait_properties["pollInterval"] = ToolSchema.number("Poll interval in seconds.", 0.5)
    registry.register(
        "wait_for_element",
        "Poll until a UI element matching the selector appears or timeout expires. Returns {found, elapsed, id?, role?, label?}.",
        ToolSchema.object(wait_properties),
        lambda args: _wait(automation, args),
        read_only=True,
    )

    assert_vis_properties = ToolSchema.selector_properties(include_element_id=False, include_web=True, scope_default="app")
    assert_vis_properties["timeout"] = ToolSchema.number("Seconds to poll before failing.", 7)
    assert_vis_properties["pollInterval"] = ToolSchema.number("Poll interval in seconds.", 0.5)
    registry.register(
        "assert_visible",
        "Poll until an element matching the selector is present; returns {passed:true} or isError on timeout.",
        ToolSchema.object(assert_vis_properties),
        lambda args: _assert_visible(automation, args),
        read_only=True,
    )
    registry.register(
        "assert_not_visible",
        "Poll until no element matches the selector; returns {passed:true} or isError on timeout.",
        ToolSchema.object(assert_vis_properties),
        lambda args: _assert_not_visible(automation, args),
        read_only=True,
    )

    value_properties = ToolSchema.selector_properties(include_element_id=True, include_web=True, scope_default="app")
    value_properties["equals"] = ToolSchema.string("Exact expected value or text.")
    value_properties["contains"] = ToolSchema.string("Case-insensitive substring expected in value or text.")
    value_properties["enabled"] = ToolSchema.boolean("Expected enabled state.")
    value_properties["focused"] = ToolSchema.boolean("Expected focused state.")
    value_properties["checked"] = ToolSchema.boolean("Expected checked/toggled state.")
    value_properties["timeout"] = ToolSchema.number("Seconds to poll before failing.", 7)
    value_properties["pollInterval"] = ToolSchema.number("Poll interval in seconds.", 0.5)
    registry.register(
        "assert_value",
        "Assert an element's value or state (equals, contains, enabled, focused, checked) within timeout seconds; returns {passed:true} or isError.",
        ToolSchema.object(value_properties),
        lambda args: _assert_value(automation, args),
        read_only=True,
    )

    read_text_properties = ToolSchema.selector_properties(include_element_id=True, include_web=True, scope_default="app")
    registry.register(
        "read_text",
        "Read text from AT-SPI Text, Value, or accessible name.",
        ToolSchema.object(read_text_properties),
        lambda args: _read_text(automation, args),
        read_only=True,
    )

    read_all = ToolSchema.app_properties()
    read_all.update(ToolSchema.web_properties())
    read_all["role"] = ToolSchema.string("Optional role filter (e.g. 'AXStaticText').")
    read_all["maxResults"] = ToolSchema.integer("Maximum unique text items inspected.", 500, 1, 5000)
    read_all["scope"] = ToolSchema.string(
        "Search scope: 'window' or 'app'. Default 'app'", "app", ["window", "app"]
    )
    registry.register(
        "read_all_text",
        "Extract unique visible accessible text from the target window. Returns {text, items, count, backend}.",
        ToolSchema.object(read_all),
        lambda args: _read_all(automation, args),
        read_only=True,
    )


def _find(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    matches = automation.find(resolve_app(args) or "", args, _window(args))
    return ToolResult.json({"count": len(matches), "elements": matches})


def _wait(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    element, elapsed = automation.wait_for(resolve_app(args, optional=True), args, True, default_timeout=10.0)
    if element is None:
        timeout = optional_timeout(args, 10.0)
        return ToolResult.json(
            {
                "found": False,
                "elapsed": elapsed,
                "message": f"Element not found within {timeout}s timeout",
                "backend": "atspi",
            }
        )
    described = automation.describe(element)
    payload: dict[str, Any] = {
        "found": True,
        "elapsed": elapsed,
        "backend": "atspi",
        "role": described.get("role"),
    }
    if described.get("id"):
        payload["id"] = described["id"]
    if described.get("label"):
        payload["label"] = described["label"]
    return ToolResult.json(payload)


def _assert_visible(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    element, elapsed = automation.wait_for(resolve_app(args, optional=True), args, True, default_timeout=7.0)
    if element is None:
        return ToolResult.error("assert_visible failed: element did not become visible.")
    described = automation.describe(element)
    payload: dict[str, Any] = {"passed": True, "elapsed": elapsed, "backend": "atspi"}
    if described.get("id"):
        payload["id"] = described["id"]
    if described.get("role"):
        payload["role"] = described["role"]
    if described.get("label"):
        payload["label"] = described["label"]
    return ToolResult.json(payload)


def _assert_not_visible(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    element, elapsed = automation.wait_for(resolve_app(args, optional=True), args, False, default_timeout=7.0)
    if element is None:
        return ToolResult.json({"passed": True, "elapsed": elapsed, "backend": "atspi"})
    return ToolResult.error("assert_not_visible failed: element remained visible.")


def _assert_value(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    equals = as_string(args, "equals")
    contains = as_string(args, "contains")
    enabled_expected = optional_bool(args, "enabled")
    focused_expected = optional_bool(args, "focused")
    checked_expected = optional_bool(args, "checked")
    if (
        equals is None
        and contains is None
        and enabled_expected is None
        and focused_expected is None
        and checked_expected is None
    ):
        raise ToolError("assert_value requires at least one expectation: equals, contains, enabled, focused, or checked.")

    timeout = optional_timeout(args, 7.0)
    poll_interval = max(0.05, optional_number(args, "pollInterval", 0.5))
    started = time.time()
    deadline = started + timeout
    app = resolve_app(args, optional=True)
    last_actual: dict[str, Any] = {}

    while True:
        try:
            element = automation.resolve_element(app, args)
            described = automation.describe(element)
            raw_val = described.get("value")
            text_val = automation.read_text(element) if raw_val is None else str(raw_val)
            actual_str = "" if text_val is None else str(text_val)
            checked_val = bool(raw_val) if isinstance(raw_val, bool) else (actual_str.lower() in {"true", "1", "checked"})
            last_actual = {
                "value": actual_str,
                "enabled": bool(described.get("enabled")),
                "focused": bool(described.get("focused")),
                "checked": checked_val,
            }
            ok = True
            if equals is not None and actual_str != equals:
                ok = False
            if contains is not None and contains.lower() not in actual_str.lower():
                ok = False
            if enabled_expected is not None and last_actual["enabled"] != enabled_expected:
                ok = False
            if focused_expected is not None and last_actual["focused"] != focused_expected:
                ok = False
            if checked_expected is not None and last_actual["checked"] != checked_expected:
                ok = False
            if ok:
                return ToolResult.json(
                    {
                        "passed": True,
                        "elapsed": round(time.time() - started, 3),
                        "actual": last_actual,
                        "backend": "atspi",
                    }
                )
        except ToolError:
            pass
        now = time.time()
        if now >= deadline:
            break
        time.sleep(min(poll_interval, max(0.05, deadline - now)))

    return ToolResult.error(f"assert_value failed within {timeout}s; last actual={last_actual or '<missing>'}.")


def _read_text(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    element = automation.resolve_element(resolve_app(args, optional=True), args)
    text = automation.read_text(element)
    if text is None:
        return ToolResult.error("Element exposes no readable text.")
    return ToolResult.json({"text": text, "backend": "atspi"})


def _read_all(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    items = automation.read_all_text(
        resolve_app(args) or "",
        _window(args),
        as_int(args, "maxResults", 500, 1, 5000),
        as_string(args, "role"),
    )
    return ToolResult.json(
        {
            "text": "\n".join(items),
            "items": items,
            "count": len(items),
            "backend": "atspi",
        }
    )


def _window(args: dict[str, Any]) -> int:
    return as_int(args, "windowIndex", 0, 0, 100)


def _depth(args: dict[str, Any]) -> int:
    return as_int(args, "maxDepth", 12, 0, 30)


def _max_elements(args: dict[str, Any]) -> int:
    return as_int(args, "maxElements", 250, 1, 2000)
