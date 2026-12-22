import Foundation

enum DeepgramSocketEvent {
    case opened
    case message(Data)
    case closed(Int)
    case requestFailed(Error)
}

@MainActor
protocol DeepgramSocket: AnyObject {
    func connect(query: [URLQueryItem], event: @escaping @MainActor (DeepgramSocketEvent) -> Void)
    func send(_ message: URLSessionWebSocketTask.Message, completion: @escaping @MainActor (Bool) -> Void)
    func close()
}

/// One transport per attempt. The stream owns retries and serialization.
@MainActor
final class SpeecharaLiveSocket: NSObject, DeepgramSocket, URLSessionWebSocketDelegate {
    private let endpoint: String

    init(endpoint: String = "/api/stt/deepgram/live") {
        self.endpoint = endpoint
        super.init()
    }

    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var reader: Task<Void, Never>?
    private var event: (@MainActor (DeepgramSocketEvent) -> Void)?

    func connect(query: [URLQueryItem], event: @escaping @MainActor (DeepgramSocketEvent) -> Void) {
        self.event = event
        reader = Task {
            let request: URLRequest
            do {
                request = try await SpeecharaBackendProxyService().makeWebSocketRequest(
                    path: endpoint, queryItems: query
                )
            } catch {
                self.event?(.requestFailed(error))
                return
            }
            guard !Task.isCancelled else { return }
            let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
            self.session = session
            let socket = session.webSocketTask(with: request)
            self.socket = socket
            socket.resume()
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    switch message {
                    case .string(let text): self.event?(.message(Data(text.utf8)))
                    case .data(let data): self.event?(.message(data))
                    @unknown default: break
                    }
                }
            } catch {
                self.event?(.closed(socket.closeCode.rawValue))
            }
        }
    }

    nonisolated func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?
    ) {
        DispatchQueue.main.async { self.event?(.opened) }
    }

    nonisolated func urlSession(
        _ session: URLSession, webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?
    ) {
        DispatchQueue.main.async { self.event?(.closed(closeCode.rawValue)) }
    }

    func send(_ message: URLSessionWebSocketTask.Message, completion: @escaping @MainActor (Bool) -> Void) {
        guard let socket else { return completion(false) }
        socket.send(message) { error in
            DispatchQueue.main.async { completion(error == nil) }
        }
    }

    func close() {
        event = nil
        reader?.cancel()
        reader = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
    }
}
