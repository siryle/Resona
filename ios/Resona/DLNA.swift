import Darwin
import Foundation
#if os(iOS)
import Network
#endif

struct DLNADevice: Identifiable, Equatable {
    let id: String
    let name: String
    let location: URL
    let transportURL: URL
    let transportService: String
    let renderingURL: URL?
    let renderingService: String?
}

struct DLNADiscoveryResult {
    let devices: [DLNADevice]
    let message: String?
}

struct SSDPDiscoveryResult {
    var locations: Set<URL> = []
    var failure: String?
}

struct DLNAState {
    let transport: String
    let position: Double
    let duration: Double
}

private final class UPnPElement {
    let name: String
    var text = ""
    var children: [UPnPElement] = []
    init(_ name: String) { self.name = name }
    func child(_ name: String) -> UPnPElement? { children.first { $0.name == name } }
    func value(_ name: String) -> String { child(name)?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
    func descendants(_ name: String) -> [UPnPElement] {
        (self.name == name ? [self] : []) + children.flatMap { $0.descendants(name) }
    }
}

private final class UPnPXML: NSObject, XMLParserDelegate {
    private var stack: [UPnPElement] = []
    private var root: UPnPElement?
    static func parse(_ data: Data) throws -> UPnPElement {
        guard data.count <= 2 * 1024 * 1024,
              String(decoding: data, as: UTF8.self).range(of: "<!DOCTYPE", options: .caseInsensitive) == nil else {
            throw APIError.message("DLNA XML 过大或包含不支持的文档类型")
        }
        let delegate = UPnPXML()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), let root = delegate.root else { throw APIError.message("无法解析 DLNA 设备响应") }
        return root
    }
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        guard stack.count < 64 else { parser.abortParsing(); return }
        let element = UPnPElement(elementName)
        if let parent = stack.last { parent.children.append(element) } else { root = element }
        stack.append(element)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) { _ = stack.popLast() }
}

private final class DLNABlockingDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class DLNAClient {
    static let transportService = "urn:schemas-upnp-org:service:AVTransport:1"
    static let rendererType = "urn:schemas-upnp-org:device:MediaRenderer:1"
    static let features = "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"

    private let dlnaDelegate = DLNABlockingDelegate()
    private lazy var dlnaSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession(configuration: config, delegate: dlnaDelegate, delegateQueue: nil)
    }()

    static func isAllowedHost(_ host: String) -> Bool {
        let trimmed = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        guard !trimmed.isEmpty else { return false }
        let clean = trimmed.split(separator: "%", maxSplits: 1).first.map(String.init) ?? trimmed
        var v4 = in_addr()
        if inet_pton(AF_INET, clean, &v4) == 1 {
            let ip = UInt32(bigEndian: v4.s_addr)
            if (ip >> 24) == 0 || (ip >> 28) == 0xE { return false }
            if ip == 0xA9FEA9FE || ip == 0xA9FEAA02 { return false } // 169.254.169.254, 169.254.170.2
            if (ip >> 24) == 127 || (ip >> 24) == 10 || (ip >> 20) == (172 << 4 | 1) ||
               (ip >> 16) == 0xC0A8 || (ip >> 16) == 0xA9FE {
                return true
            }
            return false
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, clean, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            if bytes.allSatisfy({ $0 == 0 }) || bytes[0] == 0xFF { return false }
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                let mapped = "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
                return isAllowedHost(mapped)
            }
            var imds = in6_addr()
            if inet_pton(AF_INET6, "fd00:ec2::254", &imds) == 1 &&
               withUnsafeBytes(of: imds, { Array($0) }) == bytes {
                return false
            }
            if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
            if (bytes[0] & 0xFE) == 0xFC { return true }
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
            return false
        }
        return true
    }

    static func httpURL(_ raw: String, relativeTo base: URL? = nil) throws -> URL {
        guard let url = URL(string: raw, relativeTo: base)?.absoluteURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, url.user == nil, url.password == nil, url.fragment == nil else {
            throw APIError.message("请输入有效的 http 或 https 设备描述地址")
        }
        guard isAllowedHost(host) else {
            throw APIError.message("仅允许访问局域网内的 DLNA 设备地址")
        }
        return url
    }

    static func location(in packet: String) -> URL? {
        let lines = packet.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let status = (lines.first ?? "").split(whereSeparator: \.isWhitespace)
        guard status.count >= 2, ["HTTP/1.0", "HTTP/1.1"].contains(status[0].uppercased()), status[1] == "200" else { return nil }
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "location",
               let url = try? httpURL(parts[1].trimmingCharacters(in: .whitespaces)) { return url }
        }
        return nil
    }

    static func parseDevice(_ data: Data, location: URL) throws -> DLNADevice {
        let root = try UPnPXML.parse(data)
        let locHost = location.host?.lowercased() ?? ""
        let rawBase = root.value("URLBase")
        let base = rawBase.isEmpty ? location : try httpURL(rawBase, relativeTo: location)
        guard !locHost.isEmpty, base.host?.lowercased() == locHost else {
            throw APIError.message("DLNA 设备描述地址与设备来源不一致")
        }
        for device in root.descendants("device") {
            let services = device.child("serviceList")?.children ?? []
            guard let transport = services.first(where: { $0.value("serviceType").hasPrefix("urn:schemas-upnp-org:service:AVTransport:") }),
                  !transport.value("controlURL").isEmpty else { continue }
            let transportURL = try httpURL(transport.value("controlURL"), relativeTo: base)
            guard transportURL.host?.lowercased() == locHost else {
                throw APIError.message("DLNA 控制地址与设备来源不一致")
            }
            let rendering = services.first { $0.value("serviceType").hasPrefix("urn:schemas-upnp-org:service:RenderingControl:") }
            let renderingURL = try rendering.flatMap { element -> URL? in
                let path = element.value("controlURL")
                guard !path.isEmpty else { return nil }
                let resolved = try httpURL(path, relativeTo: base)
                guard resolved.host?.lowercased() == locHost else {
                    throw APIError.message("DLNA 音量控制地址与设备来源不一致")
                }
                return resolved
            }
            let name = device.value("friendlyName")
            let udn = device.value("UDN")
            return DLNADevice(id: udn.isEmpty ? location.absoluteString : udn,
                              name: name.isEmpty ? location.host ?? "DLNA 音箱" : name,
                              location: location,
                              transportURL: transportURL,
                              transportService: transport.value("serviceType"),
                              renderingURL: renderingURL, renderingService: rendering?.value("serviceType"))
        }
        throw APIError.message("该设备未提供 DLNA 音频播放服务")
    }

    private func responseData(for request: URLRequest, via session: URLSession? = nil) async throws -> (Data, URLResponse) {
        let activeSession = session ?? dlnaSession
        let (bytes, response) = try await activeSession.bytes(for: request)
        var data = Data()
        for try await byte in bytes {
            guard data.count < 2 * 1024 * 1024 else { throw APIError.message("DLNA 响应过大") }
            data.append(byte)
        }
        return (data, response)
    }

    func mediaTicket(track: Track, session: Session) async throws -> (URL, URL?) {
        var request = URLRequest(url: session.server.appendingPathComponent("api/v1/dlna/ticket"))
        request.httpMethod = "POST"
        request.timeoutInterval = 6
        request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["track_id": track.id])
        let (data, response) = try await responseData(for: request, via: URLSession.shared)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let path = json["media_path"] as? String, path.hasPrefix("/api/v1/dlna/media/") else {
            throw APIError.message("无法取得 DLNA 临时媒体链接")
        }
        let base = session.server.absoluteString.hasSuffix("/") ? session.server.absoluteString : session.server.absoluteString + "/"
        guard let media = URL(string: base + path.dropFirst()) else { throw APIError.message("DLNA 媒体链接无效") }
        let cover = (json["cover_path"] as? String).flatMap { path -> URL? in
            guard path.hasPrefix("/api/v1/dlna/cover/") else { return nil }
            return URL(string: base + path.dropFirst())
        }
        return (media, cover)
    }

    func isDirectMediaURL(_ url: URL) async -> Bool {
        guard url.scheme?.lowercased() == "http" else { return false }
        var request = URLRequest(url: url)
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.timeoutInterval = 6
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (bytes, response) = try await URLSession.shared.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse,
                  [200, 206].contains(http.statusCode), http.url == url else { return false }
            let mime = http.mimeType?.lowercased() ?? ""
            guard mime.hasPrefix("audio/") || mime == "application/octet-stream" else { return false }
            var iterator = bytes.makeAsyncIterator()
            return try await iterator.next() != nil
        } catch { return false }
    }

    func device(at url: URL) async throws -> DLNADevice {
        var request = URLRequest(url: try Self.httpURL(url.absoluteString))
        request.timeoutInterval = 6
        let (data, response) = try await responseData(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw APIError.message("无法读取 DLNA 设备描述") }
        return try Self.parseDevice(data, location: response.url ?? url)
    }

    func discover(session: Session?) async -> DLNADiscoveryResult {
        #if os(iOS)
        // Bonjour prompts for local-network access; BSD UDP alone can fail without presenting it.
        let browser = NWBrowser(for: .bonjour(type: "_http._tcp", domain: "local."), using: .tcp)
        browser.start(queue: .global(qos: .utility))
        defer { browser.cancel() }
        #endif
        async let local = Task.detached {
            var result = Self.discoverLocations()
            if result.locations.isEmpty {
                let unicast = Self.discoverLocations(unicast: true)
                result.locations.formUnion(unicast.locations)
                if !unicast.locations.isEmpty { result.failure = nil }
                else if let failure = unicast.failure { result.failure = failure }
            }
            return result
        }.value
        var urls: Set<URL> = []
        var serverFailure: String?
        if let session {
            var url = session.server.appendingPathComponent("api/v1/dlna/devices")
            url.append(queryItems: [URLQueryItem(name: "refresh", value: "1")])
            var request = URLRequest(url: url)
            request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 10
            request.cachePolicy = .reloadIgnoringLocalCacheData
            do {
                let (data, response) = try await responseData(for: request, via: URLSession.shared)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let items = json["items"] as? [[String: Any]] else {
                    throw APIError.message("服务端未返回设备列表")
                }
                for item in items.prefix(64) {
                    if let raw = item["location"] as? String, let location = try? Self.httpURL(raw) { urls.insert(location) }
                }
            } catch { serverFailure = "服务端辅助搜索失败：\(error.localizedDescription)" }
        }
        let localResult = await local
        urls.formUnion(localResult.locations)
        let devices = await withTaskGroup(of: DLNADevice?.self) { group in
            for url in urls.prefix(64) { group.addTask { try? await self.device(at: url) } }
            var devices: [String: DLNADevice] = [:]
            for await device in group { if let device { devices[device.id] = device } }
            return devices.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        var messages: [String] = []
        if devices.isEmpty {
            if let failure = localResult.failure { messages.append(failure) }
            if let serverFailure { messages.append(serverFailure) }
            if !urls.isEmpty { messages.append("发现了设备地址，但无法读取描述。请允许本地网络访问，并确认本机和音箱可互相连接。") }
            #if os(iOS)
            messages.append("已尝试组播及当前网段的单播搜索。请确认本地网络授权已开启，手机与音箱在同一 Wi-Fi，且路由器未启用设备隔离。部分设备仅响应组播，需要签名授权；也可由同网服务端辅助发现。")
            #endif
        }
        return DLNADiscoveryResult(devices: devices, message: messages.isEmpty ? nil : messages.joined(separator: "\n"))
    }

    static func unicastTargets(address: String, netmask: String) -> [String] {
        func number(_ text: String) -> UInt32? {
            var value = in_addr()
            guard inet_pton(AF_INET, text, &value) == 1 else { return nil }
            return UInt32(bigEndian: value.s_addr)
        }
        guard let ip = number(address), let originalMask = number(netmask), originalMask != 0,
              (~originalMask & ((~originalMask) &+ 1)) == 0 else { return [] }
        let a = ip >> 24, b = ip >> 16 & 255
        guard a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) else { return [] }
        // shortcut: limit large LANs to the local /24; use server-assisted discovery across wider subnets.
        let mask = originalMask | 0xFFFFFF00
        let network = ip & mask, broadcast = network | ~mask
        guard broadcast > network + 1 else { return [] }
        return ((network + 1)..<broadcast).filter { $0 != ip }.map {
            "\($0 >> 24).\($0 >> 16 & 255).\($0 >> 8 & 255).\($0 & 255)"
        }
    }

    static func discoverLocations(host: String = "239.255.255.250", port: UInt16 = 1900,
                                  timeout: TimeInterval = 4, interfaces: [String]? = nil,
                                  unicast: Bool = false) -> SSDPDiscoveryResult {
        var result = SSDPDiscoveryResult()
        let available = discoveryInterfaces()
        let addresses = interfaces ?? available.filter { unicast || $0.multicast }.map(\.address)
        guard !addresses.isEmpty else {
            result.failure = "没有可用的局域网接口，请连接 Wi-Fi 后重试。"
            return result
        }
        var channels: [(fd: Int32, targets: [String])] = []
        defer { channels.forEach { close($0.fd) } }
        for raw in addresses {
            let targets = unicast && host == "239.255.255.250" ? unicastTargets(address: raw, netmask: available.first { $0.address == raw }?.netmask ?? "255.255.255.0") : [host]
            guard !targets.isEmpty else { continue }
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { result.failure = "无法创建发现连接：\(String(cString: strerror(errno)))"; continue }
            var local = sockaddr_in()
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            local.sin_family = sa_family_t(AF_INET)
            inet_pton(AF_INET, raw, &local.sin_addr)
            let bound = withUnsafePointer(to: &local) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard bound == 0 else {
                result.failure = "无法绑定局域网接口：\(String(cString: strerror(errno)))"
                close(fd)
                continue
            }
            if !unicast && host == "239.255.255.250" {
                var interface = local.sin_addr
                var ttl: UInt8 = 2
                guard setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &interface, socklen_t(MemoryLayout<in_addr>.size)) == 0,
                      setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size)) == 0 else {
                    result.failure = "无法配置组播发现：\(String(cString: strerror(errno)))"
                    close(fd)
                    continue
                }
            }
            var sendBuffer: Int32 = 256 * 1024
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            channels.append((fd, targets))
        }
        let services = unicast ? [rendererType, transportService] : [rendererType, transportService, "ssdp:all"]
        let deadline = Date().addingTimeInterval(unicast && host == "239.255.255.250" ? max(timeout, 6) : timeout)
        var nextSearch = Date.distantPast
        var targetIndex = 0
        var buffer = [UInt8](repeating: 0, count: 8192)
        while !channels.isEmpty && Date() < deadline && !Task.isCancelled && result.locations.count < 64 {
            if Date() >= nextSearch {
                var sentAny = false
                for channel in channels {
                    let targets = unicast ? Array(channel.targets.dropFirst(targetIndex).prefix(8)) : channel.targets
                    for host in targets {
                        var target = sockaddr_in()
                        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                        target.sin_family = sa_family_t(AF_INET)
                        target.sin_port = port.bigEndian
                        guard inet_pton(AF_INET, host, &target.sin_addr) == 1 else { continue }
                        for service in services {
                            let packet = "M-SEARCH * HTTP/1.1\r\nHOST: \(host):\(port)\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(service)\r\n\r\n"
                            let sent = packet.withCString { bytes in
                                withUnsafePointer(to: &target) { pointer in
                                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                                        sendto(channel.fd, bytes, strlen(bytes), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                                    }
                                }
                            }
                            if sent >= 0 { sentAny = true }
                            else if errno != EAGAIN && errno != ENOBUFS {
                                result.failure = "\(unicast ? "单播" : "组播")搜索请求失败：\(String(cString: strerror(errno)))"
                            }
                        }
                    }
                }
                if !unicast && !sentAny && result.failure != nil { break }
                targetIndex += unicast ? 8 : 0
                nextSearch = Date().addingTimeInterval(unicast ? 0.1 : 1.5)
            }
            var descriptors = channels.map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
            guard poll(&descriptors, nfds_t(descriptors.count), 100) > 0 else { continue }
            for descriptor in descriptors where descriptor.revents & Int16(POLLIN) != 0 {
                var sender = sockaddr_in()
                var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let count = withUnsafeMutablePointer(to: &sender) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(descriptor.fd, &buffer, buffer.count, 0, sa, &senderLen)
                    }
                }
                guard count > 0 else { continue }
                var senderBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &sender.sin_addr, &senderBuf, socklen_t(senderBuf.count)) != nil else { continue }
                let senderIP = String(cString: senderBuf)
                if let url = location(in: String(decoding: buffer.prefix(count), as: UTF8.self)),
                   url.host?.lowercased() == senderIP.lowercased() {
                    result.locations.insert(url)
                }
            }
        }
        if unicast && channels.isEmpty { result.failure = "没有可执行单播搜索的私有 IPv4 网段。" }
        return result
    }

    private static func discoveryInterfaces() -> [(address: String, netmask: String, multicast: Bool)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var result: [(address: String, netmask: String, multicast: Bool)] = []
        var current = list
        while let entry = current {
            current = entry.pointee.ifa_next
            let flags = entry.pointee.ifa_flags
            guard flags & UInt32(IFF_UP) != 0,
                  flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = entry.pointee.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let mask = entry.pointee.ifa_netmask, mask.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            var netmask = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(address, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0,
               getnameinfo(mask, socklen_t(MemoryLayout<sockaddr_in>.size), &netmask, socklen_t(netmask.count), nil, 0, NI_NUMERICHOST) == 0 {
                result.append((String(cString: host), String(cString: netmask), flags & UInt32(IFF_MULTICAST) != 0))
            }
        }
        return result
    }

    static func escape(_ string: String) -> String {
        string.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    static func time(_ seconds: Double) -> String {
        let value = seconds.isFinite ? Int(min(max(0, seconds), 359999999)) : 0
        return String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
    }

    static func seconds(_ string: String) -> Double {
        let parts = string.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3, parts.allSatisfy({ $0.isFinite && $0 >= 0 }) else { return 0 }
        return parts[0] * 3600 + parts[1] * 60 + parts[2]
    }

    static func mime(_ format: String) -> String {
        switch format.lowercased() {
        case "mp3": return "audio/mpeg"
        case "flac": return "audio/flac"
        case "m4a", "mp4", "alac": return "audio/mp4"
        case "aac": return "audio/aac"
        case "wav": return "audio/wav"
        case "aiff", "aif": return "audio/aiff"
        case "ogg", "opus": return "audio/ogg"
        default: return "application/octet-stream"
        }
    }

    private func soap(url: URL, service: String, action: String, arguments: [(String, String)] = []) async throws -> UPnPElement {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 6
        request.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        request.setValue("\"\(service)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        let values = ([ ("InstanceID", "0") ] + arguments).map { "<\($0.0)>\(Self.escape($0.1))</\($0.0)>" }.joined()
        request.httpBody = Data("<?xml version=\"1.0\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"\(Self.escape(service))\">\(values)</u:\(action)></s:Body></s:Envelope>".utf8)
        let (data, response) = try await responseData(for: request)
        let root = try UPnPXML.parse(data)
        if let fault = root.descendants("Fault").first {
            let detail = fault.descendants("errorDescription").first?.text ?? fault.value("faultstring")
            throw APIError.message("DLNA 控制失败：\(detail.isEmpty ? action : detail)")
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw APIError.message("DLNA 控制失败，请检查音箱连接")
        }
        return root
    }

    func control(_ device: DLNADevice, action: String, arguments: [(String, String)] = []) async throws {
        _ = try await soap(url: device.transportURL, service: device.transportService, action: action, arguments: arguments)
    }

    func load(_ device: DLNADevice, track: Track, media: URL, cover: URL?, position: Double, autoplay: Bool = true) async throws {
        let artwork = cover.map { "<upnp:albumArtURI>\(Self.escape($0.absoluteString))</upnp:albumArtURI>" } ?? ""
        let metadata = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\"><item id=\"\(Self.escape(track.id))\" parentID=\"0\" restricted=\"1\"><dc:title>\(Self.escape(track.title))</dc:title><upnp:artist>\(Self.escape(track.artist))</upnp:artist><upnp:album>\(Self.escape(track.album))</upnp:album><upnp:class>object.item.audioItem.musicTrack</upnp:class>\(artwork)<res protocolInfo=\"http-get:*:\(Self.mime(track.format)):\(Self.features)\" duration=\"\(Self.time(track.duration))\">\(Self.escape(media.absoluteString))</res></item></DIDL-Lite>"
        try await control(device, action: "SetAVTransportURI", arguments: [("CurrentURI", media.absoluteString), ("CurrentURIMetaData", metadata)])
        if autoplay {
            try await control(device, action: "Play", arguments: [("Speed", "1")])
            if position > 0 { try? await seek(device, position: position) }
        } else if position > 0 {
            try? await seek(device, position: position)
        }
    }

    func seek(_ device: DLNADevice, position: Double) async throws {
        try await control(device, action: "Seek", arguments: [("Unit", "REL_TIME"), ("Target", Self.time(position))])
    }

    func volume(_ device: DLNADevice, value: Float) async throws {
        guard value.isFinite else { throw APIError.message("音量无效") }
        guard let url = device.renderingURL, let service = device.renderingService else {
            throw APIError.message("该音箱不支持远程音量调节，请使用音箱音量键")
        }
        _ = try await soap(url: url, service: service, action: "SetVolume", arguments: [("Channel", "Master"), ("DesiredVolume", String(Int(min(max(value, 0), 1) * 100)))])
    }

    func state(_ device: DLNADevice) async throws -> DLNAState {
        let transport = try await soap(url: device.transportURL, service: device.transportService, action: "GetTransportInfo")
        let position = try await soap(url: device.transportURL, service: device.transportService, action: "GetPositionInfo")
        return DLNAState(transport: transport.descendants("CurrentTransportState").first?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
                         position: Self.seconds(position.descendants("RelTime").first?.text ?? ""),
                         duration: Self.seconds(position.descendants("TrackDuration").first?.text ?? ""))
    }
}
