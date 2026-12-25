import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct ChatMessage: Codable, Sendable {
    public var role: String
    public var content: String
}

/// Reads one answer from the engine as it is written.
final class ChatStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum Piece: Sendable {
        case text(String)
        case thinking(String)
        /// Tokens written and how many a second, both measured by llama.cpp.
        case done(tokens: Int, perSecond: Double)
        case failed(String)
    }

    private let onPiece: @Sendable (Piece) -> Void
    private var session: URLSession?
    private var buffer = Data()
    private var status = 200
    private var finished = false
    private var tokens = 0
    private var perSecond = 0.0

    init(onPiece: @escaping @Sendable (Piece) -> Void) { self.onPiece = onPiece }

    func start(port: Int, key: String, messages: [ChatMessage]) {
        let setup = URLSessionConfiguration.ephemeral
        setup.connectionProxyDictionary = [:]
        setup.timeoutIntervalForRequest = 3_600
        // One queue with one operation at a time, so pieces arrive in order.
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: setup, delegate: self, delegateQueue: queue)
        self.session = session
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat/completions")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        struct Body: Encodable { var messages: [ChatMessage]; var stream = true }
        request.httpBody = try? JSONEncoder().encode(Body(messages: messages))
        session.dataTask(with: request).resume()
    }

    func cancel() { session?.invalidateAndCancel() }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        status = (response as? HTTPURLResponse)?.statusCode ?? 200
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        guard status == 200 else { return }
        while let end = buffer.firstIndex(of: 10) {
            read(line: buffer[buffer.startIndex..<end])
            buffer = Data(buffer[buffer.index(after: end)...])
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        guard !finished else { return }
        finished = true
        if status != 200 {
            let reply = try? JSONDecoder().decode(Failure.self, from: buffer)
            onPiece(.failed(reply?.error.message.shown ?? "llama.cpp answered with error \(status)."))
        } else if let error, (error as NSError).code != NSURLErrorCancelled {
            onPiece(.failed("The answer stopped early: \(error.localizedDescription)"))
        } else {
            onPiece(.done(tokens: tokens, perSecond: perSecond))
        }
    }

    private struct Failure: Decodable {
        struct Detail: Decodable { var message: String }
        var error: Detail
    }

    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { var content: String?; var reasoning_content: String? }
            var delta: Delta?
        }
        struct Timings: Decodable { var predicted_n: Int?; var predicted_per_second: Double? }
        var choices: [Choice]?
        var timings: Timings?
        var error: Failure.Detail?
    }

    private func read(line: Data) {
        let marker = Data("data: ".utf8)
        guard line.starts(with: marker),
              let chunk = try? JSONDecoder().decode(Chunk.self, from: Data(line.dropFirst(marker.count))) else { return }
        if let error = chunk.error, !finished {
            finished = true
            onPiece(.failed(error.message.shown))
        }
        if let timings = chunk.timings {
            tokens = timings.predicted_n ?? tokens
            perSecond = timings.predicted_per_second ?? perSecond
        }
        if let thought = chunk.choices?.first?.delta?.reasoning_content, !thought.isEmpty { onPiece(.thinking(thought)) }
        if let text = chunk.choices?.first?.delta?.content, !text.isEmpty { onPiece(.text(text)) }
    }
}
