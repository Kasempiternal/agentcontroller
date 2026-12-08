using System.Text.Json.Nodes;
using AgentController.Windows.Automation;
using AgentController.Windows.Protocol;

namespace AgentController.Windows.Tools;

internal static class CaptureTools
{
    internal static void Register(ToolRegistry registry, UiAutomationService automation)
    {
        var screenProps = ToolSchema.CaptureProperties(includeFullPage: false);
        screenProps["screenIndex"] = ToolSchema.Integer("0-based display index.", 0, 0, 16);
        registry.Register("screenshot_screen", "Capture the Windows virtual desktop. Supports outputPath.", ToolSchema.Object(screenProps),
            args => Deliver(CaptureService.CaptureScreen(), args, new JsonObject { ["captureMode"] = "visible-desktop" }), readOnly: true);

        var windowProps = ToolSchema.AppProperties();
        ToolSchema.Merge(windowProps, ToolSchema.WebProperties());
        ToolSchema.Merge(windowProps, ToolSchema.CaptureProperties(includeFullPage: true));
        windowProps["windowTitle"] = ToolSchema.String("Optional window title filter.");
        registry.Register("screenshot_window", "Capture one top-level window using PrintWindow, with visible-pixel fallback. Supports outputPath.", ToolSchema.Object(windowProps), args =>
        {
            using var process = AppService.Resolve(AppTools.ResolveApp(args));
            var window = AppService.ResolveWindow(process, UiAutomationService.Int(args, "windowIndex", 0, 0, 100));
            var data = CaptureService.CaptureWindow(window.Handle);
            return Deliver(data, args, new JsonObject
            {
                ["app"] = process.ProcessName,
                ["pid"] = process.Id,
                ["windowIndex"] = window.Index,
                ["captureMode"] = "print-window"
            });
        }, readOnly: true);

        var elementProps = ToolSchema.SelectorProperties(includeElementId: true, includeWeb: true, scopeDefault: "app");
        ToolSchema.Merge(elementProps, ToolSchema.CaptureProperties(includeFullPage: false));
        registry.Register("screenshot_element", "Capture the visible pixels inside an element's bounding rectangle. Supports outputPath.", ToolSchema.Object(elementProps), args =>
        {
            var element = automation.ResolveElement(AppTools.TryResolveApp(args), args);
            var data = CaptureService.CaptureElement(element);
            return Deliver(data, args, new JsonObject { ["captureMode"] = "visible-element-bounds" });
        }, readOnly: true);

        var recProps = ToolSchema.TargetProperties();
        recProps["windowTitle"] = ToolSchema.String("Optional window title filter.");
        recProps["maxSeconds"] = ToolSchema.Number("Maximum recording length in seconds.", 600);
        registry.Register("start_recording", "Video recording is not implemented in the Windows milestone.", ToolSchema.Object(recProps),
            _ => ToolResult.Error("start_recording is not implemented on Windows yet; use screenshot_window for evidence."));
        registry.Register("stop_recording", "Video recording is not implemented in the Windows milestone.", ToolSchema.Empty(),
            _ => ToolResult.Error("stop_recording is not implemented on Windows yet."));
    }

    private static JsonObject Deliver(byte[] data, JsonObject args, JsonObject metadata)
    {
        if (UiAutomationService.String(args, "outputPath") is { Length: > 0 } outPath)
        {
            var full = Path.GetFullPath(outPath);
            if (Path.GetDirectoryName(full) is { Length: > 0 } dir) Directory.CreateDirectory(dir);
            File.WriteAllBytes(full, data);
            metadata["path"] = full;
            metadata["bytes"] = data.Length;
            metadata["format"] = "png";
            return ToolResult.Json(metadata);
        }
        return ToolResult.Image(data, "image/png", metadata);
    }
}
