import Darwin
import Foundation
import Network

private final class ChunkedStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var responseContinuation: CheckedContinuation<HTTPURLResponse, Error>?
    private var streamContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var completed = false

    private func withLock<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    func start(request: URLRequest, session: URLSession) async throws -> (HTTPURLResponse, AsyncThrowingStream<Data, Error>) {
        var continuationBox: AsyncThrowingStream<Data, Error>.Continuation?
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            continuationBox = continuation
        }
        guard let streamCont = continuationBox else {
            throw APIError.message("无法初始化流式传输")
        }
        withLock { self.streamContinuation = streamCont }
        let task = session.dataTask(with: request)
        streamCont.onTermination = { _ in
            task.cancel()
        }
        let response = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<HTTPURLResponse, Error>) in
            withLock { self.responseContinuation = cont }
            task.resume()
        }
        return (response, stream)
    }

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

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        let respCont = responseContinuation
        responseContinuation = nil
        lock.unlock()
        guard let http = response as? HTTPURLResponse else {
            respCont?.resume(throwing: URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }
        respCont?.resume(returning: http)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if data.isEmpty { return }
        lock.lock()
        let streamCont = streamContinuation
        lock.unlock()
        streamCont?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let respCont = responseContinuation
        responseContinuation = nil
        let streamCont = streamContinuation
        streamContinuation = nil
        let alreadyCompleted = completed
        completed = true
        lock.unlock()
        guard !alreadyCompleted else { return }
        if let error {
            respCont?.resume(throwing: error)
            streamCont?.finish(throwing: error)
        } else {
            respCont?.resume(throwing: URLError(.unknown))
            streamCont?.finish()
        }
    }
}

final class DLNAMediaRelay: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.resona.dlna-relay", qos: .userInitiated)
    private let lock = NSLock()
    private let http: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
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
        close()
        http.invalidateAndCancel()
    }

    private func withLock<T>(_ work: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    func prepare(track: Track, audio: URL?, cover: URL?, session: Session?, target: URL) async throws -> (URL, URL?) {
        guard audio != nil || session != nil else { throw APIError.message("请连接服务器，或先下载歌曲再投送至音箱") }
        let host = try await Task.detached { try Self.localAddress(for: target.host ?? "") }.value
        let existingPort = withLock { self.port }
        let relayPort: UInt16
        if let existingPort {
            relayPort = existingPort
        } else {
            let newListener = try NWListener(using: .tcp, on: .any)
            newListener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            relayPort = try await withCheckedThrowingContinuation { continuation in
                withLock {
                    self.listener = newListener
                    self.startup = continuation
                }
                newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                    guard let self else { return }
                    self.withLock {
                        switch state {
                        case .ready:
                            guard let value = newListener?.port?.rawValue else { return }
                            self.port = value
                            self.startup?.resume(returning: value)
                            self.startup = nil
                        case .failed(let error):
                            self.listener?.cancel()
                            self.listener = nil
                            self.port = nil
                            self.startup?.resume(throwing: error)
                            self.startup = nil
                        case .cancelled:
                            self.listener = nil
                            self.port = nil
                            self.startup?.resume(throwing: CancellationError())
                            self.startup = nil
                        default: break
                        }
                    }
                }
                newListener.start(queue: queue)
            }
        }
        try Task.checkCancellation()
        let activeToken = withLock { () -> String in
            self.track = track
            self.audio = audio
            self.cover = cover
            self.session = session
            let next = UUID().uuidString
            self.token = next
            return next
        }
        let base = URL(string: "http://\(host):\(relayPort)/\(activeToken)/")!
        return (base.appendingPathComponent("audio.\(track.format)"), cover != nil || (session != nil && track.artwork != nil) ? base.appendingPathComponent("cover") : nil)
    }

    func close() {
        let (reqs, conns, currentListener, pendingStartup) = withLock { () -> ([Task<Void, Never>], [NWConnection], NWListener?, CheckedContinuation<UInt16, Error>?) in
            let r = Array(requests.values)
            let c = Array(connections.values)
            let l = listener
            let s = startup
            requests.removeAll()
            connections.removeAll()
            listener = nil
            port = nil
            startup = nil
            track = nil
            audio = nil
            cover = nil
            session = nil
            token = UUID().uuidString
            return (r, c, l, s)
        }
        reqs.forEach { $0.cancel() }
        conns.forEach { $0.cancel() }
        currentListener?.cancel()
        pendingStartup?.resume(throwing: CancellationError())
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
        let id = UUID()
        let accepted = withLock { () -> Bool in
            guard connections.count < 12 else { return false }
            connections[id] = connection
            return true
        }
        guard accepted else { connection.cancel(); return }
        connection.start(queue: queue)
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { connection.cancel(); return }
            defer {
                connection.cancel()
                self.withLock {
                    self.connections[id] = nil
                    self.requests[id] = nil
                }
            }
            do { try await self.serve(connection) } catch { connection.cancel() }
        }
        withLock {
            requests[id] = task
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
        let (activeTrack, activeToken, activeAudio, activeCover, activeSession) = withLock {
            (self.track, self.token, self.audio, self.cover, self.session)
        }
        guard let track = activeTrack, first[1] == "/\(activeToken)/audio.\(track.format)" || first[1] == "/\(activeToken)/cover" else {
            try await headers(404, to: connection); return
        }
        let isCover = first[1].hasSuffix("/cover")
        let file = isCover ? activeCover : activeAudio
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
        } else if let session = activeSession {
            let resource = isCover ? "cover" : "stream"
            var request = URLRequest(url: session.server.appendingPathComponent("api/v1/tracks/\(track.id)/\(resource)"))
            request.httpMethod = method
            request.timeoutInterval = 25
            request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
            if let range { request.setValue(range, forHTTPHeaderField: "Range") }
            do {
                let delegate = ChunkedStreamDelegate()
                let proxyConfig = URLSessionConfiguration.ephemeral
                proxyConfig.httpShouldSetCookies = false
                proxyConfig.urlCache = nil
                let proxySession = URLSession(configuration: proxyConfig, delegate: delegate, delegateQueue: nil)
                defer { proxySession.finishTasksAndInvalidate() }
                let (response, stream) = try await delegate.start(request: request, session: proxySession)
                guard [200, 206, 416].contains(response.statusCode) else {
                    try await headers(502, to: connection); return
                }
                for name in ["Content-Length", "Content-Range", "Content-Type"] {
                    if let value = response.value(forHTTPHeaderField: name) { fields[name] = value }
                }
                try await headers(response.statusCode, fields: fields, to: connection)
                guard method == "GET" else { return }
                for try await chunk in stream {
                    try await send(chunk, to: connection)
                }
            } catch {
                connection.cancel()
                throw error
            }
        } else { try await headers(404, to: connection) }
    }
}
