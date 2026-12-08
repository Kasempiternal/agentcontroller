"""Background-safe AT-SPI click, type, perform_action, and scroll."""

from __future__ import annotations

import time
from typing import Any

from ..args import as_bool, as_int, as_number, as_string, optional_timeout, resolve_app, required
from ..atspi_service import AtspiService, has_selector
from ..result import ToolError, ToolResult
from ..schema import ToolSchema


def register(registry: Any, automation: AtspiService) -> None:
    click_properties = ToolSchema.selector_properties(include_element_id=True, include_web=True, scope_default="window")
    click_properties["x"] = ToolSchema.number("Optional screen X coordinate; provide with y.")
    click_properties["y"] = ToolSchema.number("Optional screen Y coordinate; provide with x.")
    click_properties["timeout"] = ToolSchema.number("Seconds to retry selector lookup before failing.", 4)
    click_properties["foreground"] = ToolSchema.boolean(
        "Allow a focus-changing coordinate fallback when no AT-SPI action exists.", False
    )
    registry.register(
        "click",
        "Activate a control with AT-SPI actions; coordinate fallback requires foreground:true.",
        ToolSchema.object(click_properties),
        lambda args: _click(automation, args),
    )

    type_properties = ToolSchema.selector_properties(include_element_id=True, include_web=True, scope_default="window")
    type_properties["text"] = ToolSchema.string(
        "Replacement text for editable text, or typed text for foreground fallback."
    )
    type_properties["append"] = ToolSchema.boolean(
        "When true, append to existing text instead of replacing it.", False
    )
    type_properties["timeout"] = ToolSchema.number("Seconds to retry selector lookup before failing.", 4)
    type_properties["foreground"] = ToolSchema.boolean(
        "Allow a focus-changing keyboard fallback when editable text is unavailable.", False
    )
    registry.register(
        "type_text",
        "Set or append a control's AT-SPI editable text in the background; keyboard fallback requires foreground:true.",
        ToolSchema.object(type_properties, "text"),
        lambda args: _type_text(automation, args),
    )

    perform_properties = ToolSchema.selector_properties(include_element_id=True, include_web=False, scope_default="window")
    perform_properties["action"] = ToolSchema.string(
        "AT-SPI action name (e.g. 'click', 'press', 'activate'). Omit to list supported actions."
    )
    perform_properties["timeout"] = ToolSchema.number("Seconds to retry selector lookup before failing.", 4)
    registry.register(
        "perform_action",
        "Perform any AT-SPI action exposed by a control, or omit action to list supported actions.",
        ToolSchema.object(perform_properties),
        lambda args: _perform_action(automation, args),
    )

    scroll_properties = ToolSchema.selector_properties(include_element_id=True, include_web=True, scope_default="window")
    scroll_properties.pop("scope", None)
    scroll_properties["x"] = ToolSchema.number("Optional X coordinate for coordinate-based scroll.")
    scroll_properties["y"] = ToolSchema.number("Optional Y coordinate for coordinate-based scroll.")
    scroll_properties["deltaX"] = ToolSchema.number("Horizontal scroll delta (float).", 0)
    scroll_properties["deltaY"] = ToolSchema.number("Vertical scroll delta (float).")
    scroll_properties["foreground"] = ToolSchema.boolean(
        "Allow foreground fallback if needed.", False
    )
    registry.register(
        "scroll",
        "Scroll an accessible container with AT-SPI without moving the pointer.",
        ToolSchema.object(scroll_properties, "deltaY"),
        lambda args: _scroll(automation, args),
    )

    scroll_until = ToolSchema.selector_properties(include_element_id=False, include_web=False, scope_default="window")
    scroll_until["maxScrolls"] = ToolSchema.integer("Maximum scroll increments.", 20, 1, 100)
    scroll_until["direction"] = ToolSchema.string("Scroll direction.", "down", ["down", "up"])
    scroll_until["timeout"] = ToolSchema.number("Overall timeout in seconds.", 20)
    scroll_until["foreground"] = ToolSchema.boolean("Allow foreground fallback if needed.", False)
    registry.register(
        "scroll_until_visible",
        "Scroll the target window until a matching element is onscreen.",
        ToolSchema.object(scroll_until),
        lambda args: _scroll_until(automation, args),
    )


def _click(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    element = automation.resolve_element(resolve_app(args, optional=True), args)
    method = automation.invoke(element, as_bool(args, "foreground"))
    return ToolResult.json({"success": True, "method": method})


def _type_text(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    element = automation.resolve_element(resolve_app(args, optional=True), args)
    method = automation.type_text(
        element,
        required(args, "text"),
        as_bool(args, "foreground"),
        append=as_bool(args, "append", False),
    )
    return ToolResult.json({"success": True, "method": method})


def _perform_action(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    if not has_selector(args) and not as_string(args, "elementId"):
        raise ToolError(
            "perform_action needs a target: pass elementId from a snapshot, or a selector "
            "(role/title/identifier/labelContains)."
        )
    element = automation.resolve_element(resolve_app(args, optional=True), args)
    described = automation.describe(element)
    available = automation.list_actions(element)
    role = described.get("role") or "unknown"

    action = as_string(args, "action")
    if action is None:
        fields: dict[str, Any] = {
            "role": role,
            "enabled": described.get("enabled"),
            "actions": available,
        }
        if described.get("value") is not None:
            fields["value"] = described["value"]
        if not available:
            fields["note"] = (
                "This element exposes no AT-SPI action. Interact with its parent (rows and "
                "cells often carry the actions their contents do not), or click its frame coordinates."
            )
        return ToolResult.json(fields)

    names = [entry["name"] for entry in available]
    if action not in names:
        hint = "it exposes none at all" if not names else f"it exposes: {', '.join(names)}"
        raise ToolError(
            f"{role} does not support '{action}' ({hint}). "
            "Call perform_action without `action` for the full list with descriptions."
        )
    if not described.get("enabled"):
        raise ToolError(
            f"{role} is disabled, so '{action}' would have been a no-op. Satisfy whatever the "
            "control requires first, then retry."
        )
    if not automation.perform_named_action(element, action):
        raise ToolError(
            f"{role} advertises '{action}' but refused it. The control may require the app to "
            "be active, or its state may have changed since the snapshot; re-snapshot and retry."
        )
    result: dict[str, Any] = {"success": True, "method": "atspi-action", "action": action, "role": role}
    refreshed = automation.describe(element).get("value")
    if refreshed is not None:
        result["value"] = refreshed
    return ToolResult.json(result)


def _scroll(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    app = resolve_app(args, optional=True)
    if has_selector(args) or as_string(args, "elementId"):
        element = automation.resolve_element(app, args)
    else:
        if not app:
            raise ToolError("Missing app or pid.")
        element = automation.root_for(app, as_int(args, "windowIndex", 0, 0, 100))
    scrollable = automation.find_scrollable(element) or element
    delta = as_number(args, "deltaY")
    steps = max(1, min(50, int(round(abs(delta))) or 1))
    method = automation.scroll_element(scrollable, delta, steps)
    return ToolResult.json({"success": True, "method": method})


def _scroll_until(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    app = resolve_app(args) or ""
    window_index = as_int(args, "windowIndex", 0, 0, 100)
    root = automation.root_for(app, window_index)
    scrollable = automation.find_scrollable(root)
    if scrollable is None:
        raise ToolError("No AT-SPI scroll container found.")
    maximum = as_int(args, "maxScrolls", 20, 1, 100)
    timeout = optional_timeout(args, 20.0)
    deadline = time.time() + timeout
    direction = as_string(args, "direction") or "down"
    delta = -1.0 if direction == "up" else 1.0
    for step in range(maximum + 1):
        matches = automation.find(app, args, window_index)
        if matches and matches[0].get("offscreen") is False:
            return ToolResult.json({"success": True, "scrolls": step, "element": matches[0]})
        if step < maximum and time.time() < deadline:
            automation.scroll_element(scrollable, delta, 1)
        else:
            break
    return ToolResult.error(f"Element did not become visible after {maximum} scrolls.")
