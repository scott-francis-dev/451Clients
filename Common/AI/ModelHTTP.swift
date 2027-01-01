//
//  ModelHTTP.swift
//  Common
//
//  What the two HTTP adapters share: sending with retries, reading Server-Sent Events, and
//  whether a base URL is this machine.
//

import Foundation

enum ModelHTTP {
    /// Statuses worth another try: rate limited, overloaded, or a server fault.
    static func retryable(_ status: Int) -> Bool { status == 429 || status == 408 || status >= 500 }

    /// Sends, retrying a retryable status up to `retries` times with `retry-after` or backoff.
    /// Returns the bytes of a 2xx answer; throws `.rejected` with the server's message otherwise.
    static func send(_ req: URLRequest, session: URLSession, retries: Int = 2,
                     message: (Data) -> String?) async throws -> Data {
        var attempt = 0
        while true {
            let (data, response) = try await transport { try await session.data(for: req) }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) { return data }
            if retryable(status), attempt < retries {
                try await Task.sleep(nanoseconds: delay(response, attempt: attempt))
                attempt += 1
                continue
            }
            throw LanguageModelFailure.rejected(status: status, message: message(data) ?? String(decoding: data.prefix(300), as: UTF8.self))
        }
    }

    /// Opens a stream, with the same retries before the first byte; the lines of a 2xx answer.
    static func lines(_ req: URLRequest, session: URLSession, retries: Int = 2,
                      message: (Data) -> String?) async throws -> AsyncLineSequence<URLSession.AsyncBytes> {
        var attempt = 0
        while true {
            let (bytes, response) = try await transport { try await session.bytes(for: req) }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status) { return bytes.lines }
            var body = Data()
            for try await b in bytes { body.append(b); if body.count > 4096 { break } }
            if retryable(status), attempt < retries {
                try await Task.sleep(nanoseconds: delay(response, attempt: attempt))
                attempt += 1
                continue
            }
            throw LanguageModelFailure.rejected(status: status, message: message(body) ?? String(decoding: body.prefix(300), as: UTF8.self))
        }
    }

    static func transport<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch let e as URLError {
            throw LanguageModelFailure.unavailable(e.localizedDescription)
        }
    }

    static func delay(_ response: URLResponse, attempt: Int) -> UInt64 {
        let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "retry-after").flatMap(Double.init)
        let seconds = min(header ?? Double(1 << attempt), 20)
        return UInt64(seconds * 1_000_000_000)
    }

    /// The JSON after `data:` on an SSE line, or nil for any other line.
    static func eventData(_ line: String) -> String? {
        guard line.hasPrefix("data:") else { return nil }
        return String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
    }

    /// True for a base URL on this machine, whose prompts never leave it.
    static func isLoopback(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "::1" || host.hasPrefix("127.")
    }
}
