// SPDX-License-Identifier: Apache-2.0
// Adapted from the TuneBuds manifest formats documented by CyanBridge.
import Foundation
import ImageIO

struct Gallery {
    static func isPhoto(_ name: String) -> Bool {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        return (name.lowercased().hasSuffix(".jpg") || name.lowercased().hasSuffix(".jpeg"))
            && !parts.contains { $0.isEmpty || $0 == "." || $0 == ".." }
            && name.rangeOfCharacter(from: .controlCharacters) == nil
            && !name.contains("\\") && !name.contains(":")
    }

    static func parse(_ data: Data) throws -> [String] {
        guard var text = String(data: data, encoding: .utf8) else {
            throw ReFrameError.invalid("Expected UTF-8 media.config.")
        }
        if text.uppercased().hasPrefix("HTTP/") {
            text = text.replacingOccurrences(of: "\r\n", with: "\n")
            if let separator = text.range(of: "\n\n") { text = String(text[separator.upperBound...]) }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.hasPrefix("<") else { throw ReFrameError.invalid("Received a web page instead of media.config.") }
        let names: [String]
        if text.hasPrefix("[") || text.hasPrefix("{") {
            let root = try JSONSerialization.jsonObject(with: Data(text.utf8))
            guard let items = root as? [Any] ?? (root as? [String: Any])?["files"] as? [Any] else {
                throw ReFrameError.invalid("Unknown media.config format.")
            }
            names = items.compactMap { $0 as? String ?? ($0 as? [String: Any])?["name"] as? String }
        } else {
            names = text.components(separatedBy: .newlines)
        }
        var seen = Set<String>()
        return names.compactMap {
            let name = String($0.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\\", with: "/").drop(while: { $0 == "/" }))
            return isPhoto(name) && seen.insert(name).inserted ? name : nil
        }
    }

    static func select(_ names: [String], requested: String?) throws -> String {
        if let requested {
            guard names.contains(requested) else { throw ReFrameError.invalid("Photo is not in media.config.") }
            return requested
        }
        guard let first = names.first else {
            throw ReFrameError.invalid("No JPEGs on the glasses. Use the shutter or reframe snap first.")
        }
        if names.count == 1 { return first }
        let timed = names.compactMap { name -> (String, String)? in
            guard let range = name.range(of: "20[0-9]{12,15}", options: .regularExpression) else { return nil }
            return (String(name[range]), name)
        }
        guard timed.count == names.count, let newest = timed.max(by: { $0.0 < $1.0 }),
              timed.filter({ $0.0 == newest.0 }).count == 1 else {
            throw ReFrameError.invalid("Cannot tell which photo is newest. Run photos, then specify --name.")
        }
        return newest.1
    }

    let server: CameraEndpoint
    var testProtocol: URLProtocol.Type? = nil
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private func get(_ name: String, limit: Int) async throws -> Data {
        let url = try server.file(name)
        let config = URLSessionConfiguration.ephemeral
        if let testProtocol { config.protocolClasses = [testProtocol] }
        config.connectionProxyDictionary = [:]
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("TSClient/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("close", forHTTPHeaderField: "Connection")
        let (stream, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw ReFrameError.connection("Camera HTTP request failed (status \((response as? HTTPURLResponse)?.statusCode ?? 0)).")
        }
        guard response.expectedContentLength <= limit else { throw ReFrameError.invalid("Camera response too large.") }
        var data = Data()
        for try await byte in stream {
            guard data.count < limit else { throw ReFrameError.invalid("Camera response exceeded limit.") }
            data.append(byte)
        }
        return data
    }

    func list() async throws -> [String] {
        for attempt in 1...3 {
            do { return try Self.parse(await get("media.config", limit: 2 * 1024 * 1024)) }
            catch where attempt < 3 && !Task.isCancelled {
                try await Task.sleep(for: .seconds(1))
            }
        }
        throw ReFrameError.connection("Camera manifest unavailable.")
    }

    func fetch(_ name: String) async throws -> Data {
        let data = try await get(name, limit: 48 * 1024 * 1024)
        guard data.starts(with: [0xff, 0xd8]), data.suffix(2) == Data([0xff,0xd9]), Photo.decodes(data) else {
            throw ReFrameError.invalid("The camera did not return a complete JPEG.")
        }
        return data
    }
}
