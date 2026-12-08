using System.Diagnostics;
using System.Text.Json.Nodes;
using System.Windows.Automation;
using AgentController.Windows.Automation;
using AgentController.Windows.Protocol;

namespace AgentController.Windows.Tools;

internal static class InteractionTools
{
    internal static void Register(ToolRegistry registry, UiAutomationService automation)
    {
        var clickProperties = ToolSchema.SelectorProperties(includeElementId: true, includeWeb: true, scopeDefault: "window");
        clickProperties["x"] = ToolSchema.Number("Optional screen X coordinate; provide with y.");
        clickProperties["y"] = ToolSchema.Number("Optional screen Y coordinate; provide with x.");
        clickProperties["timeout"] = ToolSchema.Number("Seconds to retry selector lookup before failing.", 4);
        clickProperties["foreground"] = ToolSchema.Boolean("Allow a focus-changing coordinate fallback when no UIA action pattern exists.", false);
        registry.Register("click", "Activate a control with UI Automation patterns; coordinate fallback requires foreground:true.", ToolSchema.Object(clickProperties), args =>
        {
            var element = automation.ResolveElement(AppTools.TryResolveApp(args), args);
            var method = automation.Invoke(element, UiAutomationService.Bool(args, "foreground"));
            return ToolResult.Json(new JsonObject { ["success"] = true, ["method"] = method });
        });

        var typeProperties = ToolSchema.SelectorProperties(includeElementId: true, includeWeb: true, scopeDefault: "window");
        typeProperties["text"] = ToolSchema.String("Replacement text for ValuePattern, or typed text for foreground fallback.");
        typeProperties["append"] = ToolSchema.Boolean("When true, append to existing text instead of replacing it.", false);
        typeProperties["timeout"] = ToolSchema.Number("Seconds to retry selector lookup before failing.", 4);
        typeProperties["foreground"] = ToolSchema.Boolean("Allow a focus-changing keyboard fallback when ValuePattern is unavailable.", false);
        registry.Register("type_text", "Set or append a control's ValuePattern in the background; keyboard fallback requires foreground:true.", ToolSchema.Object(typeProperties, "text"), args =>
        {
            var element = automation.ResolveElement(AppTools.TryResolveApp(args), args);
            var method = automation.TypeText(element, AppTools.Required(args, "text"), UiAutomationService.Bool(args, "foreground"), UiAutomationService.Bool(args, "append", false));
            return ToolResult.Json(new JsonObject { ["success"] = true, ["method"] = method });
        });

        var actionProperties = ToolSchema.SelectorProperties(includeElementId: true, includeWeb: false, scopeDefault: "window");
        actionProperties["action"] = ToolSchema.String("UI Automation pattern action (e.g. 'Invoke', 'Toggle', 'Expand', 'Collapse', 'Select', 'Increment', 'Decrement'). Omit to list what this element supports.");
        actionProperties["timeout"] = ToolSchema.Number("Seconds to retry selector lookup before failing.", 4);
        registry.Register("perform_action", "Perform any UI Automation pattern action exposed by a control, or omit action to list supported actions.", ToolSchema.Object(actionProperties), args =>
        {
            var element = automation.ResolveElement(AppTools.TryResolveApp(args), args);
            var available = SupportedActions(element);
            var controlType = element.Current.ControlType.ProgrammaticName;

            if (args["action"] is null)
            {
                var listed = new JsonArray();
                foreach (var name in available)
                    listed.Add(new JsonObject { ["name"] = name, ["does"] = ActionGloss(name) });
                var discovery = new JsonObject
                {
                    ["controlType"] = controlType,
                    ["enabled"] = element.Current.IsEnabled,
                    ["actions"] = listed
                };
                if (available.Count == 0)
                    discovery["note"] = "This element exposes no actionable UI Automation patterns. Try its parent, which often carries the patterns its children do not.";
                return ToolResult.Json(discovery);
            }

            var action = AppTools.Required(args, "action");
            if (!available.Contains(action))
            {
                var hint = available.Count == 0
                    ? "it exposes none at all"
                    : $"it exposes: {string.Join(", ", available)}";
                throw new InvalidOperationException(
                    $"{controlType} does not support '{action}' ({hint}). Call perform_action without `action` for the full list with descriptions.");
            }
            if (!element.Current.IsEnabled)
            {
                throw new InvalidOperationException(
                    $"{controlType} is disabled, so '{action}' would have been a no-op. Satisfy whatever the control requires first, then retry.");
            }

            PerformAction(element, action);
            return ToolResult.Json(new JsonObject
            {
                ["success"] = true,
                ["method"] = "uia-pattern",
                ["action"] = action,
                ["controlType"] = controlType
            });
        });

        var scrollProperties = ToolSchema.SelectorProperties(includeElementId: true, includeWeb: true, scopeDefault: "window");
        scrollProperties.Remove("scope");
        scrollProperties["x"] = ToolSchema.Number("Optional X coordinate for coordinate-based scroll.");
        scrollProperties["y"] = ToolSchema.Number("Optional Y coordinate for coordinate-based scroll.");
        scrollProperties["deltaX"] = ToolSchema.Number("Horizontal scroll delta (float).", 0);
        scrollProperties["deltaY"] = ToolSchema.Number("Vertical scroll delta (float).");
        scrollProperties["foreground"] = ToolSchema.Boolean("Allow foreground fallback if needed.", false);
        registry.Register("scroll", "Scroll an accessible container with ScrollPattern without moving the pointer.", ToolSchema.Object(scrollProperties, "deltaY"), args =>
        {
            var app = AppTools.TryResolveApp(args);
            var element = UiAutomationService.HasSelector(args) || UiAutomationService.String(args, "elementId") is not null
                ? automation.ResolveElement(app, args)
                : automation.RootFor(AppTools.ResolveApp(args), UiAutomationService.Int(args, "windowIndex", 0, 0, 100));
            var scrollable = FindScrollable(element) ?? throw new InvalidOperationException("No ScrollPattern container found.");
            var delta = Number(args, "deltaY");
            var steps = Math.Clamp((int)Math.Round(Math.Abs(delta)), 1, 50);
            var vertical = delta >= 0 ? ScrollAmount.SmallIncrement : ScrollAmount.SmallDecrement;
            for (var i = 0; i < steps; i++) scrollable.Scroll(ScrollAmount.NoAmount, vertical);
            return ToolResult.Json(new JsonObject { ["success"] = true, ["method"] = "uia-scroll" });
        });

        var scrollUntil = ToolSchema.SelectorProperties(includeElementId: false, includeWeb: false, scopeDefault: "window");
        scrollUntil["maxScrolls"] = ToolSchema.Integer("Maximum small scroll increments.", 20, 1, 100);
        scrollUntil["direction"] = ToolSchema.String("Scroll direction.", "down", ["down", "up"]);
        scrollUntil["timeout"] = ToolSchema.Number("Overall timeout in seconds.", 20);
        scrollUntil["foreground"] = ToolSchema.Boolean("Allow foreground fallback if needed.", false);
        registry.Register("scroll_until_visible", "Scroll the target window until a matching element is onscreen.", ToolSchema.Object(scrollUntil), args =>
        {
            var app = AppTools.ResolveApp(args);
            var root = automation.RootFor(app, UiAutomationService.Int(args, "windowIndex", 0, 0, 100));
            var scrollable = FindScrollable(root) ?? throw new InvalidOperationException("No ScrollPattern container found.");
            var max = UiAutomationService.Int(args, "maxScrolls", 20, 1, 100);
            var timeoutMs = (long)(UiAutomationService.OptionalTimeoutSeconds(args, 20.0) * 1000.0);
            var stopwatch = Stopwatch.StartNew();
            var direction = UiAutomationService.String(args, "direction") == "up" ? ScrollAmount.SmallDecrement : ScrollAmount.SmallIncrement;
            for (var i = 0; i <= max; i++)
            {
                var matches = automation.Find(app, args, UiAutomationService.Int(args, "windowIndex", 0, 0, 100));
                if (matches.Count > 0 && matches[0]?["offscreen"]?.GetValue<bool>() == false)
                    return ToolResult.Json(new JsonObject { ["success"] = true, ["scrolls"] = i, ["element"] = matches[0]?.DeepClone() });
                if (i < max && stopwatch.ElapsedMilliseconds < timeoutMs) scrollable.Scroll(ScrollAmount.NoAmount, direction);
                else break;
            }
            return ToolResult.Error($"Element did not become visible after {max} scrolls.");
        });
    }

    private static List<string> SupportedActions(AutomationElement element)
    {
        var actions = new List<string>();
        if (element.TryGetCurrentPattern(InvokePattern.Pattern, out _)) actions.Add("Invoke");
        if (element.TryGetCurrentPattern(TogglePattern.Pattern, out _)) actions.Add("Toggle");
        if (element.TryGetCurrentPattern(SelectionItemPattern.Pattern, out _))
        {
            actions.Add("Select");
            actions.Add("AddToSelection");
            actions.Add("RemoveFromSelection");
        }
        if (element.TryGetCurrentPattern(ExpandCollapsePattern.Pattern, out _))
        {
            actions.Add("Expand");
            actions.Add("Collapse");
        }
        if (element.TryGetCurrentPattern(RangeValuePattern.Pattern, out _))
        {
            actions.Add("Increment");
            actions.Add("Decrement");
        }
        if (element.TryGetCurrentPattern(ScrollItemPattern.Pattern, out _)) actions.Add("ScrollIntoView");
        if (element.TryGetCurrentPattern(WindowPattern.Pattern, out _)) actions.Add("Close");
        return actions;
    }

    private static string ActionGloss(string action) => action switch
    {
        "Invoke" => "activate it, the way a click would",
        "Toggle" => "flip its checked state",
        "Select" => "select this item, replacing the current selection",
        "AddToSelection" => "add this item to the current selection",
        "RemoveFromSelection" => "remove this item from the current selection",
        "Expand" => "open it (tree nodes, combo boxes, menus)",
        "Collapse" => "close it",
        "Increment" => "step the value up (sliders, spinners)",
        "Decrement" => "step the value down (sliders, spinners)",
        "ScrollIntoView" => "scroll its container until it is on screen",
        "Close" => "close the window",
        _ => "app-defined action"
    };

    private static void PerformAction(AutomationElement element, string action)
    {
        switch (action)
        {
            case "Invoke":
                ((InvokePattern)element.GetCurrentPattern(InvokePattern.Pattern)).Invoke();
                break;
            case "Toggle":
                ((TogglePattern)element.GetCurrentPattern(TogglePattern.Pattern)).Toggle();
                break;
            case "Select":
                ((SelectionItemPattern)element.GetCurrentPattern(SelectionItemPattern.Pattern)).Select();
                break;
            case "AddToSelection":
                ((SelectionItemPattern)element.GetCurrentPattern(SelectionItemPattern.Pattern)).AddToSelection();
                break;
            case "RemoveFromSelection":
                ((SelectionItemPattern)element.GetCurrentPattern(SelectionItemPattern.Pattern)).RemoveFromSelection();
                break;
            case "Expand":
                ((ExpandCollapsePattern)element.GetCurrentPattern(ExpandCollapsePattern.Pattern)).Expand();
                break;
            case "Collapse":
                ((ExpandCollapsePattern)element.GetCurrentPattern(ExpandCollapsePattern.Pattern)).Collapse();
                break;
            case "Increment":
            case "Decrement":
            {
                var range = (RangeValuePattern)element.GetCurrentPattern(RangeValuePattern.Pattern);
                var info = range.Current;
                var step = info.SmallChange > 0 ? info.SmallChange : (info.Maximum - info.Minimum) / 100.0;
                var target = action == "Increment" ? info.Value + step : info.Value - step;
                range.SetValue(Math.Clamp(target, info.Minimum, info.Maximum));
                break;
            }
            case "ScrollIntoView":
                ((ScrollItemPattern)element.GetCurrentPattern(ScrollItemPattern.Pattern)).ScrollIntoView();
                break;
            case "Close":
                ((WindowPattern)element.GetCurrentPattern(WindowPattern.Pattern)).Close();
                break;
            default:
                throw new InvalidOperationException($"Unhandled action '{action}'.");
        }
    }

    private static ScrollPattern? FindScrollable(AutomationElement start)
    {
        if (start.TryGetCurrentPattern(ScrollPattern.Pattern, out var own) && own is ScrollPattern ownPattern)
            return ownPattern;
        var found = start.FindFirst(TreeScope.Descendants, new PropertyCondition(AutomationElement.IsScrollPatternAvailableProperty, true));
        if (found is not null && found.TryGetCurrentPattern(ScrollPattern.Pattern, out var nested) && nested is ScrollPattern nestedPattern)
            return nestedPattern;
        return null;
    }

    private static double Number(JsonObject args, string name)
    {
        if (args[name] is JsonValue value)
        {
            if (value.TryGetValue<double>(out var number)) return number;
            if (value.TryGetValue<int>(out var integer)) return integer;
        }
        throw new InvalidOperationException($"Missing {name}.");
    }
}
