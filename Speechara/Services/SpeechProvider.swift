import Foundation

enum SpeechProvider: String, Codable, CaseIterable, Sendable {
    case soniox, openai, gemini, qwen

    var name: String {
        switch self {
        case .soniox: return "Soniox"
        case .openai: return "OpenAI"
        case .gemini: return "Gemini"
        case .qwen: return "Qwen"
        }
    }
    var model: String {
        switch self {
        case .soniox: return "STT-RT-V6"
        case .openai: return "GPT Realtime Translate"
        case .gemini: return "Gemini 4 Live Translate"
        case .qwen: return "Qwen 3.8 LiveTranslate Flash"
        }
    }
}

struct SpeechProviderStatus: Decodable, Equatable, Sendable {
    let provider: SpeechProvider?
    let region: String
    let workspace: String
    let enabled: Bool
    let revision: Int64
    let configured: Bool
    let openAiEnabled: Bool

    func route(target: String) throws -> SpeechRoute {
        guard enabled else { return .standard }
        guard let provider, revision > 0, configured,
              provider != .openai || openAiEnabled else { throw SpeechSettingsError.unavailable }
        guard target != "off" || provider == .soniox else { throw SpeechSettingsError.needsTranslation }
        return .personal(provider, revision, target)
    }
}

enum SpeechSettingsError: Error {
    case changed, invalid, unavailable, needsTranslation
}

enum SpeechSettingsAction: Sendable {
    case read
    case save(Int64, SpeechProvider, String, String, String)
    case toggle(Int64, Bool)
    case delete(Int64)

    func request(endpoint: URL) throws -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        switch self {
        case .read: request.httpMethod = "GET"
        case let .save(revision, provider, secret, region, workspace):
            guard endpoint.scheme == "https" || ["localhost", "127.0.0.1", "::1"].contains(endpoint.host) else {
                throw SpeechSettingsError.unavailable
            }
            request.httpMethod = "PUT"
            request.timeoutInterval = 26
            var body: [String: Any] = ["revision": revision, "provider": provider.rawValue,
                                       "secret": secret.trimmingCharacters(in: .whitespacesAndNewlines)]
            if provider == .qwen {
                body["region"] = region
                body["workspace"] = workspace.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        case let .toggle(revision, enabled):
            request.httpMethod = "PATCH"
            request.httpBody = try JSONSerialization.data(withJSONObject: ["revision": revision, "enabled": enabled])
        case let .delete(revision):
            request.httpMethod = "DELETE"
            request.url = endpoint.appending(queryItems: [.init(name: "revision", value: String(revision))])
        }
        return request
    }

    static func decode(_ data: Data, status: Int) throws -> SpeechProviderStatus {
        switch status {
        case 409: throw SpeechSettingsError.changed
        case 400, 422: throw SpeechSettingsError.invalid
        case 200:
            guard let value = try? JSONDecoder().decode(SpeechProviderStatus.self, from: data),
                  value.revision >= 0, !value.enabled || value.provider != nil else {
                throw SpeechSettingsError.unavailable
            }
            return value
        default: throw SpeechSettingsError.unavailable
        }
    }
}

final class SpeechSettingsNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum SpeechRoute: Equatable, Sendable {
    case standard
    case personal(SpeechProvider, Int64, String)
    case fallback

    var provider: SpeechProvider? {
        if case .personal(let provider, _, _) = self { return provider }
        return nil
    }
    var path: String { provider == nil ? "/api/stt/deepgram/live" : "/api/stt/byok/live" }
}

struct ProviderCaption: Decodable, Sendable {
    let original: String
    let translated: String
    let interim: String
    let interimTranslation: String
}
