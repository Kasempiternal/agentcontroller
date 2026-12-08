using System.Diagnostics;
using System.Text.Json.Nodes;
using AgentController.Windows.Automation;
using AgentController.Windows.Protocol;

namespace AgentController.Windows.Tools;

internal static class ElementTools
{
    internal static void Register(ToolRegistry registry, UiAutomationService automation)
    {
        var snapshotProperties = ToolSchema.AppProperties();
        ToolSchema.Merge(snapshotProperties, ToolSchema.WebProperties());
        snapshotProperties["mode"] = ToolSchema.String("Snapshot mode: 'interactive' (default) or 'all'.", "interactive", ["interactive", "all"]);
        snapshotProperties["maxDepth"] = ToolSchema.Integer("Maximum UI Automation tree depth.", 12, 0, 30);
        snapshotProperties["maxElements"] = ToolSchema.Integer("Maximum elements returned.", 250, 1, 2000);
        registry.Register("snapshot", "Return a compact Windows UI Automation snapshot with stable element IDs.", ToolSchema.Object(snapshotProperties),
            args => ToolResult.Json(automation.Snapshot(AppTools.ResolveApp(args), Depth(args), MaxElements(args), Window(args))), readOnly: true);

        var treeProperties = ToolSchema.AppProperties();
        treeProperties["detail"] = ToolSchema.String("Detail level: 'minimal', 'standard', or 'full'.", "standard", ["minimal", "standard", "full"]);
        treeProperties["maxDepth"] = ToolSchema.Integer("Maximum UI Automation tree depth.", 12, 0, 30);
        treeProperties["maxElements"] = ToolSchema.Integer("Maximum elements returned.", 1000, 1, 5000);
        registry.Register("get_element_tree", "Return the target window's UI Automation tree as a flat depth-annotated list.", ToolSchema.Object(treeProperties),
            args => ToolResult.Json(automation.Snapshot(AppTools.ResolveApp(args), Depth(args), UiAutomationService.Int(args, "maxElements", 1000, 1, 5000), Window(args))), readOnly: true);

        var findProperties = ToolSchema.SelectorProperties(includeElementId: false, includeWeb: true, scopeDefault: "app");
        findProperties["maxResults"] = ToolSchema.Integer("Maximum matches.", 20, 1, 500);
        registry.Register("find_elements", "Find UI Automation elements using AgentController-compatible selectors.", ToolSchema.Object(findProperties), args =>
        {
            var matches = automation.Find(AppTools.ResolveApp(args), args, Window(args));
            return ToolResult.Json(new JsonObject { ["count"] = matches.Count, ["elements"] = matches });
        }, readOnly: true);

        registry.Register("get_element_attributes", "Return current properties and supported patterns for one UI element.", ToolSchema.Object(ToolSchema.SelectorProperties(includeElementId: true, includeWeb: false, scopeDefault: "app")), args =>
        {
            var element = automation.ResolveElement(AppTools.TryResolveApp(args), args);
            return ToolResult.Json(automation.Describe(element, UiAutomationService.String(args, "elementId")));
        }, readOnly: true);

        registry.Register("get_focused_element", "Return the focused UI Automation element when it belongs to the target app.", ToolSchema.Object(ToolSchema.TargetProperties()),
            args => ToolResult.Json(automation.Focused(AppTools.ResolveApp(args))), readOnly: true);

        var waitProperties = ToolSchema.SelectorProperties(includeElementId: false, includeWeb: true, scopeDefault: "app");
        waitProperties["timeout"] = ToolSchema.Number("Seconds to wait before timing out.", 10);
        waitProperties["pollInterval"] = ToolSchema.Number("Poll interval in seconds.", 0.5);
        registry.Register("wait_for_element", "Poll until a UI element matching the selector appears or timeout expires. Returns {found, elapsed, id?, role?, label?}.", ToolSchema.Object(waitProperties), args =>
        {
            var timeoutSec = UiAutomationService.OptionalTimeoutSeconds(args, 10.0);
            var (element, elapsed) = WaitFor(automation, args, shouldExist: true, defaultTimeoutSeconds: 10.0);
            if (element is null)
            {
                return ToolResult.Json(new JsonObject
                {
                    ["found"] = false,
                    ["elapsed"] = elapsed,
                    ["message"] = $"Element not found within {timeoutSec}s timeout",
                    ["backend"] = "uia"
                });
            }
            var desc = automation.Describe(element);
            var payload = new JsonObject
            {
                ["found"] = true,
                ["elapsed"] = elapsed,
                ["backend"] = "uia",
                ["role"] = desc["role"]?.DeepClone()
            };
            if (desc["id"] is not null) payload["id"] = desc["id"]?.DeepClone();
            if (desc["label"] is not null) payload["label"] = desc["label"]?.DeepClone();
            return ToolResult.Json(payload);
        }, readOnly: true);

        var assertProperties = ToolSchema.SelectorProperties(includeElementId: false, includeWeb: true, scopeDefault: "app");
        assertProperties["timeout"] = ToolSchema.Number("Seconds to poll before failing.", 7);
        assertProperties["pollInterval"] = ToolSchema.Number("Poll interval in seconds.", 0.5);
        registry.Register("assert_visible", "Poll until an element matching the selector is present; returns {passed:true} or isError on timeout.", ToolSchema.Object(assertProperties), args =>
        {
            var (element, elapsed) = WaitFor(automation, args, shouldExist: true, defaultTimeoutSeconds: 7.0);
            if (element is null) return ToolResult.Error("assert_visible failed: element did not become visible.");
            var desc = automation.Describe(element);
            var payload = new JsonObject { ["passed"] = true, ["elapsed"] = elapsed, ["backend"] = "uia" };
            if (desc["id"] is not null) payload["id"] = desc["id"]?.DeepClone();
            if (desc["role"] is not null) payload["role"] = desc["role"]?.DeepClone();
            if (desc["label"] is not null) payload["label"] = desc["label"]?.DeepClone();
            return ToolResult.Json(payload);
        }, readOnly: true);

        registry.Register("assert_not_visible", "Poll until no element matches the selector; returns {passed:true} or isError on timeout.", ToolSchema.Object(assertProperties), args =>
        {
            var (element, elapsed) = WaitFor(automation, args, shouldExist: false, defaultTimeoutSeconds: 7.0);
            return element is null
                ? ToolResult.Json(new JsonObject { ["passed"] = true, ["elapsed"] = elapsed, ["backend"] = "uia" })
                : ToolResult.Error("assert_not_visible failed: element remained visible.");
        }, readOnly: true);

        var valueProperties = ToolSchema.SelectorProperties(includeElementId: true, includeWeb: true, scopeDefault: "app");
        valueProperties["equals"] = ToolSchema.String("Exact expected value or text.");
        valueProperties["contains"] = ToolSchema.String("Case-insensitive substring expected in value or text.");
        valueProperties["enabled"] = ToolSchema.Boolean("Expected enabled state.");
        valueProperties["focused"] = ToolSchema.Boolean("Expected focused state.");
        valueProperties["checked"] = ToolSchema.Boolean("Expected checked/toggled state.");
        valueProperties["timeout"] = ToolSchema.Number("Seconds to poll before failing.", 7);
        valueProperties["pollInterval"] = ToolSchema.Number("Poll interval in seconds.", 0.5);
        registry.Register("assert_value", "Assert an element's value or state (equals, contains, enabled, focused, checked) within timeout seconds; returns {passed:true} or isError.", ToolSchema.Object(valueProperties), args =>
        {
            var equals = UiAutomationService.String(args, "equals");
            var contains = UiAutomationService.String(args, "contains");
            var enabledExpected = UiAutomationService.NullableBool(args, "enabled");
            var focusedExpected = UiAutomationService.NullableBool(args, "focused");
            var checkedExpected = UiAutomationService.NullableBool(args, "checked");
            if (equals is null && contains is null && enabledExpected is null && focusedExpected is null && checkedExpected is null)
                throw new InvalidOperationException("assert_value requires at least one expectation: equals, contains, enabled, focused, or checked.");

            var timeoutMs = (long)(UiAutomationService.OptionalTimeoutSeconds(args, 7.0) * 1000.0);
            var pollMs = Math.Max(50, (int)(UiAutomationService.OptionalDouble(args, "pollInterval", 0.5) * 1000.0));
            var stopwatch = Stopwatch.StartNew();
            JsonObject? lastActual = null;
            var app = AppTools.TryResolveApp(args);
            do
            {
                try
                {
                    var element = automation.ResolveElement(app, args);
                    var desc = automation.Describe(element);
                    var rawValue = UiAutomationService.ValueOf(element);
                    var actualStr = rawValue?.ToString() ?? automation.ReadText(element) ?? string.Empty;
                    var isEnabled = desc["enabled"]?.GetValue<bool>() ?? false;
                    var isFocused = desc["focused"]?.GetValue<bool>() ?? false;
                    var isChecked = rawValue is JsonValue jv && jv.TryGetValue<bool>(out var cb)
                        ? cb
                        : actualStr.Equals("true", StringComparison.OrdinalIgnoreCase) || actualStr == "1";
                    lastActual = new JsonObject
                    {
                        ["value"] = actualStr,
                        ["enabled"] = isEnabled,
                        ["focused"] = isFocused,
                        ["checked"] = isChecked
                    };
                    var ok = true;
                    if (equals is not null && actualStr != equals) ok = false;
                    if (contains is not null && !actualStr.Contains(contains, StringComparison.OrdinalIgnoreCase)) ok = false;
                    if (enabledExpected is not null && isEnabled != enabledExpected.Value) ok = false;
                    if (focusedExpected is not null && isFocused != focusedExpected.Value) ok = false;
                    if (checkedExpected is not null && isChecked != checkedExpected.Value) ok = false;
                    if (ok)
                    {
                        return ToolResult.Json(new JsonObject
                        {
                            ["passed"] = true,
                            ["elapsed"] = Math.Round(stopwatch.Elapsed.TotalSeconds, 3),
                            ["actual"] = lastActual,
                            ["backend"] = "uia"
                        });
                    }
                }
                catch (InvalidOperationException) { }
                if (stopwatch.ElapsedMilliseconds < timeoutMs) Thread.Sleep(Math.Min(pollMs, (int)Math.Max(50, timeoutMs - stopwatch.ElapsedMilliseconds)));
            } while (stopwatch.ElapsedMilliseconds < timeoutMs);
            return ToolResult.Error($"assert_value failed within {timeoutMs / 1000.0}s; last actual={lastActual?.ToJsonString() ?? "<missing>"}.");
        }, readOnly: true);

        registry.Register("read_text", "Read text from TextPattern, ValuePattern, or accessible Name.", ToolSchema.Object(ToolSchema.SelectorProperties(includeElementId: true, includeWeb: true, scopeDefault: "app")), args =>
        {
            var element = automation.ResolveElement(AppTools.TryResolveApp(args), args);
            var text = automation.ReadText(element);
            return text is null ? ToolResult.Error("Element exposes no readable text.") : ToolResult.Json(new JsonObject { ["text"] = text, ["backend"] = "uia" });
        }, readOnly: true);

        var readAll = ToolSchema.AppProperties();
        ToolSchema.Merge(readAll, ToolSchema.WebProperties());
        readAll["role"] = ToolSchema.String("Optional role filter (e.g. 'AXStaticText').");
        readAll["maxResults"] = ToolSchema.Integer("Maximum unique text items inspected.", 500, 1, 5000);
        readAll["scope"] = ToolSchema.String("Search scope: 'window' or 'app'. Default 'app'", "app", ["window", "app"]);
        registry.Register("read_all_text", "Extract unique visible accessible text from the target window. Returns {text, items, count, backend}.", ToolSchema.Object(readAll), args =>
        {
            var items = automation.ReadAllText(AppTools.ResolveApp(args), Window(args), UiAutomationService.Int(args, "maxResults", 500, 1, 5000), UiAutomationService.String(args, "role"));
            var array = new JsonArray(items.Select(v => (JsonNode?)v).ToArray());
            return ToolResult.Json(new JsonObject
            {
                ["text"] = string.Join("\n", items),
                ["items"] = array,
                ["count"] = items.Count,
                ["backend"] = "uia"
            });
        }, readOnly: true);
    }

    private static (System.Windows.Automation.AutomationElement? Element, double Elapsed) WaitFor(
        UiAutomationService automation, JsonObject args, bool shouldExist, double defaultTimeoutSeconds)
    {
        var timeoutMs = (long)(UiAutomationService.OptionalTimeoutSeconds(args, defaultTimeoutSeconds) * 1000.0);
        var pollMs = Math.Max(50, (int)(UiAutomationService.OptionalDouble(args, "pollInterval", 0.5) * 1000.0));
        var stopwatch = Stopwatch.StartNew();
        var app = AppTools.TryResolveApp(args);
        do
        {
            try
            {
                var element = automation.ResolveElement(app, args);
                if (shouldExist) return (element, Math.Round(stopwatch.Elapsed.TotalSeconds, 3));
                if (stopwatch.ElapsedMilliseconds >= timeoutMs) return (element, Math.Round(stopwatch.Elapsed.TotalSeconds, 3));
            }
            catch (InvalidOperationException)
            {
                if (!shouldExist) return (null, Math.Round(stopwatch.Elapsed.TotalSeconds, 3));
            }
            if (stopwatch.ElapsedMilliseconds < timeoutMs)
                Thread.Sleep(Math.Min(pollMs, (int)Math.Max(50, timeoutMs - stopwatch.ElapsedMilliseconds)));
        } while (stopwatch.ElapsedMilliseconds < timeoutMs);
        return (null, Math.Round(stopwatch.Elapsed.TotalSeconds, 3));
    }

    private static int Window(JsonObject args) => UiAutomationService.Int(args, "windowIndex", 0, 0, 100);
    private static int Depth(JsonObject args) => UiAutomationService.Int(args, "maxDepth", 12, 0, 30);
    private static int MaxElements(JsonObject args) => UiAutomationService.Int(args, "maxElements", 250, 1, 2000);
}
