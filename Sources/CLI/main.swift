import CLICore
import CoreJSON
import Foundation

/// `agentcontroller`: drive the running AgentController app from a shell without an MCP
/// client in the loop. Same 52 tools, same Focus Guard, same permissions grant.
///
/// Exit codes: 0 for success, 1 for tool-reported failure (`isError`), 2 for usage/transport error.
enum Exit: Int32 {
    case ok = 0
    case toolFailed = 1
    case usage = 2
}

func fail(_ message: String, _ code: Exit = .usage) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code.rawValue)
}

let usage = """
agentcontroller: drive native apps from the shell through the AgentController app.

USAGE
  agentcontroller <tool> [key=value ...]   call a tool
  agentcontroller tools [filter]           list tools (optionally filtered by substring)
  agentcontroller describe <tool>          show one tool's description and parameters
  agentcontroller status                   check the app is running and permissions are granted
  agentcontroller mcp                      stdio MCP bridge for an MCP client's server config
  agentcontroller install-claude [--check | --uninstall]
                                           set up Claude Code (MCP servers, rule, hook, skill)
  agentcontroller install-antigravity [--check | --uninstall]
                                           set up Antigravity (MCP servers, rule, focus-guard hook)

ARGUMENTS
  key=value      typed from the tool's own schema, so app=1234 stays the string a PID needs
  key:=<json>    literal JSON, for arrays and objects: menuPath:='["File","Open..."]'

OPTIONS
  -o, --out <file>   write a screenshot to <file> instead of a temp path
  --json             print the raw MCP result instead of the unwrapped payload
  -h, --help         this text

EXAMPLES
  agentcontroller list_apps
  agentcontroller snapshot app=com.apple.TextEdit
  agentcontroller click app=com.apple.TextEdit role=AXButton title=Save
  agentcontroller navigate_menu app=com.apple.TextEdit menuPath:='["Format","Make Plain Text"]'
  agentcontroller screenshot_window app=com.apple.Safari -o shot.jpg
  agentcontroller assert_visible app=com.example.App labelContains=Welcome && echo PASS

Every tool is background-safe by default: driving an app from here does not take your
focus, move your cursor, or change your frontmost window.
"""

let parsed: CLICommand
do {
    parsed = try CLICommand.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    fail("\(error)")
}

if parsed.showHelp {
    print(usage)
    exit(Exit.ok.rawValue)
}

let command = parsed.command
let rest = parsed.rest
let outputPath = parsed.outputPath
let rawJSON = parsed.rawJSON

func connect() -> Endpoint {
    do { return try Endpoint.discover() } catch { fail("\(error)") }
}

func printJSON(_ value: Any) {
    if let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
       let text = String(data: data, encoding: .utf8) {
        print(text)
    } else {
        print(value)
    }
}

func listTools(_ endpoint: Endpoint, filter: String?) {
    let tools: [[String: Any]]
    do { tools = try endpoint.tools() } catch { fail("\(error)") }
    let matching = tools.filter { tool in
        guard let filter else { return true }
        let name = tool["name"] as? String ?? ""
        let description = tool["description"] as? String ?? ""
        return name.localizedCaseInsensitiveContains(filter)
            || description.localizedCaseInsensitiveContains(filter)
    }.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }

    guard !matching.isEmpty else { fail("No tool matches '\(filter ?? "")'.", .toolFailed) }
    for tool in matching {
        let name = tool["name"] as? String ?? "?"
        let summary = CLICommand.summarize(tool["description"] as? String ?? "")
        print("\(name.padding(toLength: max(24, name.count + 1), withPad: " ", startingAt: 0))\(summary)")
    }
}

func describeTool(_ endpoint: Endpoint, name: String) {
    let tools: [[String: Any]]
    do { tools = try endpoint.tools() } catch { fail("\(error)") }
    let names = tools.compactMap { $0["name"] as? String }
    guard let tool = tools.first(where: { ($0["name"] as? String) == name }) else {
        fail("\(Arguments.Failure.unknownTool(name, suggestions: Arguments.suggestions(for: name, among: names)))")
    }
    print(name)
    print("")
    print(tool["description"] as? String ?? "")
    print("")
    guard let schema = tool["inputSchema"] as? [String: Any],
          let properties = schema["properties"] as? [String: Any], !properties.isEmpty else {
        print("No parameters.")
        return
    }
    let required = Set((schema["required"] as? [String] ?? []))
    for key in properties.keys.sorted() {
        let property = properties[key] as? [String: Any] ?? [:]
        let type = property["type"] as? String ?? "any"
        let mark = required.contains(key) ? "*" : " "
        let description = property["description"] as? String ?? ""
        print("  \(mark) \(key.padding(toLength: max(20, key.count + 1), withPad: " ", startingAt: 0))\(type)  \(description)")
    }
    print("\n  * required")
}

func status(_ endpoint: Endpoint) {
    do {
        let result = try endpoint.call(method: "tools/call", params: [
            "name": "check_permissions", "arguments": [:],
        ])
        print("AgentController is running on 127.0.0.1:\(endpoint.port)")
        let content = result["content"] as? [[String: Any]] ?? []
        for item in content where item["type"] as? String == "text" {
            if let text = item["text"] as? String,
               let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
                printJSON(parsed)
            }
        }
        exit(Exit.ok.rawValue)
    } catch { fail("\(error)") }
}

func runInstaller(kitName: String, homeKitDir: URL, resourceSubpath: String, fallbackHint: String) -> Never {
    let appCandidates = AgentControllerPaths.installedAppPaths().map {
        "\($0)/Contents/Resources/\(resourceSubpath)/install.sh"
    }
    let candidates = [homeKitDir.appendingPathComponent("install.sh").path] + appCandidates
    guard let script = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
        fail("The \(kitName) kit is not installed. Launch AgentController once, or run \(fallbackHint) from a checkout.")
    }
    let argv = ["/bin/bash", script] + rest
    var cArgs = argv.map { strdup($0) } + [nil]
    execv("/bin/bash", &cArgs)
    fail("Could not run \(script): \(String(cString: strerror(errno)))")
}

func present(_ result: [String: Any], outputPath: String?) -> Exit {
    let isError = result["isError"] as? Bool ?? false
    let content = result["content"] as? [[String: Any]] ?? []

    for item in content {
        switch item["type"] as? String {
        case "image":
            guard let base64 = item["data"] as? String, let bytes = Data(base64Encoded: base64) else {
                print("(image block was not decodable)")
                continue
            }
            let mime = item["mimeType"] as? String ?? "image/png"
            let suffix = mime.hasSuffix("png") ? "png" : "jpg"
            let path = outputPath ?? CLICommand.uniqueTempImagePath(suffix: suffix)
            do {
                try bytes.write(to: URL(fileURLWithPath: path))
                print("\(path)  (\(bytes.count) bytes, \(mime))")
            } catch {
                return .toolFailed
            }
        default:
            let text = item["text"] as? String ?? ""
            if let parsed = try? JSONSerialization.jsonObject(with: Data(text.utf8)) {
                printJSON(parsed)
            } else {
                print(text)
            }
        }
    }
    return isError ? .toolFailed : .ok
}

switch command {
case "tools":
    listTools(connect(), filter: rest.first)
    exit(Exit.ok.rawValue)

case "describe":
    guard let name = rest.first else { fail("describe needs a tool name") }
    describeTool(connect(), name: name)
    exit(Exit.ok.rawValue)

case "status":
    status(connect())

case "install-claude":
    runInstaller(
        kitName: "Claude Code",
        homeKitDir: AgentControllerPaths.claudeKitDir(),
        resourceSubpath: "claude",
        fallbackHint: "Integrations/claude/install.sh"
    )

case "install-antigravity":
    runInstaller(
        kitName: "Antigravity",
        homeKitDir: AgentControllerPaths.antigravityKitDir(),
        resourceSubpath: "antigravity",
        fallbackHint: "Integrations/antigravity/install.sh"
    )

case "mcp":
    if rest.first == "--check" {
        print("agentcontroller mcp: ok")
        exit(Exit.ok.rawValue)
    }
    MCPBridge().run()

default:
    let endpoint = connect()
    let tools: [[String: Any]]
    do { tools = try endpoint.tools() } catch { fail("\(error)") }
    let names = tools.compactMap { $0["name"] as? String }
    guard let tool = tools.first(where: { ($0["name"] as? String) == command }) else {
        fail("\(Arguments.Failure.unknownTool(command, suggestions: Arguments.suggestions(for: command, among: names)))")
    }

    let arguments: [String: Any]
    do {
        arguments = try Arguments.parse(rest, types: Arguments.declaredTypes(of: tool))
    } catch { fail("\(error)") }

    do {
        let result = try endpoint.call(method: "tools/call", params: [
            "name": command, "arguments": arguments,
        ])
        if rawJSON {
            printJSON(result)
            exit(((result["isError"] as? Bool) == true ? Exit.toolFailed : Exit.ok).rawValue)
        }
        exit(present(result, outputPath: outputPath).rawValue)
    } catch { fail("\(error)", .toolFailed) }
}
