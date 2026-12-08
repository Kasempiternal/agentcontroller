from __future__ import annotations

from typing import Any

from ..result import ToolResult
from ..routing import identity_from_args, probe
from ..schema import ToolSchema

INSPECT_DESCRIPTION = (
    "Probe a target (bundle ID, app name, PID, URL, browser, or simulator UDID) and return the backend "
    "AgentController will select."
)

RUN_APP_CODE_DESCRIPTION = (
    "Execute JavaScript (CDP) or Python (Blender bpy) in the target backend. Requires consent:true once "
    "per origin/backend. Returns {backend, result}."
)


def register(registry: Any) -> None:
    inspect_properties = {
        "target": ToolSchema.string("Bundle ID, app name, PID, URL, or iOS simulator UDID"),
        "app": ToolSchema.string("Alias of target"),
        "pid": ToolSchema.integer("Numeric process ID alias for app"),
        "url": ToolSchema.string("Page URL (routes to CDP backend)"),
        "browser": ToolSchema.string("Browser target name or bundle ID"),
        "headless": ToolSchema.boolean("Probe isolated headless Chromium for URL targets", False),
        "udid": ToolSchema.string("iOS simulator UDID or 'booted'"),
    }
    registry.register(
        "inspect_capabilities",
        INSPECT_DESCRIPTION,
        ToolSchema.object(inspect_properties),
        _inspect,
        read_only=True,
    )

    run_properties = ToolSchema.target_properties()
    run_properties.update(ToolSchema.web_properties())
    run_properties["target"] = ToolSchema.string("Alias of app")
    run_properties["code"] = ToolSchema.string("Python (Blender) or JavaScript (CDP) to execute")
    run_properties["consent"] = ToolSchema.boolean("Required once per origin/backend; persists after approval.", False)
    run_properties["maxOutputBytes"] = ToolSchema.integer("Maximum serialized output bytes before truncation.", 32768, 256)
    run_properties["outputPath"] = ToolSchema.string("Optional path to write full result JSON to disk.")
    registry.register(
        "run_app_code",
        RUN_APP_CODE_DESCRIPTION,
        ToolSchema.object(run_properties, "code"),
        _run_app_code,
    )


def _inspect(args: dict[str, Any]) -> dict[str, Any]:
    identity = identity_from_args(args)
    if identity is None:
        return ToolResult.error("Missing target.")
    return ToolResult.json(probe(identity).as_dict())


def _run_app_code(args: dict[str, Any]) -> dict[str, Any]:
    identity = identity_from_args(args)
    if identity is None:
        return ToolResult.error("Missing app.")
    if not isinstance(args.get("code"), str):
        return ToolResult.error("Missing code.")
    capability = probe(identity)
    return ToolResult.error(
        f"No in-process backend for '{identity.raw}' (probe backend={capability.backend}). "
        "Use snapshot -> elementId -> run_steps for native UI."
    )
