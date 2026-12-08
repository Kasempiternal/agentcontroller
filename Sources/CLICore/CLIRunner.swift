import Foundation

/// Parsed command-line invocation for `agentcontroller`, separated from `main.swift` so
/// flag handling and passthrough subcommands can be unit tested directly.
public struct CLICommand: Equatable, Sendable {
    public let command: String
    public let rest: [String]
    public let outputPath: String?
    public let rawJSON: Bool
    public let showHelp: Bool

    public enum ParseError: Error, Equatable, CustomStringConvertible {
        case missingOutputPath

        public var description: String {
            switch self {
            case .missingOutputPath: return "-o needs a file path"
            }
        }
    }

    /// Subcommands whose trailing arguments (including `-h`, `--json`, `-o`) must be passed
    /// through untouched rather than consumed by the top-level CLI parser.
    private static let passthroughSubcommands: Set<String> = [
        "mcp", "install-claude", "install-antigravity",
    ]

    public static func parse(_ words: [String]) throws -> CLICommand {
        guard !words.isEmpty else {
            return CLICommand(command: "", rest: [], outputPath: nil, rawJSON: false, showHelp: true)
        }

        var outputPath: String?
        var rawJSON = false
        var positional: [String] = []
        var index = 0

        while index < words.count {
            let word = words[index]

            // Once we have seen a passthrough subcommand as the first positional word,
            // forward every remaining flag verbatim.
            if let first = positional.first, passthroughSubcommands.contains(first) {
                positional.append(contentsOf: words[index...])
                break
            }

            switch word {
            case "-h", "--help":
                return CLICommand(command: "", rest: [], outputPath: outputPath, rawJSON: rawJSON, showHelp: true)
            case "--json":
                rawJSON = true
            case "-o", "--out":
                index += 1
                guard index < words.count else { throw ParseError.missingOutputPath }
                outputPath = words[index]
            default:
                positional.append(word)
            }
            index += 1
        }

        guard let command = positional.first else {
            return CLICommand(command: "", rest: [], outputPath: outputPath, rawJSON: rawJSON, showHelp: true)
        }
        return CLICommand(
            command: command,
            rest: Array(positional.dropFirst()),
            outputPath: outputPath,
            rawJSON: rawJSON,
            showHelp: false
        )
    }

    /// Collapses a multi-sentence agent description to a single terminal table line.
    public static func summarize(_ description: String, limit: Int = 96) -> String {
        var sentence = description
        let characters = Array(description)
        for i in 0..<max(0, characters.count - 2) where characters[i] == "." && characters[i + 1] == " " {
            if characters[i + 2].isUppercase {
                sentence = String(characters[0...i])
                break
            }
        }
        guard sentence.count > limit else { return sentence }
        return String(sentence.prefix(limit - 1)) + "..."
    }

    /// Collision-free temporary image path (millisecond timestamp + short UUID suffix).
    public static func uniqueTempImagePath(
        suffix: String,
        directory: URL = FileManager.default.temporaryDirectory,
        now: Date = Date()
    ) -> String {
        let ms = Int64((now.timeIntervalSince1970 * 1000).rounded())
        let tag = UUID().uuidString.prefix(6).lowercased()
        return directory.appendingPathComponent("agentcontroller-\(ms)-\(tag).\(suffix)").path
    }
}
