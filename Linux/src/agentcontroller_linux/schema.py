"""JSON Schema helpers for MCP tool inputSchema matching contracts/desktop-tools.json."""

from __future__ import annotations

from typing import Any


class ToolSchema:
    @staticmethod
    def empty() -> dict[str, Any]:
        return ToolSchema.object({})

    @staticmethod
    def object(properties: dict[str, Any], *required: str) -> dict[str, Any]:
        return {
            "type": "object",
            "properties": dict(properties),
            "required": list(required),
        }

    @staticmethod
    def string(
        description: str,
        default: str | None = None,
        enum: list[str] | None = None,
    ) -> dict[str, Any]:
        value: dict[str, Any] = {"type": "string", "description": description}
        if enum is not None:
            value["enum"] = list(enum)
        if default is not None:
            value["default"] = default
        return value

    @staticmethod
    def boolean(description: str, default: bool | None = None) -> dict[str, Any]:
        value: dict[str, Any] = {"type": "boolean", "description": description}
        if default is not None:
            value["default"] = default
        return value

    @staticmethod
    def integer(
        description: str,
        default: int | None = None,
        minimum: int | None = None,
        maximum: int | None = None,
    ) -> dict[str, Any]:
        value: dict[str, Any] = {"type": "integer", "description": description}
        if default is not None:
            value["default"] = default
        if minimum is not None:
            value["minimum"] = minimum
        if maximum is not None:
            value["maximum"] = maximum
        return value

    @staticmethod
    def number(description: str, default: float | int | None = None) -> dict[str, Any]:
        value: dict[str, Any] = {"type": "number", "description": description}
        if default is not None:
            value["default"] = default
        return value

    @staticmethod
    def array(description: str, item_type: str = "string") -> dict[str, Any]:
        return {
            "type": "array",
            "items": {"type": item_type},
            "description": description,
        }

    @staticmethod
    def target_properties() -> dict[str, Any]:
        return {
            "app": ToolSchema.string(
                "Target bundle ID, app name, PID string, URL, or simulator UDID"
            ),
            "pid": ToolSchema.integer("Numeric process ID alias for app"),
        }

    @staticmethod
    def app_properties() -> dict[str, Any]:
        props = ToolSchema.target_properties()
        props["windowIndex"] = ToolSchema.integer("Zero-based top-level window index.", 0, 0, 100)
        return props

    @staticmethod
    def web_properties() -> dict[str, Any]:
        return {
            "url": ToolSchema.string("Web page URL (routes to browser/CDP/WebKit)"),
            "browser": ToolSchema.string(
                "Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default'"
            ),
            "headless": ToolSchema.boolean(
                "When true with a URL, run in an isolated headless Chromium instead of the user's browser",
                False,
            ),
            "profile": ToolSchema.string("WebKit only: persistent cookie/storage profile name", "default"),
            "page": ToolSchema.string("WebKit only: named page within the profile", "main"),
            "width": ToolSchema.number("WebKit only: viewport width in CSS pixels (1-8000)"),
            "height": ToolSchema.number("WebKit only: viewport height in CSS pixels (1-8000)"),
            "deviceScaleFactor": ToolSchema.number("WebKit only: device pixel ratio (0.5-5)", 2),
            "colorScheme": ToolSchema.string(
                "WebKit only: prefers-color-scheme", "light", ["light", "dark", "system"]
            ),
            "allowFile": ToolSchema.boolean(
                "WebKit only: allow loading file: or data: URLs for this call", False
            ),
            "settleMs": ToolSchema.number("WebKit only: extra milliseconds to wait after load", 300),
            "reload": ToolSchema.boolean(
                "WebKit only: force reload even when already on the URL", False
            ),
        }

    @staticmethod
    def selector_properties(
        *,
        include_element_id: bool = True,
        include_web: bool = False,
        scope_default: str = "app",
    ) -> dict[str, Any]:
        properties = ToolSchema.target_properties()
        if include_element_id:
            properties["elementId"] = ToolSchema.string(
                "Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted"
            )
        properties["role"] = ToolSchema.string(
            "Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField')"
        )
        properties["title"] = ToolSchema.string("Exact title match")
        properties["titleContains"] = ToolSchema.string("Case-insensitive substring match on title")
        properties["identifier"] = ToolSchema.string("Accessibility identifier or DOM id/data-testid")
        properties["value"] = ToolSchema.string("Element value match")
        properties["description"] = ToolSchema.string("Exact description/aria-label match")
        properties["descriptionContains"] = ToolSchema.string(
            "Case-insensitive substring match on description"
        )
        properties["labelContains"] = ToolSchema.string(
            "Case-insensitive substring match across title, description, help, and value"
        )
        properties["index"] = ToolSchema.integer(
            "0-based index when multiple elements match (default 0)"
        )
        properties["scope"] = ToolSchema.string(
            f"Search scope: 'window' (focused window) or 'app' (all windows). Default '{scope_default}'",
            scope_default,
            ["window", "app"],
        )
        properties["includeMenus"] = ToolSchema.boolean(
            "Include menu bar items in app-scoped AX searches", False
        )
        if include_web:
            properties.update(ToolSchema.web_properties())
        return properties

    @staticmethod
    def capture_properties(*, include_full_page: bool = False) -> dict[str, Any]:
        props: dict[str, Any] = {
            "format": ToolSchema.string("Image format: 'jpeg' (default) or 'png'", "jpeg", ["jpeg", "png"]),
            "maxLongestSide": ToolSchema.integer(
                "Maximum pixel dimension on the longest edge (default 1280)", 1280, 1
            ),
            "quality": ToolSchema.number("JPEG quality 0.1-1.0 (default 0.75)", 0.75),
            "outputPath": ToolSchema.string(
                "Optional file path to save the screenshot directly on disk instead of returning inline base64"
            ),
        }
        if include_full_page:
            props["fullPage"] = ToolSchema.boolean(
                "Capture the full scrollable document on WebKit and CDP targets", False
            )
        return props
