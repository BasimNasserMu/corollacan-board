import Foundation

enum BoardError: LocalizedError {
    case unauthorized
    case http(Int, String)
    case badReply

    var errorDescription: String? {
        switch self {
        case .unauthorized: return "Wrong admin password."
        case let .http(code, body):
            let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? "The board answered HTTP \(code)." : text
        case .badReply: return "The board sent something unexpected."
        }
    }
}

/// HTTP calls to one board address (corollacan.local, 192.168.4.1, or an IP).
struct BoardClient {
    let host: String

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 5
        c.waitsForConnectivity = false
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    func url(_ path: String) -> URL {
        URL(string: "http://\(host)\(path)")!
    }

    private func request(_ path: String, method: String = "GET", password: String? = nil, timeout: TimeInterval = 5) -> URLRequest {
        var r = URLRequest(url: url(path), timeoutInterval: timeout)
        r.httpMethod = method
        if let password {
            let token = Data("admin:\(password)".utf8).base64EncodedString()
            r.setValue("Basic \(token)", forHTTPHeaderField: "Authorization")
        }
        return r
    }

    private static func check(_ data: Data, _ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw BoardError.badReply }
        if http.statusCode == 401 { throw BoardError.unauthorized }
        guard (200..<300).contains(http.statusCode) else {
            // JSON {"message": ...} from the API, plain text from /update and /rollback
            if let reply = try? decoder.decode(BoardReply.self, from: data) {
                throw BoardError.http(http.statusCode, reply.message)
            }
            throw BoardError.http(http.statusCode, String(decoding: data, as: UTF8.self))
        }
    }

    func get<T: Decodable>(_ path: String, as type: T.Type, password: String? = nil, timeout: TimeInterval = 5) async throws -> T {
        let (data, response) = try await Self.session.data(for: request(path, password: password, timeout: timeout))
        try Self.check(data, response)
        return try Self.decoder.decode(T.self, from: data)
    }

    /// POST form fields; returns the reply body as text.
    @discardableResult
    func post(_ path: String, form: [String: String] = [:], password: String? = nil, timeout: TimeInterval = 8) async throws -> String {
        var r = request(path, method: "POST", password: password, timeout: timeout)
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data(Self.formEncode(form).utf8)
        let (data, response) = try await Self.session.data(for: r)
        try Self.check(data, response)
        if let reply = try? Self.decoder.decode(BoardReply.self, from: data) { return reply.message }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func formEncode(_ form: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return form.sorted { $0.key < $1.key }.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    /// POST /update as multipart (field "firmware"), reporting upload progress 0...1.
    func uploadFirmware(_ image: Data, password: String, progress: @escaping @Sendable (Double) -> Void) async throws -> String {
        let boundary = "corollacan-\(UUID().uuidString)"
        var r = request("/update", method: "POST", password: password, timeout: 180)
        r.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"firmware\"; filename=\"firmware.bin\"\r\n".utf8))
        body.append(Data("Content-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(image)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let delegate = UploadProgress(progress)
        let (data, response) = try await Self.session.upload(for: r, from: body, delegate: delegate)
        try Self.check(data, response)
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private final class UploadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let onProgress: @Sendable (Double) -> Void

    init(_ onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        onProgress(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }
}
