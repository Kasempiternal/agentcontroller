using System.Text.Json.Nodes;
using AgentController.Windows.Protocol;
using AgentController.Windows.Routing;

namespace AgentController.Windows.Tools;

internal static class CapabilityTools
{
    internal const string InspectDescription =
        "Probe a target (bundle ID, app name, PID, URL, browser, or simulator UDID) and return the backend AgentController will select.";

    internal const string RunAppCodeDescription =
        "Execute JavaScript (CDP) or Python (Blender bpy) in the target backend. Requires consent:true once per origin/backend. Returns {backend, result}.";

    internal static void Register(ToolRegistry registry)
    {
        var inspect = new JsonObject
        {
            ["target"] = ToolSchema.String("Bundle ID, app name, PID, URL, or iOS simulator UDID"),
            ["app"] = ToolSchema.String("Alias of target"),
            ["pid"] = ToolSchema.Integer("Numeric process ID alias for app"),
            ["url"] = ToolSchema.String("Page URL (routes to CDP backend)"),
            ["browser"] = ToolSchema.String("Browser target name or bundle ID"),
            ["headless"] = ToolSchema.Boolean("Probe isolated headless Chromium for URL targets", false),
            ["udid"] = ToolSchema.String("iOS simulator UDID or 'booted'")
        };
        registry.Register("inspect_capabilities", InspectDescription, ToolSchema.Object(inspect), args =>
        {
            var identity = TargetIdentity.From(args) ?? throw new InvalidOperationException("Missing target.");
            return ToolResult.Json(CapabilityProbe.Probe(identity).ToJson());
        }, readOnly: true);

        var run = ToolSchema.TargetProperties();
        ToolSchema.Merge(run, ToolSchema.WebProperties());
        run["target"] = ToolSchema.String("Alias of app");
        run["code"] = ToolSchema.String("Python (Blender) or JavaScript (CDP) to execute");
        run["consent"] = ToolSchema.Boolean("Required once per origin/backend; persists after approval.", false);
        run["maxOutputBytes"] = ToolSchema.Integer("Maximum serialized output bytes before truncation.", 32768, 256);
        run["outputPath"] = ToolSchema.String("Optional path to write full result JSON to disk.");
        registry.Register("run_app_code", RunAppCodeDescription, ToolSchema.Object(run, "code"), args =>
        {
            var identity = TargetIdentity.From(args) ?? throw new InvalidOperationException("Missing app.");
            if (args["code"]?.GetValue<string>() is null) throw new InvalidOperationException("Missing code.");
            var capability = CapabilityProbe.Probe(identity);
            return ToolResult.Error($"No in-process backend for '{identity.Raw}' (probe backend={capability.Backend}). Use snapshot -> elementId -> run_steps for native UI.");
        });
    }
}
