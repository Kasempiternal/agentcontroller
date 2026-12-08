"""Screenshots plus explicit recording stubs."""

from __future__ import annotations

from pathlib import Path
from typing import Any

from .. import app_service, capture_service
from ..args import as_int, as_string, optional_number, resolve_app
from ..atspi_service import AtspiService
from ..result import ToolError, ToolResult
from ..schema import ToolSchema


def register(registry: Any, automation: AtspiService) -> None:
    screen_props = ToolSchema.capture_properties(include_full_page=False)
    screen_props["screenIndex"] = ToolSchema.integer("0-based display index.", 0, 0, 16)
    registry.register(
        "screenshot_screen",
        "Capture the visible desktop. X11 uses ImageMagick import; Wayland uses grim. Supports outputPath.",
        ToolSchema.object(screen_props),
        _screen,
        read_only=True,
    )

    window_props = ToolSchema.app_properties()
    window_props.update(ToolSchema.web_properties())
    window_props.update(ToolSchema.capture_properties(include_full_page=True))
    window_props["windowTitle"] = ToolSchema.string("Optional window title filter.")
    registry.register(
        "screenshot_window",
        "Capture one top-level window. X11 uses import -window; Wayland uses grim on AT-SPI extents. Supports outputPath.",
        ToolSchema.object(window_props),
        lambda args: _window(automation, args),
        read_only=True,
    )

    element_props = ToolSchema.selector_properties(include_element_id=True, include_web=True, scope_default="app")
    element_props.update(ToolSchema.capture_properties(include_full_page=False))
    registry.register(
        "screenshot_element",
        "Capture the visible pixels inside an element's bounding rectangle. Supports outputPath.",
        ToolSchema.object(element_props),
        lambda args: _element(automation, args),
        read_only=True,
    )

    rec_props = ToolSchema.target_properties()
    rec_props["windowTitle"] = ToolSchema.string("Optional window title filter.")
    rec_props["maxSeconds"] = ToolSchema.number("Maximum recording length in seconds.", 600)
    registry.register(
        "start_recording",
        "Video recording is not implemented in the Linux milestone.",
        ToolSchema.object(rec_props),
        lambda _: ToolResult.error("start_recording is not implemented on Linux yet; use screenshot_window for evidence."),
    )
    registry.register(
        "stop_recording",
        "Video recording is not implemented in the Linux milestone.",
        ToolSchema.empty(),
        lambda _: ToolResult.error("stop_recording is not implemented on Linux yet."),
    )


def _encoding_opts(args: dict[str, Any]) -> tuple[str, int, float]:
    fmt = (as_string(args, "format") or "jpeg").lower()
    if fmt not in {"jpeg", "png"}:
        raise ToolError("format must be 'jpeg' or 'png'.")
    max_side = as_int(args, "maxLongestSide", capture_service.MAX_LONGEST_SIDE, 64, 8000)
    quality = max(0.1, min(1.0, optional_number(args, "quality", 0.75)))
    return fmt, max_side, quality


def _deliver(
    data: bytes,
    mime: str,
    args: dict[str, Any],
    metadata: dict[str, Any],
) -> dict[str, Any]:
    output_path = as_string(args, "outputPath")
    if output_path and output_path.strip():
        dest = Path(output_path).expanduser()
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
        payload = dict(metadata)
        payload.update(
            {
                "path": str(dest),
                "bytes": len(data),
                "format": "png" if mime == "image/png" else "jpeg",
            }
        )
        return ToolResult.json(payload)
    return ToolResult.image(data, mime, metadata)


def _screen(args: dict[str, Any]) -> dict[str, Any]:
    fmt, max_side, quality = _encoding_opts(args)
    data, mime, mode = capture_service.capture_screen(fmt=fmt, max_longest_side=max_side, quality=quality)
    return _deliver(data, mime, args, {"captureMode": mode})


def _window(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    fmt, max_side, quality = _encoding_opts(args)
    app = app_service.resolve(resolve_app(args) or "")
    window = app_service.resolve_window(app, as_int(args, "windowIndex", 0, 0, 100))
    if window.is_minimized:
        raise ToolError("Minimized windows cannot be captured; restore_window first.")
    meta = {
        "app": app.name,
        "pid": app.pid,
        "windowIndex": window.index,
    }
    if window.xid is not None:
        try:
            data, mime, mode = capture_service.capture_window_xid(
                window.xid, fmt=fmt, max_longest_side=max_side, quality=quality
            )
            return _deliver(data, mime, args, {**meta, "captureMode": mode})
        except ToolError:
            pass
    frame = window.bounds
    if frame["width"] <= 0 or frame["height"] <= 0:
        root = automation.root_for(str(app.pid), window.index)
        frame = automation.extents(root)
    data, mime, mode = capture_service.capture_region(
        frame["x"],
        frame["y"],
        frame["width"],
        frame["height"],
        fmt=fmt,
        max_longest_side=max_side,
        quality=quality,
    )
    return _deliver(data, mime, args, {**meta, "captureMode": mode})


def _element(automation: AtspiService, args: dict[str, Any]) -> dict[str, Any]:
    fmt, max_side, quality = _encoding_opts(args)
    element = automation.resolve_element(resolve_app(args, optional=True), args)
    described = automation.describe(element)
    if described.get("offscreen"):
        raise ToolError("Element is offscreen and cannot be captured.")
    frame = described.get("frame") or {}
    data, mime, mode = capture_service.capture_region(
        int(frame.get("x", 0)),
        int(frame.get("y", 0)),
        int(frame.get("width", 0)),
        int(frame.get("height", 0)),
        fmt=fmt,
        max_longest_side=max_side,
        quality=quality,
    )
    return _deliver(data, mime, args, {"captureMode": mode})
