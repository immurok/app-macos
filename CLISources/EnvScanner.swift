/*
 * EnvScanner.swift - .env file parser and imk:// reference resolver
 *
 * Parses .env files and resolves imk:// references via CLIClient.
 */

import Foundation

struct EnvScanner {

    static func parseEnvFile(at path: String) throws -> [(key: String, value: String)] {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CLIError.serverError("Cannot open environment file") }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= 65536 else { throw CLIError.serverError("Invalid environment file") }
        let data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: 65537) ?? Data()
        guard data.count == info.st_size,
              data.count <= 65536, !data.contains(0), let content = String(data: data, encoding: .utf8)
        else { throw CLIError.serverError("Expected a UTF-8 environment file up to 64 KiB") }
        return try parse(content)
    }

    static func parse(_ text: String) throws -> [(key: String, value: String)] {
        try text.components(separatedBy: .newlines).enumerated().compactMap { index, raw in
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { return nil }
            let invalid = CLIError.serverError("Invalid environment entry at line \(index + 1)")
            if line.hasPrefix("export ") || line.hasPrefix("export\t") {
                line = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            }
            guard !line.utf8.contains(0), let eq = line.firstIndex(of: "=") else { throw invalid }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            guard key.range(of: #"^[a-zA-Z_][a-zA-Z_0-9]*$"#, options: .regularExpression) != nil else { throw invalid }
            let rest = line[line.index(after: eq)...]
            let value = rest.trimmingCharacters(in: .whitespaces)
            if let quote = value.first, quote == "'" || quote == "\"" {
                var escaped = false
                for i in value.indices.dropFirst() {
                    if escaped { escaped = false; continue }
                    if quote == "\"", value[i] == "\\" { escaped = true; continue }
                    if value[i] == quote {
                        let tail = value[value.index(after: i)...].trimmingCharacters(in: .whitespaces)
                        guard tail.isEmpty || tail.hasPrefix("#") else { throw invalid }
                        return (key, String(value[value.index(after: value.startIndex)..<i]))
                    }
                }
                throw invalid
            }
            let end = rest.indices.first { rest[$0] == "#" && $0 > rest.startIndex && rest[rest.index(before: $0)].isWhitespace }
            return (key, rest[..<(end ?? rest.endIndex)].trimmingCharacters(in: .whitespaces))
        }
    }

    /// Resolve all imk:// references in an environment dictionary
    /// Returns the resolved environment and any errors encountered
    static func resolveReferences(_ env: inout [String: String]) throws {
        let prefix = "imk://"

        for (key, value) in env {
            guard value.hasPrefix(prefix) else { continue }

            // Parse imk://category/name
            let ref = String(value.dropFirst(prefix.count))
            let parts = ref.split(separator: "/", maxSplits: 1)
            guard parts.count == 2 else {
                throw ResolveError.invalidReference(value)
            }

            let category = String(parts[0])
            let name = String(parts[1])

            // Send GET command
            let response = try CLIClient.send("GET:\(category):\(name)")

            if let error = CLIClient.checkError(response) {
                throw ResolveError.serverError(key: key, ref: value, error: error)
            }

            // Strip "OK:" prefix
            guard response.hasPrefix("OK:") else {
                throw ResolveError.unexpectedResponse(response)
            }

            env[key] = String(response.dropFirst(3))
        }
    }
}

enum ResolveError: Error, CustomStringConvertible {
    case invalidReference(String)
    case serverError(key: String, ref: String, error: String)
    case unexpectedResponse(String)

    var description: String {
        switch self {
        case .invalidReference(let ref):
            return "Invalid reference: \(ref) (expected imk://category/name)"
        case .serverError(let key, let ref, let error):
            return "Failed to resolve \(key)=\(ref): \(error)"
        case .unexpectedResponse(let resp):
            return "Unexpected server response: \(resp)"
        }
    }
}
