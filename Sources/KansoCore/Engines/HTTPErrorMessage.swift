import Foundation

/// Shared tail of the provider error-body parsers: the first non-empty
/// JSON field, else the body as text when it is not blank, else a generic
/// message. Each provider keeps its own field list and status-code wording.
enum HTTPErrorMessage {
    static func firstAvailable(_ fields: [String?], body: Data, statusCode: Int) -> String {
        for field in fields {
            if let field, !field.isEmpty { return field }
        }
        if let text = String(data: body, encoding: .utf8), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        return "Unknown error (HTTP \(statusCode))"
    }
}
