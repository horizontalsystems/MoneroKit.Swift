import Foundation
import GRDB
import HsToolKit

/// A description of an error that is safe to log: it never carries row contents, SQL arguments,
/// file paths (they contain the wallet id), native messages or other associated values.
enum SanitizedError {
    static func description(of error: Error) -> String {
        if let databaseError = error as? DatabaseError {
            // `DatabaseError.description` includes the SQL and its arguments; the SQLite message does not.
            return "DatabaseError(\(databaseError.extendedResultCode.rawValue)): \(databaseError.message ?? "no message")"
        }

        let typeName = String(reflecting: type(of: error))

        // Other GRDB errors (e.g. row decoding errors) describe the row they failed on.
        if typeName.hasPrefix("GRDB.") {
            return typeName
        }

        // An enum error: its case name, without associated values.
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum {
            if let caseName = mirror.children.first?.label {
                return "\(typeName).\(caseName)"
            }

            if typeName.hasPrefix("MoneroKit.") {
                // A case without associated values prints as its name. Only for this module's
                // errors: they have no custom description.
                return "\(typeName).\(error)"
            }
        }

        // Foundation errors: domain and code only; their descriptions carry paths and URLs.
        if type(of: error) is NSError.Type {
            let nsError = error as NSError
            return "\(typeName)(\(nsError.domain) \(nsError.code))"
        }

        return typeName
    }
}

/// A node address as scheme, host and port only: user name, password, path and query (which can
/// hold an API token) are dropped. Also takes "host:port" without a scheme.
func redactedAddress(_ address: String) -> String {
    let hasScheme = address.contains("://")
    let url = hasScheme ? address : "http://\(address)"

    guard let components = URLComponents(string: url),
          let host = components.host, !host.isEmpty
    else {
        return "(unreadable address)"
    }

    // Credentials the parser did not take as such ("user:12#x@host", "user:123/secret@host"):
    // the host and port it read are then pieces of them.
    if components.user == nil, url.components(separatedBy: "://").dropFirst().joined().contains("@") {
        return "(unreadable address)"
    }

    var result = hasScheme ? "\(components.scheme ?? "")://" : ""
    result += host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    if let port = components.port {
        result += ":\(port)"
    }
    return result
}

extension Logger {
    /// Logs an error without its contents.
    func storageError(_ error: Error, context: String) {
        self.error(SanitizedError.description(of: error), context: [context], save: true)
    }

    /// Logs a native library error without its message.
    func nativeError(_ error: Error, context: String) {
        self.error(SanitizedError.description(of: error), context: [context])
    }
}
