using System.Diagnostics;
using System.Text.Json.Nodes;
using AgentController.Windows.Automation;
using AgentController.Windows.Protocol;

namespace AgentController.Windows.Tools;

internal static class AppTools
{
    internal static void Register(ToolRegistry registry)
    {
        registry.Register("list_apps", "List desktop applications with top-level windows.", ToolSchema.Empty(),
            _ => ToolResult.Json(new JsonObject { ["apps"] = AppService.ListApps() }), readOnly: true);

        registry.Register("get_frontmost_app", "Return the application that currently owns foreground focus.", ToolSchema.Empty(),
            _ => ToolResult.Json(AppService.Frontmost()), readOnly: true);

        var launch = new JsonObject
        {
            ["bundleId"] = ToolSchema.String("Compatibility alias for path on Windows."),
            ["path"] = ToolSchema.String("Executable path, app URI, document, or shell-resolvable application name."),
            ["paths"] = ToolSchema.Array("Optional file paths or URLs to pass as arguments."),
            ["arguments"] = ToolSchema.Array("Optional command-line arguments."),
            ["foreground"] = ToolSchema.Boolean("Allow the launched app to take focus.", false)
        };
        registry.Register("launch_app", "Launch a Windows application by path or bundleId. Background-safe by default; set foreground:true to activate on launch.", ToolSchema.Object(launch), args =>
        {
            var path = UiAutomationService.String(args, "path") ?? UiAutomationService.String(args, "bundleId")
                ?? throw new InvalidOperationException("Missing path or bundleId.");
            var parts = new List<string>();
            if (args["arguments"] is JsonArray argArr)
                parts.AddRange(argArr.Select(n => n?.GetValue<string>() ?? string.Empty).Where(s => s.Length > 0));
            else if (UiAutomationService.String(args, "arguments") is { Length: > 0 } argStr)
                parts.Add(argStr);
            if (args["paths"] is JsonArray pathsArr)
                parts.AddRange(pathsArr.Select(n => n?.GetValue<string>() ?? string.Empty).Where(s => s.Length > 0));
            var joined = parts.Count > 0 ? string.Join(" ", parts.Select(QuoteArg)) : null;
            return ToolResult.Json(AppLauncher.Launch(path, joined, UiAutomationService.Bool(args, "foreground")));
        });

        var targetOnly = ToolSchema.Object(ToolSchema.TargetProperties());
        registry.Register("activate_app", "Bring an application to the foreground. This intentionally changes user focus.", targetOnly, args =>
        {
            using var process = AppService.Resolve(ResolveApp(args));
            var window = AppService.ResolveWindow(process, UiAutomationService.Int(args, "windowIndex", 0, 0, 100));
            _ = NativeMethods.ShowWindow(window.Handle, NativeMethods.SwRestore);
            var ok = NativeMethods.SetForegroundWindow(window.Handle);
            return ok ? ToolResult.Json(new JsonObject { ["activated"] = true, ["pid"] = process.Id }) : ToolResult.Error("Windows refused to activate the application.");
        });

        var quitProperties = ToolSchema.TargetProperties();
        quitProperties["force"] = ToolSchema.Boolean("Force-kill if a graceful close is unavailable. Unsaved work can be lost.", false);
        registry.Register("quit_app", "Request that an application close. force:true terminates it and can lose unsaved work.", ToolSchema.Object(quitProperties), args =>
        {
            using var process = AppService.Resolve(ResolveApp(args));
            var force = UiAutomationService.Bool(args, "force");
            var graceful = process.CloseMainWindow();
            if (!graceful && force) process.Kill(entireProcessTree: true);
            if (!graceful && !force) return ToolResult.Error("The app has no closable main window. Retry with force:true only if data loss is acceptable.");
            return ToolResult.Json(new JsonObject { ["success"] = true, ["method"] = graceful ? "close-window" : "terminate" });
        }, destructive: true);

        registry.Register("hide_app", "Hide all top-level windows without terminating the process. Hidden UI may disappear from UI Automation.", targetOnly, args => ShowAll(args, NativeMethods.SwHide, "hide"));
        registry.Register("unhide_app", "Show hidden top-level windows without intentionally activating them.", targetOnly, args => ShowAll(args, NativeMethods.SwShowNoActivate, "show-no-activate"));

        var urlProperties = ToolSchema.WebProperties();
        urlProperties["foreground"] = ToolSchema.Boolean("Accepted for compatibility; Windows shell controls activation.", false);
        registry.Register("open_url", "Open a URL, file, or registered shell URI with the default Windows application or routed CDP.", ToolSchema.Object(urlProperties, "url"), args =>
        {
            var value = Required(args, "url");
            Process.Start(new ProcessStartInfo(value) { UseShellExecute = true });
            return ToolResult.Json(new JsonObject { ["success"] = true, ["url"] = value });
        });

        var resetProperties = ToolSchema.TargetProperties();
        resetProperties["wipeData"] = ToolSchema.Boolean("Required opt-in in the macOS implementation.", false);
        registry.Register("reset_app_state", "Not generically available on Windows; application data locations are app-specific.", ToolSchema.Object(resetProperties),
            _ => ToolResult.Error("reset_app_state is unsupported on Windows because Win32/MSIX applications do not share one safe data-container model."), destructive: true);

        var listTabsProperties = ToolSchema.TargetProperties();
        listTabsProperties["browser"] = ToolSchema.String("Browser target: 'safari', 'chrome', 'webkit', or bundle ID.");
        registry.Register("list_tabs", "List open browser tabs without activating the browser (macOS only; explicit unsupported error on Windows).", ToolSchema.Object(listTabsProperties),
            _ => ToolResult.Error("list_tabs is unsupported on Windows."), readOnly: true);

        var closeTabProperties = ToolSchema.TargetProperties();
        closeTabProperties["browser"] = ToolSchema.String("Browser target: 'safari', 'chrome', 'webkit', or bundle ID.");
        closeTabProperties["windowIndex"] = ToolSchema.Integer("0-based window index.", 0, 0, 100);
        closeTabProperties["tabIndex"] = ToolSchema.Integer("0-based tab index to close.");
        closeTabProperties["urlContains"] = ToolSchema.String("Close the tab whose URL contains this substring.");
        closeTabProperties["profile"] = ToolSchema.String("WebKit only: profile name.", "default");
        closeTabProperties["page"] = ToolSchema.String("WebKit only: page name.", "main");
        registry.Register("close_tab", "Close an open browser tab without stealing focus (macOS only; explicit unsupported error on Windows).", ToolSchema.Object(closeTabProperties),
            _ => ToolResult.Error("close_tab is unsupported on Windows."));

        RegisterWindowTools(registry);
    }

    private static void RegisterWindowTools(ToolRegistry registry)
    {
        registry.Register("list_windows", "List top-level Windows desktop windows.", ToolSchema.Object(ToolSchema.TargetProperties()), args =>
        {
            int? pid = null;
            if (TryResolveApp(args) is { } app)
            {
                using var process = AppService.Resolve(app);
                pid = process.Id;
            }
            var windows = new JsonArray(AppService.WindowsFor(pid).Select(w => (JsonNode?)AppService.WindowJson(w)).ToArray());
            return ToolResult.Json(new JsonObject { ["count"] = windows.Count, ["windows"] = windows });
        }, readOnly: true);

        var getBoundsProps = ToolSchema.AppProperties();
        ToolSchema.Merge(getBoundsProps, ToolSchema.WebProperties());
        registry.Register("get_window_bounds", "Get a top-level window's bounds.", ToolSchema.Object(getBoundsProps), args =>
        {
            using var process = AppService.Resolve(ResolveApp(args));
            var window = AppService.ResolveWindow(process, UiAutomationService.Int(args, "windowIndex", 0, 0, 100));
            return ToolResult.Json(AppService.WindowJson(window));
        }, readOnly: true);

        var setProperties = ToolSchema.AppProperties();
        ToolSchema.Merge(setProperties, ToolSchema.WebProperties());
        setProperties["x"] = ToolSchema.Number("New left coordinate (provide with y).");
        setProperties["y"] = ToolSchema.Number("New top coordinate (provide with x).");
        setProperties["width"] = ToolSchema.Number("New width (provide with height).");
        setProperties["height"] = ToolSchema.Number("New height (provide with width).");
        registry.Register("set_window_bounds", "Move (x+y) and/or resize (width+height) a top-level window without activating it.", ToolSchema.Object(setProperties), args =>
        {
            var hasX = args["x"] is not null;
            var hasY = args["y"] is not null;
            var hasW = args["width"] is not null;
            var hasH = args["height"] is not null;
            if (hasX != hasY) throw new InvalidOperationException("Provide both x and y to move a window.");
            if (hasW != hasH) throw new InvalidOperationException("Provide both width and height to resize a window.");
            if (!hasX && !hasW) throw new InvalidOperationException("Provide x+y and/or width+height to update window bounds.");

            using var process = AppService.Resolve(ResolveApp(args));
            var window = AppService.ResolveWindow(process, UiAutomationService.Int(args, "windowIndex", 0, 0, 100));
            var x = Number(args, "x", window.Bounds.Left);
            var y = Number(args, "y", window.Bounds.Top);
            var width = Math.Max(1, Number(args, "width", window.Bounds.Width));
            var height = Math.Max(1, Number(args, "height", window.Bounds.Height));
            var ok = NativeMethods.SetWindowPos(window.Handle, nint.Zero, x, y, width, height, NativeMethods.SwpNoZOrder | NativeMethods.SwpNoActivate);
            return ok
                ? ToolResult.Json(new JsonObject
                {
                    ["success"] = true,
                    ["bounds"] = new JsonObject { ["x"] = x, ["y"] = y, ["width"] = width, ["height"] = height }
                })
                : ToolResult.Error("Windows refused to move or resize the window.");
        });

        var appSchema = ToolSchema.Object(ToolSchema.AppProperties());
        registry.Register("minimize_window", "Minimize a top-level window.", appSchema, args => WindowShow(args, 6, "minimized"));
        registry.Register("restore_window", "Restore a minimized/hidden top-level window without intentionally activating it.", appSchema, args => WindowShow(args, NativeMethods.SwShowNoActivate, "restored"));
    }

    private static JsonObject WindowShow(JsonObject args, int command, string state)
    {
        using var process = AppService.Resolve(ResolveApp(args));
        var window = AppService.ResolveWindow(process, UiAutomationService.Int(args, "windowIndex", 0, 0, 100));
        _ = NativeMethods.ShowWindow(window.Handle, command);
        return ToolResult.Json(new JsonObject { ["success"] = true, ["state"] = state });
    }

    private static JsonObject ShowAll(JsonObject args, int command, string method)
    {
        using var process = AppService.Resolve(ResolveApp(args));
        var windows = AppService.WindowsFor(process.Id, includeHidden: true);
        foreach (var window in windows) _ = NativeMethods.ShowWindow(window.Handle, command);
        return ToolResult.Json(new JsonObject { ["success"] = windows.Count > 0, ["windowCount"] = windows.Count, ["method"] = method });
    }

    internal static string? TryResolveApp(JsonObject args)
    {
        if (args["app"] is JsonNode appNode)
        {
            if (appNode is JsonValue appVal)
            {
                if (appVal.TryGetValue<string>(out var s) && !string.IsNullOrWhiteSpace(s))
                    return s.Trim();
                if (!appVal.TryGetValue<bool>(out _) && appVal.TryGetValue<int>(out var appPid) && appPid > 0)
                    return appPid.ToString();
            }
            throw new InvalidOperationException("app must be a non-empty string.");
        }
        if (args["pid"] is JsonNode pidNode)
        {
            if (pidNode is JsonValue pidVal
                && !pidVal.TryGetValue<bool>(out _)
                && pidVal.TryGetValue<int>(out var pid)
                && pid > 0)
            {
                return pid.ToString();
            }
            throw new InvalidOperationException("pid must be a positive integer.");
        }
        return null;
    }

    internal static string ResolveApp(JsonObject args) => TryResolveApp(args) ?? throw new InvalidOperationException("Missing app or pid.");
    internal static string Required(JsonObject args, string name) => UiAutomationService.String(args, name) ?? throw new InvalidOperationException($"Missing {name}.");

    private static string QuoteArg(string value)
        => value.Contains(' ') || value.Contains('"') ? "\"" + value.Replace("\"", "\\\"") + "\"" : value;

    private static int Number(JsonObject args, string name, int fallback)
    {
        if (args[name] is not JsonValue value) return fallback;
        if (value.TryGetValue<int>(out var integer)) return integer;
        if (value.TryGetValue<double>(out var number)) return (int)Math.Round(number);
        return fallback;
    }
}
