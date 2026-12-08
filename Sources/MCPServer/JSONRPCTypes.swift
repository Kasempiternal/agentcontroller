@_exported import CoreJSON
import Foundation

// MARK: - JSON-RPC ID

public enum JSONRPCId: Sendable, Hashable {
    case string(String)
    case int(Int)
}

extension JSONRPCId: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.typeMismatch(
                JSONRPCId.self,
                .init(codingPath: decoder.codingPath, debugDescription: "ID must be string or int")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .int(let i): try container.encode(i)
        }
    }
}

// MARK: - JSON-RPC Request

public struct JSONRPCRequest: Codable, Sendable {
    public let jsonrpc: String
    public let method: String
    public let params: JSONValue?
    public let id: JSONRPCId?
    /// True when the JSON object explicitly carried an `"id"` key (including `"id": null`).
    /// Distinguishes a JSON-RPC request with `null` id from a notification (which omits `"id"`).
    public let hasID: Bool

    private enum CodingKeys: String, CodingKey { case jsonrpc, method, params, id }

    public init(method: String, params: JSONValue? = nil, id: JSONRPCId? = nil, hasID: Bool? = nil) {
        self.jsonrpc = "2.0"
        self.method = method
        self.params = params
        self.id = id
        self.hasID = hasID ?? (id != nil)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.jsonrpc = try container.decode(String.self, forKey: .jsonrpc)
        self.method = try container.decode(String.self, forKey: .method)
        self.params = try container.decodeIfPresent(JSONValue.self, forKey: .params)
        if container.contains(.id) {
            self.hasID = true
            if try container.decodeNil(forKey: .id) {
                self.id = nil
            } else {
                self.id = try container.decode(JSONRPCId.self, forKey: .id)
            }
        } else {
            self.hasID = false
            self.id = nil
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        try container.encode(method, forKey: .method)
        try container.encodeIfPresent(params, forKey: .params)
        if hasID {
            if let id { try container.encode(id, forKey: .id) } else { try container.encodeNil(forKey: .id) }
        }
    }
}

// MARK: - JSON-RPC Error

public struct JSONRPCError: Codable, Sendable {
    public let code: Int
    public let message: String
    public let data: JSONValue?

    public init(code: Int, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }

    public static let parseError = JSONRPCError(code: -32700, message: "Parse error")
    public static let invalidRequest = JSONRPCError(code: -32600, message: "Invalid Request")
    public static let methodNotFound = JSONRPCError(code: -32601, message: "Method not found")
    public static let invalidParams = JSONRPCError(code: -32602, message: "Invalid params")
    public static let internalError = JSONRPCError(code: -32603, message: "Internal error")
}

// MARK: - JSON-RPC Response

public struct JSONRPCResponse: Codable, Sendable {
    public let jsonrpc: String
    public let result: JSONValue?
    public let error: JSONRPCError?
    public let id: JSONRPCId?

    private enum CodingKeys: String, CodingKey { case jsonrpc, result, error, id }

    /// Hand-written so an absent id is emitted as `"id":null`.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        try container.encodeIfPresent(result, forKey: .result)
        try container.encodeIfPresent(error, forKey: .error)
        if let id { try container.encode(id, forKey: .id) } else { try container.encodeNil(forKey: .id) }
    }

    public init(result: JSONValue, id: JSONRPCId?) {
        self.jsonrpc = "2.0"
        self.result = result
        self.error = nil
        self.id = id
    }

    public init(error: JSONRPCError, id: JSONRPCId?) {
        self.jsonrpc = "2.0"
        self.result = nil
        self.error = error
        self.id = id
    }

    public static func success(_ result: JSONValue, id: JSONRPCId?) -> JSONRPCResponse {
        JSONRPCResponse(result: result, id: id)
    }

    public static func failure(_ error: JSONRPCError, id: JSONRPCId?) -> JSONRPCResponse {
        JSONRPCResponse(error: error, id: id)
    }
}
