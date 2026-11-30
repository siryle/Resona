import Darwin
import Foundation
import Network

private final class DLNARelayRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let scheme = request.url?.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            completionHandler(nil)
            return
        }
        var redirected = request
        redirected.setValue(nil, forHTTPHeaderField: "Authorization")
        redirected.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(redirected)
    }
}

@MainActor
final class DLNAMediaRelay {
    private let http: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: DLNARelayRedirectDelegate(), delegateQueue: nil)
    }()
    private var listener: NWListener?
    private var startup: CheckedContinuation<UInt16, Error>?
    private var port: UInt16?
    private var connections: [UUID: NWConnection] = [:]
    private var requests: [UUID: Task<Void, Never>] = [:]
    private var token = UUID().uuidString
    private var track: Track?
    private var audio: URL?
    private var cover: URL?
    private var session: Session?

    deinit {
        listener?.cancel()
        connections.values.forEach { $0.cancel() }
        http.invalidateAndCancel()
    }

    func prepare(track: Track, audio: URL?, cover: URL?, session: Session?, target: URL) async throws -> (URL, URL?) {
        guard audio != nil || session != nil else { throw APIError.message("请连接服务器，或先下载歌曲再投送至音箱") }
        let host = try await Task.detached { try Self.localAddress(for: target.host ?? "") }.value
        let relayPort: UInt16
        if let port { relayPort = port } else {
            let listener = try NWListener(using: .tcp, on: .any)
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor [weak self] in self?.accept(connection) }
            }
            relayPort = try await withCheckedThrowingContinuation { continuation in
                startup = continuation
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            guard let value = listener?.port?.rawValue else { return }
                            self.port = value
                            self.startup?.resume(returning: value)
                            self.startup = nil
                        case .failed(let error):
                            self.startup?.resume(throwing: error)
                            self.startup = nil
                        case .cancelled:
                            self.startup?.resume(throwing: CancellationError())
                            self.startup = nil
                        default: break
                        }
                    }
                }
                listener.start(queue: .main)
            }
        }
        try Task.checkCancellation()
        self.track = track
        self.audio = audio
        self.cover = cover
        self.session = session
        token = UUID().uuidString
        let base = URL(string: "http://\(host):\(relayPort)/\(token)/")!
        return (base.appendingPathComponent("audio.\(track.format)"), cover != nil || (session != nil && track.artwork != nil) ? base.appendingPathComponent("cover") : nil)
    }

    func close() {
        requests.values.forEach { $0.cancel() }
        connections.values.forEach { $0.cancel() }
        requests.removeAll()
        connections.removeAll()
        listener?.cancel()
        listener = nil
        port = nil
        startup?.resume(throwing: CancellationError())
        startup = nil
        track = nil
        audio = nil
        cover = nil
        session = nil
        token = UUID().uuidString
    }

    nonisolated private static func localAddress(for host: String) throws -> String {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, "1900", &hints, &result) == 0, let result else { throw APIError.message("无法解析音箱地址") }
        defer { freeaddrinfo(result) }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw APIError.message("无法建立局域网音频连接") }
        defer { Darwin.close(fd) }
        guard connect(fd, result.pointee.ai_addr, result.pointee.ai_addrlen) == 0 else { throw APIError.message("无法连接音箱所在的网络") }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafeMutablePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard status == 0 else { throw APIError.message("无法获取音箱可访问的本机地址") }
        var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &local.sin_addr, &buffer, socklen_t(buffer.count)) != nil else { throw APIError.message("无法获取本机地址") }
        return String(cString: buffer)
    }

    private func accept(_ connection: NWConnection) {
        guard connections.count < 12 else { connection.cancel(); return }
        let id = UUID()
        connections[id] = connection
        connection.start(queue: .main)
        requests[id] = Task { [weak self] in
            guard let self else { connection.cancel(); return }
            defer {
                connection.cancel()
                self.connections[id] = nil
                self.requests[id] = nil
            }
            do { try await self.serve(connection) } catch { connection.cancel() }
        }
    }

    private func receive(_ connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: data ?? Data()) }
            }
        }
    }

    private func send(_ data: Data, to connection: NWConnection) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func headers(_ status: Int, fields: [String: String] = [:], to connection: NWConnection) async throws {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 206: reason = "Partial Content"
        case 400: reason = "Bad Request"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        case 416: reason = "Range Not Satisfiable"
        default: reason = "Bad Gateway"
        }
        let lines = fields.map { "\($0.key): \($0.value)\r\n" }.joined()
        try await send(Data("HTTP/1.1 \(status) \(reason)\r\nConnection: close\r\n\(lines)\r\n".utf8), to: connection)
    }

    nonisolated static func byteRange(_ value: String?, size: UInt64) -> (UInt64, UInt64)? {
        guard size > 0 else { return value == nil ? (0, 0) : nil }
        guard let value else { return (0, size) }
        guard value.hasPrefix("bytes="), !value.contains(",") else { return nil }
        let parts = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let suffix = UInt64(parts[1]), suffix > 0 else { return nil }
            let length = min(suffix, size)
            return (size - length, length)
        }
        guard let start = UInt64(parts[0]), start < size else { return nil }
        let end: UInt64
        if parts[1].isEmpty { end = size - 1 }
        else {
            guard let requested = UInt64(parts[1]), requested >= start else { return nil }
            end = min(requested, size - 1)
        }
        return (start, end - start + 1)
    }

    private func serve(_ connection: NWConnection) async throws {
        let headerTimeout = Task {
            do { try await Task.sleep(nanoseconds: 10_000_000_000); connection.cancel() } catch {}
        }
        defer { headerTimeout.cancel() }
        var buffer = Data()
        while buffer.range(of: Data("\r\n\r\n".utf8)) == nil {
            let bytes = try await receive(connection)
            guard !bytes.isEmpty else { return }
            buffer.append(bytes)
            guard buffer.count <= 16384 else { try await headers(400, to: connection); return }
        }
        headerTimeout.cancel()
        let lines = String(decoding: buffer, as: UTF8.self).components(separatedBy: "\r\n")
        let first = (lines.first ?? "").split(separator: " ")
        guard first.count == 3 else { try await headers(400, to: connection); return }
        let method = String(first[0])
        guard method == "GET" || method == "HEAD" else { try await headers(405, to: connection); return }
        guard let track, first[1] == "/\(token)/audio.\(track.format)" || first[1] == "/\(token)/cover" else {
            try await headers(404, to: connection); return
        }
        let isCover = first[1].hasSuffix("/cover")
        let file = isCover ? cover : audio
        let mime = isCover ? "image/jpeg" : DLNAClient.mime(track.format)
        let range = lines.dropFirst().compactMap { line -> String? in
            let parts = line.split(separator: ":", maxSplits: 1)
            return parts.count == 2 && parts[0].lowercased() == "range" ? parts[1].trimmingCharacters(in: .whitespaces) : nil
        }.first
        var fields = ["Content-Type": mime, "Accept-Ranges": "bytes", "transferMode.dlna.org": "Streaming", "contentFeatures.dlna.org": DLNAClient.features]
        if let file {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            guard let (offset, length) = Self.byteRange(range, size: size) else {
                try await headers(416, fields: ["Content-Range": "bytes */\(size)", "Content-Length": "0"], to: connection); return
            }
            fields["Content-Length"] = String(length)
            if range != nil { fields["Content-Range"] = "bytes \(offset)-\(offset + length - 1)/\(size)" }
            try await headers(range == nil ? 200 : 206, fields: fields, to: connection)
            guard method == "GET" else { return }
            try handle.seek(toOffset: offset)
            var remaining = length
            while remaining > 0 {
                let data = try handle.read(upToCount: Int(min(remaining, 65536))) ?? Data()
                guard !data.isEmpty else { break }
                try await send(data, to: connection)
                remaining -= UInt64(data.count)
            }
        } else if let session {
            let resource = isCover ? "cover" : "stream"
            var request = URLRequest(url: session.server.appendingPathComponent("api/v1/tracks/\(track.id)/\(resource)"))
            request.httpMethod = method
            request.timeoutInterval = 25
            request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
            if let range { request.setValue(range, forHTTPHeaderField: "Range") }
            do {
                let (bytes, response) = try await http.bytes(for: request)
                defer { bytes.task.cancel() }
                guard let response = response as? HTTPURLResponse, [200, 206, 416].contains(response.statusCode) else {
                    try await headers(502, to: connection); return
                }
                for name in ["Content-Length", "Content-Range", "Content-Type"] {
                    if let value = response.value(forHTTPHeaderField: name) { fields[name] = value }
                }
                try await headers(response.statusCode, fields: fields, to: connection)
                guard method == "GET" else { return }
                var chunk = Data()
                chunk.reserveCapacity(65536)
                for try await byte in bytes {
                    chunk.append(byte)
                    if chunk.count == 65536 {
                        try await send(chunk, to: connection)
                        chunk.removeAll(keepingCapacity: true)
                    }
                }
                if !chunk.isEmpty { try await send(chunk, to: connection) }
            } catch {
                connection.cancel()
                throw error
            }
        } else { try await headers(404, to: connection) }
    }
}
