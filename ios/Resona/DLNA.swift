import Darwin
import Foundation

struct DLNADevice: Identifiable, Equatable {
    let id: String
    let name: String
    let location: URL
    let transportURL: URL
    let transportService: String
    let renderingURL: URL?
    let renderingService: String?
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

final class DLNAClient {
    static let transportService = "urn:schemas-upnp-org:service:AVTransport:1"
    static let rendererType = "urn:schemas-upnp-org:device:MediaRenderer:1"
    static let features = "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"

    static func httpURL(_ raw: String, relativeTo base: URL? = nil) throws -> URL {
        guard let url = URL(string: raw, relativeTo: base)?.absoluteURL,
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil, url.user == nil, url.password == nil, url.fragment == nil else {
            throw APIError.message("请输入有效的 http 或 https 设备描述地址")
        }
        return url
    }

    static func location(in packet: String) -> URL? {
        let lines = packet.components(separatedBy: "\r\n")
        guard lines.first?.uppercased().hasPrefix("HTTP/1.1 200") == true else { return nil }
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == "location" {
                return try? httpURL(parts[1].trimmingCharacters(in: .whitespaces))
            }
        }
        return nil
    }

    static func parseDevice(_ data: Data, location: URL) throws -> DLNADevice {
        let root = try UPnPXML.parse(data)
        let rawBase = root.value("URLBase")
        let base = rawBase.isEmpty ? location : try httpURL(rawBase, relativeTo: location)
        for device in root.descendants("device") {
            let services = device.child("serviceList")?.children ?? []
            guard let transport = services.first(where: { $0.value("serviceType").hasPrefix("urn:schemas-upnp-org:service:AVTransport:") }),
                  !transport.value("controlURL").isEmpty else { continue }
            let rendering = services.first { $0.value("serviceType").hasPrefix("urn:schemas-upnp-org:service:RenderingControl:") }
            let name = device.value("friendlyName")
            let udn = device.value("UDN")
            return DLNADevice(id: udn.isEmpty ? location.absoluteString : udn,
                              name: name.isEmpty ? location.host ?? "DLNA 音箱" : name,
                              location: location,
                              transportURL: try httpURL(transport.value("controlURL"), relativeTo: base),
                              transportService: transport.value("serviceType"),
                              renderingURL: try rendering.flatMap { element in
                                  let path = element.value("controlURL")
                                  return path.isEmpty ? nil : try httpURL(path, relativeTo: base)
                              }, renderingService: rendering?.value("serviceType"))
        }
        throw APIError.message("该设备未提供 DLNA 音频播放服务")
    }

    private func responseData(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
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
        let (data, response) = try await responseData(for: request)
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

    func device(at url: URL) async throws -> DLNADevice {
        var request = URLRequest(url: try Self.httpURL(url.absoluteString))
        request.timeoutInterval = 6
        let (data, response) = try await responseData(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw APIError.message("无法读取 DLNA 设备描述") }
        return try Self.parseDevice(data, location: response.url ?? url)
    }

    func discover(session: Session?) async -> [DLNADevice] {
        let locations = await Task.detached { Self.discoverLocations() }.value
        var urls = locations
        // A server on the speaker's LAN can discover devices when client multicast is restricted.
        if let session {
            var request = URLRequest(url: session.server.appendingPathComponent("api/v1/dlna/devices"))
            request.setValue("Bearer \(session.token)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 6
            if let (data, response) = try? await responseData(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let items = json["items"] as? [[String: Any]] {
                for item in items {
                    if let raw = item["location"] as? String, let url = try? Self.httpURL(raw) { urls.insert(url) }
                }
            }
        }
        return await withTaskGroup(of: DLNADevice?.self) { group in
            for url in urls.prefix(64) { group.addTask { try? await self.device(at: url) } }
            var devices: [String: DLNADevice] = [:]
            for await device in group { if let device { devices[device.id] = device } }
            return devices.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    private static func discoverLocations() -> Set<URL> {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(1900).bigEndian
        inet_pton(AF_INET, "239.255.255.250", &address.sin_addr)
        for service in [rendererType, transportService] {
            let packet = "M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(service)\r\n\r\n"
            packet.withCString { bytes in
                withUnsafePointer(to: &address) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        _ = sendto(fd, bytes, strlen(bytes), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
        let deadline = Date().addingTimeInterval(2.5)
        var result: Set<URL> = []
        var buffer = [UInt8](repeating: 0, count: 8192)
        while Date() < deadline && !Task.isCancelled && result.count < 64 {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 100) > 0 else { continue }
            let count = recv(fd, &buffer, buffer.count, 0)
            if count > 0, let url = location(in: String(decoding: buffer.prefix(count), as: UTF8.self)) { result.insert(url) }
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
