using System.Text.Json.Nodes;

namespace AgentController.Windows.Tools;

internal static class ToolSchema
{
    internal static JsonObject Empty() => Object(new JsonObject());

    internal static JsonObject Object(JsonObject properties, params string[] required) => new()
    {
        ["type"] = "object",
        ["properties"] = properties.DeepClone(),
        ["required"] = new JsonArray(required.Select(v => (JsonNode?)v).ToArray())
    };

    internal static JsonObject String(string description, string? defaultValue = null, string[]? enumValues = null)
    {
        var value = new JsonObject { ["type"] = "string", ["description"] = description };
        if (enumValues is not null) value["enum"] = new JsonArray(enumValues.Select(v => (JsonNode?)v).ToArray());
        if (defaultValue is not null) value["default"] = defaultValue;
        return value;
    }

    internal static JsonObject Boolean(string description, bool? defaultValue = null)
    {
        var value = new JsonObject { ["type"] = "boolean", ["description"] = description };
        if (defaultValue is not null) value["default"] = defaultValue.Value;
        return value;
    }

    internal static JsonObject Integer(string description, int? defaultValue = null, int? minimum = null, int? maximum = null)
    {
        var value = new JsonObject { ["type"] = "integer", ["description"] = description };
        if (defaultValue is not null) value["default"] = defaultValue.Value;
        if (minimum is not null) value["minimum"] = minimum.Value;
        if (maximum is not null) value["maximum"] = maximum.Value;
        return value;
    }

    internal static JsonObject Number(string description, double? defaultValue = null)
    {
        var value = new JsonObject { ["type"] = "number", ["description"] = description };
        if (defaultValue is not null) value["default"] = defaultValue.Value;
        return value;
    }

    internal static JsonObject Array(string description, string itemType = "string") => new()
    {
        ["type"] = "array",
        ["items"] = new JsonObject { ["type"] = itemType },
        ["description"] = description
    };

    internal static JsonObject TargetProperties() => new()
    {
        ["app"] = String("Target bundle ID, app name, PID string, URL, or simulator UDID"),
        ["pid"] = Integer("Numeric process ID alias for app")
    };

    internal static JsonObject AppProperties()
    {
        var props = TargetProperties();
        props["windowIndex"] = Integer("Zero-based top-level window index.", 0, 0, 100);
        return props;
    }

    internal static void Merge(JsonObject target, JsonObject source)
    {
        foreach (var kv in source) target[kv.Key] = kv.Value?.DeepClone();
    }

    internal static JsonObject WebProperties() => new()
    {
        ["url"] = String("Web page URL (routes to browser/CDP/WebKit)"),
        ["browser"] = String("Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default'"),
        ["headless"] = Boolean("When true with a URL, run in an isolated headless Chromium instead of the user's browser", false),
        ["profile"] = String("WebKit only: persistent cookie/storage profile name", "default"),
        ["page"] = String("WebKit only: named page within the profile", "main"),
        ["width"] = Number("WebKit only: viewport width in CSS pixels (1-8000)"),
        ["height"] = Number("WebKit only: viewport height in CSS pixels (1-8000)"),
        ["deviceScaleFactor"] = Number("WebKit only: device pixel ratio (0.5-5)", 2),
        ["colorScheme"] = String("WebKit only: prefers-color-scheme", "light", ["light", "dark", "system"]),
        ["allowFile"] = Boolean("WebKit only: allow loading file: or data: URLs for this call", false),
        ["settleMs"] = Number("WebKit only: extra milliseconds to wait after load", 300),
        ["reload"] = Boolean("WebKit only: force reload even when already on the URL", false)
    };

    internal static JsonObject SelectorProperties(bool includeElementId = true, bool includeWeb = false, string scopeDefault = "app")
    {
        var properties = TargetProperties();
        if (includeElementId)
            properties["elementId"] = String("Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted");
        properties["role"] = String("Windows control type or compatible AX/ARIA role (e.g. 'AXButton', 'button', 'Edit').");
        properties["title"] = String("Exact accessible Name/title.");
        properties["titleContains"] = String("Case-insensitive substring of accessible Name/title.");
        properties["identifier"] = String("Exact Windows AutomationId or DOM id/data-testid.");
        properties["value"] = String("Exact accessible value converted to text.");
        properties["description"] = String("Exact HelpText/description.");
        properties["descriptionContains"] = String("Case-insensitive HelpText substring.");
        properties["labelContains"] = String("Case-insensitive substring across Name, HelpText, AutomationId, and value.");
        properties["index"] = Integer("Zero-based index among selector matches.", null, 0, 5000);
        properties["scope"] = String($"Search scope: 'window' or 'app'. Default '{scopeDefault}'", scopeDefault, ["window", "app"]);
        properties["includeMenus"] = Boolean("Include menu bar items in app-scoped AX searches", false);
        if (includeWeb) Merge(properties, WebProperties());
        return properties;
    }

    internal static JsonObject CaptureProperties(bool includeFullPage = false)
    {
        var props = new JsonObject
        {
            ["format"] = String("Image format: 'jpeg' (default) or 'png'", "jpeg", ["jpeg", "png"]),
            ["maxLongestSide"] = Integer("Maximum pixel dimension on the longest edge (default 1280)", 1280, 1),
            ["quality"] = Number("JPEG quality 0.1-1.0 (default 0.75)", 0.75),
            ["outputPath"] = String("Optional file path to save the screenshot directly on disk instead of returning inline base64")
        };
        if (includeFullPage)
            props["fullPage"] = Boolean("Capture the full scrollable document on WebKit and CDP targets", false);
        return props;
    }
}
