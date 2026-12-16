import Foundation
import Network
import Synchronization

/// A minimal TCP client for sending hand-written HTTP (forged Host headers, pipelining,
/// oversized bodies) that URLSession won't produce.
final class RawClient: Sendable {
    struct Response {
        var status: Int
        var headers: [String: String]
        var body: String
    }

    struct ClientError: Error {
        var message: String
    }

    private let connection: NWConnection
    private let queue = DispatchQueue(label: "raw-client")
    private let buffer = Mutex(Data())

    init(host: String = "127.0.0.1", port: UInt16) {
        connection = NWConnection(
            host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port) ?? .any, using: .tcp)
    }

    func connect() async throws {
        let result: Result<Void, ClientError> = await withCheckedContinuation { continuation in
            let once = Mutex(Optional(continuation))
            connection.stateUpdateHandler = { state in
                let outcome: Result<Void, ClientError>?
                switch state {
                case .ready: outcome = .success(())
                case .failed(let error), .waiting(let error):
                    outcome = .failure(ClientError(message: "\(error)"))
                case .cancelled: outcome = .failure(ClientError(message: "cancelled"))
                default: outcome = nil
                }
                if let outcome, let continuation = once.withLock({ $0.take() }) {
                    continuation.resume(returning: outcome)
                }
            }
            connection.start(queue: queue)
        }
        try result.get()
    }

    func send(_ text: String) async throws {
        try await send(Data(text.utf8))
    }

    func send(_ data: Data) async throws {
        let error: NWError? = await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { continuation.resume(returning: $0) })
        }
        if let error { throw error }
    }

    /// Reads one chunk; `nil` at end of stream.
    private func receiveChunk() async -> Data? {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                if let data, !data.isEmpty {
                    continuation.resume(returning: data)
                } else if isComplete || error != nil {
                    continuation.resume(returning: nil)
                } else {
                    continuation.resume(returning: Data())
                }
            }
        }
    }

    /// Reads one Content-Length-framed response (or everything up to EOF for streams).
    func response() async throws -> Response {
        while true {
            if let response = takeResponse() { return response }
            guard let chunk = await receiveChunk() else {
                let rest = buffer.withLock { $0 }
                if let response = Self.parse(rest, allowEOF: true) {
                    buffer.withLock { $0 = Data() }
                    return response.0
                }
                throw ClientError(message: "connection closed")
            }
            buffer.withLock { $0.append(chunk) }
        }
    }

    /// Whether the server closes the connection without sending anything more.
    func closedByServer() async -> Bool {
        while let chunk = await receiveChunk() {
            if !chunk.isEmpty { return false }
        }
        return true
    }

    func close() {
        connection.cancel()
    }

    private func takeResponse() -> Response? {
        buffer.withLock { data in
            guard let (response, consumed) = Self.parse(data, allowEOF: false) else { return nil }
            data.removeFirst(consumed)
            return response
        }
    }

    private static func parse(_ data: Data, allowEOF: Bool) -> (Response, Int)? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let status = Int(lines.removeFirst().split(separator: " ")[1]) ?? 0
        var headers: [String: String] = [:]
        for line in lines {
            let parts = line.split(separator: ":", maxSplits: 1)
            headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        let bodyStart = end.upperBound - data.startIndex
        if let length = headers["content-length"].flatMap(Int.init) {
            guard data.count - bodyStart >= length else { return nil }
            let body = String(decoding: data.dropFirst(bodyStart).prefix(length), as: UTF8.self)
            return (Response(status: status, headers: headers, body: body), bodyStart + length)
        }
        guard allowEOF else { return nil }
        return (
            Response(
                status: status, headers: headers, body: String(decoding: data.dropFirst(bodyStart), as: UTF8.self)),
            data.count
        )
    }
}
