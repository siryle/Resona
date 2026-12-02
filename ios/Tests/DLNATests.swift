import AVFoundation
import CryptoKit
import Foundation

@main
struct DLNATests {
    @MainActor private final class InlineAirPlayBackend: DirectAirPlayBackend {
        let devices = [AudioOutputDevice(id: "airplay:test", name: "Test AirPlay", kind: .airPlay, isDefault: false)]
        var activeDeviceID: String?
        var connectingDeviceID: String?
        var hasAirPlay2Targets = false
        var lastError: String?
        var onStateChange: (() -> Void)?
        var onDisconnect: ((String?) -> Void)?
        func startDiscovery() {}
        func refreshDiscovery() {}
        func connect(deviceID: String, initialVolume: Float) async throws { activeDeviceID = deviceID }
        func disconnect() { activeDeviceID = nil }
        func setVolume(_ volume: Float) {}
        func flush() {}
        func attachTap(to item: AVPlayerItem) async {}
        func detachTap(from item: AVPlayerItem) {}
    }

    @MainActor static func main() async throws {
        let media = URL(fileURLWithPath: CommandLine.arguments[1])
        let base = URL(string: CommandLine.arguments[2])!
        let data = try Data(contentsOf: media)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("resona-dlna-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let track = Track(id: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
                          title: "Rock & Roll <Live>", artist: "A & B", albumArtist: "A & B", album: "Album",
                          year: "2026", number: 1, disc: 1, duration: 60, format: "mp3", bitrate: 128000,
                          sampleRate: 44100, artwork: "/cover", favorite: false)
        let client = DLNAClient()
        let ssdpPort = UInt16(CommandLine.arguments[3])!
        let discovery = await Task.detached {
            DLNAClient.discoverLocations(host: "127.0.0.1", port: ssdpPort, timeout: 2, interfaces: ["127.0.0.1"])
        }.value
        check(discovery.locations == [base.appendingPathComponent("desc.xml")], "SSDP sends requests and receives unicast replies on the bound interface")
        check(discovery.failure == nil, "Loopback discovery must not silently fail")
        let unicast = await Task.detached {
            DLNAClient.discoverLocations(host: "127.0.0.1", port: ssdpPort, timeout: 1, interfaces: ["127.0.0.1"], unicast: true)
        }.value
        check(unicast.locations == discovery.locations && unicast.failure == nil,
              "Unicast discovery receives standard SSDP replies without configuring multicast")
        let targets = DLNAClient.unicastTargets(address: "10.10.10.2", netmask: "255.255.255.0")
        check(targets.count == 253 && targets.contains("10.10.10.128") && targets.contains("10.10.10.194"), "Automatic unicast discovery includes speaker addresses")
        check(!targets.contains("10.10.10.0") && !targets.contains("10.10.10.255") && !targets.contains("10.10.10.2"), "Never probe network, broadcast or the local address")
        check(DLNAClient.unicastTargets(address: "192.168.1.10", netmask: "255.255.255.252") == ["192.168.1.9"], "Honor narrow subnet boundaries")
        check(DLNAClient.unicastTargets(address: "10.10.10.2", netmask: "255.255.0.0") == targets, "Large LANs are capped at the current /24")
        for (ip, mask) in [("8.8.8.8", "255.255.255.0"), ("127.0.0.1", "255.0.0.0"), ("10.0.0.1", "255.0.255.0"), ("10.0.0.1", "255.255.255.255")] {
            check(DLNAClient.unicastTargets(address: ip, netmask: mask).isEmpty, "Reject non-LAN, invalid and host-only scan ranges")
        }
        let unavailable = DLNAClient.discoverLocations(interfaces: [])
        check(unavailable.failure != nil, "Missing interfaces produce an actionable failure")
        let device = try await client.device(at: base.appendingPathComponent("desc.xml"))
        check(device.name == "Fixture & Speaker" && device.transportService.hasSuffix(":2"), "Namespaced XML and advertised service versions")
        check(DLNAClient.location(in: "HTTP/1.1 200 OK\r\nLOCATION: \(base)/desc.xml\r\n") == device.location, "SSDP response parsing")
        check(DLNAClient.location(in: "NOTIFY * HTTP/1.1\r\nLOCATION: \(base)/desc.xml\r\n") == nil, "Ignore non-response SSDP packets")
        check(DLNAClient.location(in: "HTTP/1.0 200 OK\n Location : \(base)/desc.xml\n\n") == device.location, "SSDP accepts LF framing and case-insensitive trimmed headers")
        check(DLNAClient.location(in: "HTTP/1.1 2000 Invalid\r\nLOCATION: \(base)/desc.xml\r\n") == nil, "SSDP status matching must be exact")
        check(DLNAClient.location(in: "HTTP/1.1 200 OK\r\n\r\nLOCATION: \(base)/desc.xml\r\n") == nil, "Do not read device locations from an SSDP body")
        check(DLNAClient.time(3661.4) == "1:01:01" && DLNAClient.seconds("1:01:01.5") == 3661.5, "DLNA time round trip")
        check(DLNAClient.seconds("NOT_IMPLEMENTED") == 0, "Unsupported position values")
        for invalid in ["file:///tmp/a", "http://user@localhost/x", "http://localhost/x#fragment"] {
            do { _ = try DLNAClient.httpURL(invalid); fatalError("Accepted unsafe device URL") } catch {}
        }
        do {
            _ = try DLNAClient.parseDevice(Data("<!DOCTYPE root [<!ENTITY bad 'x'>]><root/>".utf8), location: device.location)
            fatalError("Accepted a DTD")
        } catch {}
        check(DLNAMediaRelay.byteRange("bytes=4-10", size: 100)?.1 == 7, "Byte ranges")
        check(DLNAMediaRelay.byteRange("bytes=-9", size: 5)?.1 == 5, "Suffix ranges")
        check(DLNAMediaRelay.byteRange("bytes=99-", size: 100)?.1 == 1, "Open ranges")
        check(DLNAMediaRelay.byteRange("bytes=100-", size: 100) == nil, "Reject unsatisfiable ranges")
        check(DLNAMediaRelay.byteRange("bytes=0-1,3-4", size: 100) == nil, "Reject multipart ranges")

        let session = Session(server: base.appendingPathComponent("music"), username: "fixture", token: "fixture-token")
        let discovered = await client.discover(session: session)
        check(discovered.devices.contains(where: { $0.id == device.id }), "Server-assisted discovery forces a fresh authenticated scan")
        let unavailableSession = Session(server: base.appendingPathComponent("unavailable"), username: session.username, token: session.token)
        let failedDiscovery = await client.discover(session: unavailableSession)
        if failedDiscovery.devices.isEmpty {
            check(failedDiscovery.message?.contains("服务端辅助搜索失败") == true, "Discovery errors must not be hidden as an empty list")
        }
        let (ticket, _) = try await client.mediaTicket(track: track, session: session)
        check(ticket.absoluteString == base.absoluteString + "/music/api/v1/dlna/media/ticket/song%20%26%20live.mp3", "Server media tickets preserve subpaths and escaping")
        check(await client.isDirectMediaURL(ticket), "Reachable direct audio tickets are safe to hand to a renderer")
        for mode in ["redirect", "html", "denied", "empty"] {
            try await post(base, "ticket-mode/" + mode)
            check(!(await client.isDirectMediaURL(ticket)), "Do not hand redirected, non-audio, denied or empty media URLs to a renderer")
        }
        try await post(base, "ticket-mode/direct")
        let relay = DLNAMediaRelay()
        let (localURL, _) = try await relay.prepare(track: track, audio: media, cover: nil, session: nil, target: device.transportURL)
        let (partial, response) = try await get(localURL, range: "bytes=4-10")
        check(response.statusCode == 206 && partial == data.subdata(in: 4..<11), "Local relay Range streaming")
        let (suffix, _) = try await get(localURL, range: "bytes=-5")
        check(suffix == data.suffix(5), "Local suffix streaming")
        let (_, head) = try await get(localURL, method: "HEAD")
        check(head.value(forHTTPHeaderField: "Content-Length") == String(data.count), "HEAD length")
        let (_, invalidRange) = try await get(localURL, range: "bytes=999999999-")
        check(invalidRange.statusCode == 416, "Range validation")
        let (_, unauthorized) = try await get(localURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("bad/audio.mp3"))
        check(unauthorized.statusCode == 404, "Relay capability token")
        let (remoteURL, coverURL) = try await relay.prepare(track: track, audio: nil, cover: nil, session: session, target: device.transportURL)
        let (_, stale) = try await get(localURL)
        check(stale.statusCode == 404, "Old media capabilities are revoked on track change")
        let (proxied, proxyResponse) = try await get(remoteURL, range: "bytes=4-10")
        check(proxied == partial && proxyResponse.statusCode == 206, "Authenticated remote relay preserves ranges")
        try await post(base, "redirect-stream-on")
        let (redirected, redirectedResponse) = try await get(remoteURL, range: "bytes=4-10")
        check(redirected == partial && redirectedResponse.statusCode == 206, "Relay follows redirects, preserves ranges and strips account credentials")
        try await post(base, "redirect-stream-off")
        let (artwork, _) = try await get(coverURL!)
        check(artwork == Data("test-cover".utf8), "Authenticated remote artwork relay")
        relay.close()

        let store = OfflineStore(root: root)
        try store.save(track, temporary: media, cover: nil, lyrics: nil)
        let engine = AVPlayer()
        let player = PlayerModel(downloads: store, cache: PlaybackCache(root: root.appendingPathComponent("cache")), player: engine)
        player.volume = 0
        await player.scanDLNADevices(session: session)
        check(player.dlnaDevices.contains(where: { $0.id == device.id }), "Player automatically discovers the renderer without manual input")
        await player.scanDLNADevices(session: nil)
        check(!player.dlnaDevices.contains(where: { $0.id == device.id }), "Refresh removes inactive devices that are no longer discovered")
        await player.scanDLNADevices(session: session)
        player.selectDLNADevice(device)
        player.play(track, queue: [track], session: nil, startPosition: 10)
        try await wait { player.playing && !player.dlnaConnecting }
        check(engine.rate == 0 && engine.currentItem == nil, "Casting never starts the local decoder")
        var stats = try await stats(base)
        let speakerURL = URL(string: stats["uri"] as! String)!
        let (speakerAudio, _) = try await get(speakerURL, range: "bytes=4-10")
        check(speakerAudio == partial, "Speaker can fetch the cast media")
        check(stats["position"] as? String == "0:00:10", "Casting starts at the saved position")
        player.setPlaybackRate(1.5)
        player.volume = 0.37
        player.seek(25)
        try await wait {
            let stats = try await self.stats(base)
            return stats["position"] as? String == "0:00:25" && stats["volume"] as? Int == 37
        }
        stats = try await self.stats(base)
        check(stats["volume"] as? Int == 37, "Remote volume")
        player.pause()
        try await wait { (try await self.stats(base))["transport"] as? String == "PAUSED_PLAYBACK" }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        check(!player.playing && engine.rate == 0, "Pause and polling stay remote")
        player.resume()
        try await wait { player.playing }
        player.mode = .repeatOne
        try await post(base, "near-end")
        try await wait { player.position >= 59 }
        try await post(base, "reset-actions")
        try await post(base, "complete")
        try await wait { ((try await self.stats(base))["actions"] as? [String] ?? []).contains("SetAVTransportURI") }
        try await wait { player.playing }
        player.pause()
        try await wait { (try await self.stats(base))["transport"] as? String == "PAUSED_PLAYBACK" }
        player.selectDLNADevice(nil)
        try await wait { engine.currentItem != nil }
        check(!player.playing && engine.rate == 0, "Switching back preserves a user pause")
        player.resume()
        try await wait { engine.rate > 0 }
        check(player.playbackRate == 1.5, "Casting preserves local playback rate preference")
        player.selectDLNADevice(device)
        try await wait { player.playing && !player.dlnaConnecting }
        player.selectDLNADevice(nil)
        try await wait { engine.rate > 0 }
        check(!player.isCastingDLNA, "Active switch back resumes local audio")
        player.selectDLNADevice(device)
        player.play(track, queue: [track], session: session)
        try await wait { player.playing && !player.dlnaConnecting }
        let ticketStats = try await self.stats(base)
        check((ticketStats["uri"] as? String)?.contains("/music/api/v1/dlna/media/ticket/") == true, "Online casting prefers server tickets over a foreground relay")
        try await post(base, "ticket-mode/redirect")
        player.play(track, queue: [track], session: session)
        try await wait { player.playing && !player.dlnaConnecting }
        let relayStats = try await self.stats(base)
        let fallbackURL = URL(string: relayStats["uri"] as! String)!
        check(!fallbackURL.path.contains("/music/api/v1/"), "Redirected media tickets automatically fall back to the local relay")
        let (fallbackAudio, _) = try await get(fallbackURL, range: "bytes=4-10")
        check(fallbackAudio == partial, "The renderer can fetch audio after a media-ticket redirect")
        let direct = InlineAirPlayBackend()
        player.configureDirectAirPlay(direct)
        player.selectDirectAirPlay(direct.devices[0].id)
        try await wait { player.directAirPlayID == direct.devices[0].id && !player.isCastingDLNA && engine.currentItem != nil }
        check(engine.volume == 0, "Switching DLNA to direct AirPlay must not unmute the local decoder")
        player.selectDLNADevice(device)
        try await wait { player.isCastingDLNA && player.playing && !player.dlnaConnecting }
        check(player.directAirPlayID == nil && direct.activeDeviceID == nil && engine.rate == 0,
              "Switching direct AirPlay back to DLNA must disconnect the sender and stop local decoding")
        player.play(track, queue: [track], session: session)
        player.stop()
        try await Task.sleep(nanoseconds: 1_500_000_000)
        check(!player.isCastingDLNA && !player.playing && player.current == nil && engine.rate == 0, "Stopping invalidates pending cast work")
        check(DLNAClient.isAllowedHost("192.168.1.50") && DLNAClient.isAllowedHost("127.0.0.1"), "DLNA must allow LAN/loopback hosts")
        check(!DLNAClient.isAllowedHost("8.8.8.8") && !DLNAClient.isAllowedHost("169.254.169.254") && !DLNAClient.isAllowedHost("169.254.170.2") && !DLNAClient.isAllowedHost("fd00:ec2::254"),
              "DLNA must reject public IPs and cloud metadata addresses")
        let ssrfXML = Data("""
        <?xml version="1.0"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0">
          <URLBase>http://127.0.0.2:8080/</URLBase>
          <device>
            <friendlyName>Poison</friendlyName>
            <serviceList>
              <service>
                <serviceType>\(DLNAClient.transportService)</serviceType>
                <controlURL>/ctrl</controlURL>
              </service>
            </serviceList>
          </device>
        </root>
        """.utf8)
        do {
            _ = try DLNAClient.parseDevice(ssrfXML, location: base.appendingPathComponent("desc.xml"))
            fatalError("Cross-host URLBase must be rejected")
        } catch {}
        let badCtrlXML = Data("""
        <?xml version="1.0"?>
        <root xmlns="urn:schemas-upnp-org:device-1-0">
          <device>
            <friendlyName>PoisonCtrl</friendlyName>
            <serviceList>
              <service>
                <serviceType>\(DLNAClient.transportService)</serviceType>
                <controlURL>http://127.0.0.2:8080/ctrl</controlURL>
              </service>
            </serviceList>
          </device>
        </root>
        """.utf8)
        do {
            _ = try DLNAClient.parseDevice(badCtrlXML, location: base.appendingPathComponent("desc.xml"))
            fatalError("Cross-host controlURL must be rejected")
        } catch {}
        print("PASS: Apple multicast/unicast SSDP, automatic renderer discovery, direct-media validation and redirect relay, credential isolation, ranges/HEAD, casting controls, queue repeat and playback handoff")
    }

    static func check(_ value: Bool, _ message: String) { if !value { fatalError(message) } }

    @MainActor static func wait(_ predicate: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if try await predicate() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        fatalError("Timed out waiting for DLNA playback state")
    }

    static func get(_ url: URL, method: String = "GET", range: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 8
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, response as! HTTPURLResponse)
    }

    static func stats(_ base: URL) async throws -> [String: Any] {
        let (data, _) = try await get(base.appendingPathComponent("stats"))
        return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    static func post(_ base: URL, _ path: String) async throws { _ = try await get(base.appendingPathComponent(path), method: "POST") }
}
