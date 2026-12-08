"""App control, URL open, window geometry, and explicit Linux unsupported stubs."""

from __future__ import annotations

import shlex
from typing import Any

from .. import app_service
from ..args import as_bool, as_int, as_string, optional_number, required, resolve_app, string_list
from ..result import ToolError, ToolResult
from ..schema import ToolSchema


def register(registry: Any) -> None:
    registry.register(
        "list_apps",
        "List desktop applications with top-level windows.",
        ToolSchema.empty(),
        lambda _: ToolResult.json({"apps": [app_service.app_json(app) for app in app_service.list_apps()]}),
        read_only=True,
    )

    registry.register(
        "get_frontmost_app",
        "Return the application that currently owns foreground focus.",
        ToolSchema.empty(),
        lambda _: ToolResult.json(app_service.app_json(app_service.frontmost())),
        read_only=True,
    )

    launch = {
        "bundleId": ToolSchema.string("Bundle ID or desktop identifier alias for path on Linux."),
        "path": ToolSchema.string("Executable path, desktop file, or PATH command."),
        "paths": ToolSchema.array("Optional file paths or URLs to open with the application."),
        "arguments": ToolSchema.array("Optional command-line arguments passed directly without a shell."),
        "foreground": ToolSchema.boolean("Allow the launched app to take focus.", False),
    }
    registry.register(
        "launch_app",
        "Launch a Linux application by path or bundleId. Background-safe by default; set foreground:true to activate on launch.",
        ToolSchema.object(launch),
        _launch,
    )

    target_only = ToolSchema.object(ToolSchema.target_properties())
    registry.register(
        "activate_app",
        "Bring an application to the foreground. This intentionally changes user focus.",
        target_only,
        _activate,
    )

    quit_properties = ToolSchema.target_properties()
    quit_properties["force"] = ToolSchema.boolean(
        "Force-kill if a graceful close is unavailable. Unsaved work can be lost.", False
    )
    registry.register(
        "quit_app",
        "Request that an application close. force:true terminates it and can lose unsaved work.",
        ToolSchema.object(quit_properties),
        _quit,
        destructive=True,
    )

    registry.register(
        "hide_app",
        "Hide all top-level windows without terminating the process.",
        target_only,
        lambda args: _show(args, hide=True),
    )
    registry.register(
        "unhide_app",
        "Show hidden top-level windows without intentionally activating them.",
        target_only,
        lambda args: _show(args, hide=False),
    )

    url_properties = ToolSchema.web_properties()
    url_properties["foreground"] = ToolSchema.boolean(
        "Accepted for compatibility; the handler application decides activation.", False
    )
    registry.register(
        "open_url",
        "Open a URL, file, or URI with the default Linux handler via xdg-open or routed CDP.",
        ToolSchema.object(url_properties, "url"),
        _open_url,
    )

    reset_properties = ToolSchema.target_properties()
    reset_properties["wipeData"] = ToolSchema.boolean(
        "Required opt-in in the macOS implementation.", False
    )
    registry.register(
        "reset_app_state",
        "Not generically available on Linux; application data locations are app-specific.",
        ToolSchema.object(reset_properties),
        lambda _: ToolResult.error("reset_app_state is unsupported on Linux because Linux applications do not share one safe data-container model."),
        destructive=True,
    )

    list_tabs_properties = ToolSchema.target_properties()
    list_tabs_properties["browser"] = ToolSchema.string(
        "Browser target: 'safari', 'chrome', 'webkit', or bundle ID."
    )
    registry.register(
        "list_tabs",
        "List open browser tabs without activating the browser (macOS only; explicit unsupported error on Linux).",
        ToolSchema.object(list_tabs_properties),
        lambda _: ToolResult.error("list_tabs is unsupported on Linux."),
        read_only=True,
    )

    close_tab_properties = ToolSchema.target_properties()
    close_tab_properties["browser"] = ToolSchema.string(
        "Browser target: 'safari', 'chrome', 'webkit', or bundle ID."
    )
    close_tab_properties["windowIndex"] = ToolSchema.integer("0-based window index.", 0, 0, 100)
    close_tab_properties["tabIndex"] = ToolSchema.integer("0-based tab index to close.")
    close_tab_properties["urlContains"] = ToolSchema.string("Close the tab whose URL contains this substring.")
    close_tab_properties["profile"] = ToolSchema.string("WebKit only: profile name.", "default")
    close_tab_properties["page"] = ToolSchema.string("WebKit only: page name.", "main")
    registry.register(
        "close_tab",
        "Close an open browser tab without stealing focus (macOS only; explicit unsupported error on Linux).",
        ToolSchema.object(close_tab_properties),
        lambda _: ToolResult.error("close_tab is unsupported on Linux."),
    )

    _register_window_tools(registry)


def _register_window_tools(registry: Any) -> None:
    registry.register(
        "list_windows",
        "List top-level Linux desktop windows.",
        ToolSchema.object(ToolSchema.target_properties()),
        _list_windows,
        read_only=True,
    )

    get_bounds_properties = ToolSchema.app_properties()
    get_bounds_properties.update(ToolSchema.web_properties())
    registry.register(
        "get_window_bounds",
        "Get a top-level window's bounds.",
        ToolSchema.object(get_bounds_properties),
        _get_bounds,
        read_only=True,
    )

    set_properties = ToolSchema.app_properties()
    set_properties.update(ToolSchema.web_properties())
    set_properties["x"] = ToolSchema.number("New left coordinate (provide with y).")
    set_properties["y"] = ToolSchema.number("New top coordinate (provide with x).")
    set_properties["width"] = ToolSchema.number("New width (provide with height).")
    set_properties["height"] = ToolSchema.number("New height (provide with width).")
    registry.register(
        "set_window_bounds",
        "Move (x+y) and/or resize (width+height) a top-level window without activating it.",
        ToolSchema.object(set_properties),
        _set_bounds,
    )

    window_schema = ToolSchema.object(ToolSchema.app_properties())
    registry.register("minimize_window", "Minimize a top-level window.", window_schema, _minimize)
    registry.register(
        "restore_window",
        "Restore a minimized/hidden top-level window without intentionally activating it.",
        window_schema,
        _restore,
    )


def _launch(args: dict[str, Any]) -> dict[str, Any]:
    path = as_string(args, "path") or as_string(args, "bundleId")
    if not path:
        raise ToolError("Missing path or bundleId.")
    raw_args = args.get("arguments")
    extra_parts: list[str] = []
    if isinstance(raw_args, list):
        extra_parts.extend(string_list(args, "arguments"))
    elif isinstance(raw_args, str) and raw_args.strip():
        extra_parts.extend(shlex.split(raw_args))
    if args.get("paths") is not None:
        extra_parts.extend(string_list(args, "paths"))
    joined = shlex.join(extra_parts) if extra_parts else None
    app = app_service.launch(path, joined, as_bool(args, "foreground"))
    return ToolResult.json(app_service.app_json(app))


def _activate(args: dict[str, Any]) -> dict[str, Any]:
    app = app_service.resolve(resolve_app(args) or "")
    window = app_service.resolve_window(app, as_int(args, "windowIndex", 0, 0, 100))
    app_service.activate_app(app, window)
    return ToolResult.json({"activated": True, "pid": app.pid})


def _quit(args: dict[str, Any]) -> dict[str, Any]:
    app = app_service.resolve(resolve_app(args) or "")
    method = app_service.quit_app(app, as_bool(args, "force"))
    return ToolResult.json({"success": True, "method": method})


def _show(args: dict[str, Any], hide: bool) -> dict[str, Any]:
    app = app_service.resolve(resolve_app(args) or "")
    count = app_service.show_windows(app, hide=hide)
    return ToolResult.json(
        {"success": count > 0, "windowCount": count, "method": "hide" if hide else "show-no-activate"}
    )


def _open_url(args: dict[str, Any]) -> dict[str, Any]:
    value = required(args, "url")
    app_service.open_url(value)
    return ToolResult.json({"success": True, "url": value})


def _list_windows(args: dict[str, Any]) -> dict[str, Any]:
    identifier = resolve_app(args, optional=True)
    if identifier:
        app = app_service.resolve(identifier)
        windows = [app_service.window_json(window, app.name) for window in app.windows]
    else:
        windows = []
        for app in app_service.list_apps():
            windows.extend(app_service.window_json(window, app.name) for window in app.windows)
    return ToolResult.json({"count": len(windows), "windows": windows})


def _get_bounds(args: dict[str, Any]) -> dict[str, Any]:
    app = app_service.resolve(resolve_app(args) or "")
    window = app_service.resolve_window(app, as_int(args, "windowIndex", 0, 0, 100))
    return ToolResult.json(app_service.window_json(window, app.name))


def _set_bounds(args: dict[str, Any]) -> dict[str, Any]:
    has_x = args.get("x") is not None
    has_y = args.get("y") is not None
    has_w = args.get("width") is not None
    has_h = args.get("height") is not None
    if has_x != has_y:
        raise ToolError("Provide both x and y to move a window.")
    if has_w != has_h:
        raise ToolError("Provide both width and height to resize a window.")
    if not (has_x or has_w):
        raise ToolError("Provide x+y and/or width+height to update window bounds.")
    app = app_service.resolve(resolve_app(args) or "")
    window = app_service.resolve_window(app, as_int(args, "windowIndex", 0, 0, 100))
    x = int(round(optional_number(args, "x", window.bounds["x"])))
    y = int(round(optional_number(args, "y", window.bounds["y"])))
    width = max(1, int(round(optional_number(args, "width", window.bounds["width"]))))
    height = max(1, int(round(optional_number(args, "height", window.bounds["height"]))))
    app_service.set_bounds(window, x, y, width, height)
    return ToolResult.json({"success": True, "bounds": {"x": x, "y": y, "width": width, "height": height}})


def _minimize(args: dict[str, Any]) -> dict[str, Any]:
    app = app_service.resolve(resolve_app(args) or "")
    window = app_service.resolve_window(app, as_int(args, "windowIndex", 0, 0, 100))
    app_service.minimize_window(window)
    return ToolResult.json({"success": True, "state": "minimized"})


def _restore(args: dict[str, Any]) -> dict[str, Any]:
    app = app_service.resolve(resolve_app(args) or "")
    window = app_service.resolve_window(app, as_int(args, "windowIndex", 0, 0, 100))
    app_service.restore_window(window)
    return ToolResult.json({"success": True, "state": "restored"})
